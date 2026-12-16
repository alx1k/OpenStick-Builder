#!/bin/sh -e

CHROOT=${CHROOT=$(pwd)/rootfs}
RELEASE=${RELEASE=stable}
HOST_NAME=${HOST_NAME=openstick-debian}
# device tree used by extlinux, e.g. yiming-uz801v3 or thwc-ufi001c
BOARD=${BOARD:-yiming-uz801v3}
# kernel package (postmarketOS / Nura). Set KERNEL_SHA256 to pin it.
KERNEL_URL=${KERNEL_URL:-https://mirror.postmarketos.org/postmarketos/v24.06/aarch64/linux-postmarketos-qcom-msm8916-6.6-r5.apk}
KERNEL_SHA256=${KERNEL_SHA256:-}

case "${BOARD}" in
    *[!a-z0-9-]*|"") echo "Invalid BOARD: ${BOARD}" >&2; exit 1 ;;
esac

[ -n "${CHROOT}" ] && [ "${CHROOT}" != "/" ] || { echo "Refusing CHROOT=${CHROOT}" >&2; exit 1; }

# unmount leftovers from an earlier failed run, so rm -rf can never
# descend into the host's /dev, /run, /proc or /sys through bind mounts
umount_chroot() {
    for a in run dev/pts dev sys proc; do
        if mountpoint -q "${CHROOT}/${a}" 2>/dev/null; then
            umount -l "${CHROOT}/${a}" || true
        fi
    done
}
umount_chroot
trap umount_chroot EXIT

rm -rf --one-file-system ${CHROOT}

# The build host's debian-archive-keyring can be older than the current
# Debian stable. Fetch the Debian 13 (trixie) keys from ftp-master and
# accept them only if their fingerprints match the published ones
# (https://ftp-master.debian.org/keys.html).
KEYDIR=$(mktemp -d)
export GNUPGHOME=${KEYDIR}/gnupg
mkdir -m 700 ${GNUPGHOME}
for k in archive-key-13.asc archive-key-13-security.asc release-13.asc; do
    wget -q -O ${KEYDIR}/${k} https://ftp-master.debian.org/keys/${k}
done
gpg --show-keys --with-colons ${KEYDIR}/*.asc | awk -F: '/^fpr/ {print $10}' > ${KEYDIR}/fprs
for fpr in 04B54C3CDCA79751B16BC6B5225629DF75B188BD \
           5E04A1E3223A19A20706E20F9904613D4CCE68C6; do
    grep -qx ${fpr} ${KEYDIR}/fprs || { echo "Debian key ${fpr} not found or fingerprint mismatch" >&2; exit 1; }
done
grep -q '762F67A0B2C39DE4$' ${KEYDIR}/fprs || { echo "Debian 13 release key not found" >&2; exit 1; }
cat ${KEYDIR}/*.asc | gpg --dearmor > ${KEYDIR}/debian-13.gpg
DEBIAN_KEYRING=${KEYDIR}/debian-keyring.gpg
cat /usr/share/keyrings/debian-archive-keyring.gpg ${KEYDIR}/debian-13.gpg > ${DEBIAN_KEYRING}
unset GNUPGHOME

debootstrap --foreign --arch arm64 \
    --keyring ${DEBIAN_KEYRING} ${RELEASE} ${CHROOT}

cp $(which qemu-aarch64-static) ${CHROOT}/usr/bin

chroot ${CHROOT} qemu-aarch64-static /bin/bash /debootstrap/debootstrap --second-stage

cat << EOF > ${CHROOT}/etc/apt/sources.list
deb http://deb.debian.org/debian ${RELEASE} main contrib non-free-firmware
deb http://deb.debian.org/debian-security/ ${RELEASE}-security main contrib non-free-firmware
deb http://deb.debian.org/debian ${RELEASE}-updates main contrib non-free-firmware
EOF

mount -t proc proc ${CHROOT}/proc/
mount -t sysfs sys ${CHROOT}/sys/
mount -o bind /dev/ ${CHROOT}/dev/
mount -o bind /dev/pts/ ${CHROOT}/dev/pts/
mount -o bind /run ${CHROOT}/run/

cp scripts/setup.sh ${CHROOT}
chroot ${CHROOT} qemu-aarch64-static /bin/sh -c /setup.sh

# cleanup
umount_chroot

rm -f ${CHROOT}/setup.sh
echo -n > ${CHROOT}/root/.bash_history

echo ${HOST_NAME} > ${CHROOT}/etc/hostname
sed -i "/localhost/ s/$/ ${HOST_NAME}/" ${CHROOT}/etc/hosts

# setup systemd services
cp -a configs/system/* ${CHROOT}/etc/systemd/system

cp -a scripts/msm-firmware-loader.sh ${CHROOT}/usr/sbin

# setup NetworkManager
cp configs/*.nmconnection ${CHROOT}/etc/NetworkManager/system-connections
chmod 0600 ${CHROOT}/etc/NetworkManager/system-connections/*
sed -i '/\[main\]/a dns=dnsmasq' ${CHROOT}/etc/NetworkManager/NetworkManager.conf

# enable autoconnect for usb0
cat << EOF > ${CHROOT}/etc/udev/rules.d/99-nm-usb0.rules
SUBSYSTEM=="net", ACTION=="add|change|move", ENV{DEVTYPE}=="gadget", ENV{NM_UNMANAGED}="0"
EOF

# install kernel: download over https to a file, verify, then unpack
KERNEL_APK=$(mktemp)
wget -O ${KERNEL_APK} "${KERNEL_URL}"
ACTUAL_SHA256=$(sha256sum ${KERNEL_APK} | cut -d' ' -f1)
echo "Kernel package: ${KERNEL_URL}"
echo "Kernel SHA256:  ${ACTUAL_SHA256}"
if [ -n "${KERNEL_SHA256}" ]; then
    echo "${KERNEL_SHA256}  ${KERNEL_APK}" | sha256sum -c -
else
    echo "WARNING: KERNEL_SHA256 not set, kernel package is not verified." >&2
    echo "         Pin it with KERNEL_SHA256=${ACTUAL_SHA256}" >&2
fi
tar xkzf ${KERNEL_APK} -C ${CHROOT} --exclude=.PKGINFO --exclude=.SIGN* 2>/dev/null || true
rm -f ${KERNEL_APK}
[ -f ${CHROOT}/boot/vmlinuz ] || { echo "Kernel not installed" >&2; exit 1; }

mkdir -p ${CHROOT}/boot/extlinux
cp configs/extlinux.conf ${CHROOT}/boot/extlinux

# copy custom dtb's
cp dtbs/* ${CHROOT}/boot/dtbs/qcom

# select the device tree for this board
[ -f ${CHROOT}/boot/dtbs/qcom/msm8916-${BOARD}.dtb ] || {
    echo "No device tree msm8916-${BOARD}.dtb. Available:" >&2
    ls ${CHROOT}/boot/dtbs/qcom/ | grep msm8916 >&2
    exit 1
}
sed -i "s|^fdt .*|fdt /dtbs/qcom/msm8916-${BOARD}.dtb|" ${CHROOT}/boot/extlinux/extlinux.conf
echo "extlinux: $(grep ^fdt ${CHROOT}/boot/extlinux/extlinux.conf)"

# create missing directory
mkdir -p ${CHROOT}/lib/firmware/msm-firmware-loader

# update fstab
echo "PARTUUID=80780b1d-0fe1-27d3-23e4-9244e62f8c46\t/boot\text2\tdefaults\t0 2" > ${CHROOT}/etc/fstab

# backup rootfs
tar cpzf rootfs.tgz --exclude="usr/bin/qemu-aarch64-static" -C rootfs .
