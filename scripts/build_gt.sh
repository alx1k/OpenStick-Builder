#!/bin/sh -e

# Build libusbgx and gt (USB gadget tool) natively inside the arm64
# chroot, under qemu. Cross-compiling with the build host's toolchain
# against the Debian sysroot mixes two glibc versions and fails when
# Debian's glibc is newer than the host's cross glibc
# (e.g. "undefined reference to __isoc23_strtol@GLIBC_2.38").
# Building in the chroot also keeps the build host's /usr untouched.
# The chroot is only a build environment here: the image is made from
# rootfs.tgz, which was saved before this step, plus dist/.

CHROOT=${CHROOT=$(pwd)/rootfs}
BUILDDIR=/tmp/gtbuild

[ -n "${CHROOT}" ] && [ "${CHROOT}" != "/" ] || { echo "Refusing CHROOT=${CHROOT}" >&2; exit 1; }

umount_chroot() {
    for a in dev/pts dev proc; do
        if mountpoint -q "${CHROOT}/${a}" 2>/dev/null; then
            umount -l "${CHROOT}/${a}" || true
        fi
    done
}
trap umount_chroot EXIT

for a in proc dev dev/pts; do
    mount --bind /${a} ${CHROOT}/${a}
done

# build dependencies
chroot ${CHROOT} qemu-aarch64-static /bin/sh -c \
    "apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        build-essential autoconf automake libtool pkg-config cmake libconfig-dev"

# copy sources into the chroot
rm -rf ${CHROOT}${BUILDDIR}
mkdir -p ${CHROOT}${BUILDDIR}
cp -a src/libusbgx src/gt ${CHROOT}${BUILDDIR}/

# libusbgx: install into dist/ for the image, and into the chroot so
# gt finds it through pkg-config
chroot ${CHROOT} qemu-aarch64-static /bin/sh -e -c "
    cd ${BUILDDIR}/libusbgx
    autoreconf -i
    ./configure --prefix=/usr
    make -j\$(nproc)
    make DESTDIR=${BUILDDIR}/dist install
    make install
"

# gt
chroot ${CHROOT} qemu-aarch64-static /bin/sh -e -c "
    cmake -DCMAKE_INSTALL_PREFIX=/usr -DENABLE_MANUAL_PAGE=OFF \
        -S ${BUILDDIR}/gt/source -B ${BUILDDIR}/gt-build
    make -C ${BUILDDIR}/gt-build -j\$(nproc)
    make -C ${BUILDDIR}/gt-build DESTDIR=${BUILDDIR}/dist install
"

# collect the result in dist/ (merged with anything already there)
mkdir -p dist
cp -a ${CHROOT}${BUILDDIR}/dist/. dist/

rm -rf dist/usr/share dist/usr/lib/cmake dist/usr/lib/pkgconfig \
    dist/usr/lib/*a dist/usr/bin/ga* dist/usr/bin/s* dist/usr/include

mkdir -p dist/etc/gt
cp -a configs/templates dist/etc/gt

echo "gt build done:"
ls -l dist/usr/bin dist/usr/lib
