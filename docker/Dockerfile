# Build environment for zteonu-fw.
#
# The device's userland is 32-bit ARM (ARM EABI soft-float) on glibc 2.26
# (loader /lib/ld-linux.so.3). Debian stretch ships glibc 2.24, so binaries
# built here do not need any symbol newer than the device has. Stretch is no
# longer maintained: apt is pointed at archive.debian.org.
#
#   docker build -t zteonu-build docker
#   docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp \
#       -v "$PWD":/work -w /work zteonu-build make MODE=docker
# (make MODE=docker runs exactly that from the host.)
FROM debian:stretch

RUN sed -i -e 's|deb.debian.org/debian|archive.debian.org/debian|g' \
           -e 's|security.debian.org|archive.debian.org|g' \
           -e '/stretch-updates/d' /etc/apt/sources.list \
 && apt-get -o Acquire::Check-Valid-Until=false update \
 && apt-get install -y --no-install-recommends \
        make gcc libc6-dev \
        gcc-arm-linux-gnueabi binutils-arm-linux-gnueabi \
        libc6-dev-armel-cross linux-libc-dev-armel-cross libgcc-6-dev-armel-cross \
        perl patch xz-utils bzip2 wget git ca-certificates \
        openssh-client squashfs-tools \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /work
