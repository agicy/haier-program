# syntax=docker/dockerfile:1
#
# RK3588 hvisor / Linux 6.1 SDK build image.
# Build-time package installation runs as root, but the build itself
# runs as the unprivileged "builder" user (see USER below).
#
# Docker Hub library/ubuntu has no 22.04.5 tag; 22.04 currently resolves to
# Ubuntu 22.04.5 LTS and is available through the configured registry mirrors.
FROM ubuntu:22.04

ARG UID=1000
ARG GID=1000

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential bc bison flex \
    libssl-dev libncurses-dev libelf-dev \
    git curl wget ca-certificates \
    python3 python3-pip python3-venv python2.7 \
    qemu-user-static debootstrap mmdebstrap fakeroot \
    7zip p7zip-full zstd xz-utils bzip2 \
    cpio rsync unzip zip file \
    e2fsprogs gdisk parted dosfstools mtools kmod \
    u-boot-tools device-tree-compiler swig \
    liblz4-tool libyaml-dev lib32z1 libc6-i386 \
    openjdk-8-jdk libncurses5 libtinfo5 lib32stdc++6 \
    libx11-dev libxext-dev libxrender-dev libxtst-dev libxi-dev \
    libgl1-mesa-dev libglu1-mesa-dev libxml2-utils xsltproc \
    gperf ccache squashfs-tools pngcrush lzop schedtool dos2unix dwarves \
    fontconfig zlib1g-dev \
    gcc-arm-none-eabi libnewlib-arm-none-eabi scons \
    && rm -rf /var/lib/apt/lists/*

# Firefly's old repo wrapper has #!/usr/bin/env python and needs Python 2.7.
# Keep python3 as python3; point the unqualified "python" at python2.7.
RUN ln -sf /usr/bin/python2.7 /usr/local/bin/python
RUN ln -sf /usr/bin/python2.7 /usr/local/bin/python2

RUN groupadd -g "${GID}" builder \
    && useradd -m -u "${UID}" -g "${GID}" -s /bin/bash builder \
    && mkdir -p /work && chown builder:builder /work

USER builder
WORKDIR /work

# Rust is needed by hvisor (nightly is selected by rust-toolchain.toml).
RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
      | sh -s -- -y --profile minimal
ENV PATH="/home/builder/.cargo/bin:${PATH}"
# rust-nm/rust-objcopy are used by hvisor's post-link check and binutils.
RUN rustup component add llvm-tools-preview \
    && cargo install cargo-binutils --locked

# hvisor pins nightly-2026-11-01; install it at image build time so the
# container does not need to reach static.rust-lang.org while compiling.
RUN rustup toolchain install nightly-2026-11-01 --profile minimal \
      --component rust-src --component llvm-tools-preview \
      --component rustfmt --component clippy --component rust-analyzer

COPY --chown=builder:builder build-in-container.sh /usr/local/bin/build-in-container.sh
COPY --chown=builder:builder extract-sdks-in-container.sh /usr/local/bin/extract-sdks-in-container.sh
COPY --chown=builder:builder fetch-inputs-in-container.sh /usr/local/bin/fetch-inputs-in-container.sh
COPY --chown=builder:builder package-in-container.sh /usr/local/bin/package-in-container.sh
COPY --chown=builder:builder vendor_ramdisk_modules.zone2.load vendor_modules.zone2.load /usr/local/share/
COPY --chown=builder:builder network /opt/network
RUN chmod +x /usr/local/bin/build-in-container.sh /usr/local/bin/extract-sdks-in-container.sh /usr/local/bin/fetch-inputs-in-container.sh /usr/local/bin/package-in-container.sh /opt/network/*.sh

ENTRYPOINT ["/usr/local/bin/build-in-container.sh"]
CMD ["linux"]
