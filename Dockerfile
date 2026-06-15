ARG TARGETARCH
ARG KERNEL_VERSION=6.12.35

# Stage 1 : Build kernel
FROM debian:bookworm AS kernel-builder

ARG TARGETARCH
ARG KERNEL_VERSION

ENV BUILD_DIR=/build

RUN apt-get update && \
    apt-get install -y \
        build-essential \
        bc \
        bison \
        flex \
        libssl-dev \
        libelf-dev \
        dwarves \
        wget \
        xz-utils \
        rsync

WORKDIR $BUILD_DIR

ADD https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-${KERNEL_VERSION}.tar.xz linux.tar.xz
RUN tar -xf linux.tar.xz

WORKDIR $BUILD_DIR/linux-${KERNEL_VERSION}

RUN make defconfig

RUN scripts/config \
    --enable NAMESPACES \
    --enable NET_NS \
    --enable PID_NS \
    --enable IPC_NS \
    --enable UTS_NS \
    --enable CGROUPS \
    --enable CGROUP_BPF \
    --enable CGROUP_CPUACCT \
    --enable CGROUP_DEVICE \
    --enable CGROUP_FREEZER \
    --enable CGROUP_HUGETLB \
    --enable CGROUP_NET_CLASSID \
    --enable CGROUP_NET_PRIO \
    --enable CGROUP_PERF \
    --enable CGROUP_PIDS \
    --enable CGROUP_SCHED \
    --enable CFS_BANDWIDTH \
    --enable RT_GROUP_SCHED \
    --enable CPUSETS \
    --enable CPUSETS_V1 \
    --enable FAIR_GROUP_SCHED \
    --enable BLK_CGROUP \
    --enable BLK_DEV_THROTTLING \
    --enable MEMCG \
    --enable OVERLAY_FS \
    --enable BRIDGE \
    --enable BRIDGE_NETFILTER \
    --enable VETH \
    --enable VIRTIO \
    --enable VIRTIO_NET \
    --enable VIRTIO_PCI \
    --enable NETFILTER \
    --enable NF_TABLES \
    --enable NF_NAT \
    --enable NF_NAT_IPV6 \
    --enable IP_NF_IPTABLES \
    --enable IP_NF_FILTER \
    --enable IP_NF_NAT \
    --enable IP_NF_TARGET_MASQUERADE \
    --enable IP_NF_RAW \
    --enable NETFILTER_XT_MATCH_ADDRTYPE \
    --enable NETFILTER_XT_MATCH_CONNTRACK \
    --enable NETFILTER_XT_TARGET_REDIRECT \
    --enable NF_CONNTRACK \
    --enable NF_CONNTRACK_IPV6 \
    --enable VXLAN \
    --enable UNIX \
    --enable INET \
    --enable IPV6 \
    --enable IP6_NF_IPTABLES \
    --enable IP6_NF_FILTER \
    --enable IP6_NF_NAT \
    --enable IP6_NF_TARGET_MASQUERADE \
    --enable EXT4_FS \
    --enable FS_VERITY \
    --enable TMPFS \
    --enable DEVTMPFS \
    --enable DEVTMPFS_MOUNT \
    --enable MMC \
    --enable MMC_BLOCK \
    --enable MMC_SDHCI \
    --enable PACKET \
    --enable UNIX_DIAG

RUN make olddefconfig

# Force IPv6 NAT modules to =y (built-in) instead of =m (module)
# Since init has no module loader, =m modules can't be loaded at runtime
RUN sed -i \
    -e 's/^CONFIG_NF_NAT_IPV6=m/CONFIG_NF_NAT_IPV6=y/' \
    -e 's/^#CONFIG_NF_NAT_IPV6 is not set/CONFIG_NF_NAT_IPV6=y/' \
    -e 's/^CONFIG_NF_CONNTRACK_IPV6=m/CONFIG_NF_CONNTRACK_IPV6=y/' \
    -e 's/^#CONFIG_NF_CONNTRACK_IPV6 is not set/CONFIG_NF_CONNTRACK_IPV6=y/' \
    -e 's/^CONFIG_IP6_NF_NAT=m/CONFIG_IP6_NF_NAT=y/' \
    -e 's/^#CONFIG_IP6_NF_NAT is not set/CONFIG_IP6_NF_NAT=y/' \
    -e 's/^CONFIG_IP6_NF_IPTABLES=m/CONFIG_IP6_NF_IPTABLES=y/' \
    -e 's/^#CONFIG_IP6_NF_IPTABLES is not set/CONFIG_IP6_NF_IPTABLES=y/' \
    -e 's/^CONFIG_IP6_NF_FILTER=m/CONFIG_IP6_NF_FILTER=y/' \
    -e 's/^#CONFIG_IP6_NF_FILTER is not set/CONFIG_IP6_NF_FILTER=y/' \
    -e 's/^CONFIG_IP6_NF_TARGET_MASQUERADE=m/CONFIG_IP6_NF_TARGET_MASQUERADE=y/' \
    -e 's/^#CONFIG_IP6_NF_TARGET_MASQUERADE is not set/CONFIG_IP6_NF_TARGET_MASQUERADE=y/' \
    .config

RUN make -j"$(nproc)"

RUN make INSTALL_MOD_PATH=/kernel-modules modules_install

# Stage : Containerd and runc
FROM debian:bookworm AS containerd-download

ARG CONTAINERD_VERSION=2.3.1
ARG RUNC_VERSION=1.2.6

ENV BUILD_DIR=/build

WORKDIR $BUILD_DIR

RUN apt-get update && \
    apt-get install -y \
        libc6

ADD https://github.com/opencontainers/runc/releases/download/v${RUNC_VERSION}/runc.amd64 $BUILD_DIR/bin/runc
RUN chmod +x $BUILD_DIR/bin/runc
ADD https://github.com/containerd/containerd/releases/download/v${CONTAINERD_VERSION}/containerd-static-${CONTAINERD_VERSION}-linux-amd64.tar.gz containerd.tar.gz

RUN tar -xzf containerd.tar.gz && rm -rf containerd.tar.gz

# Stage 2 : Docker binaries
FROM debian:bookworm AS docker-download

ARG DOCKER_VERSION=28.2.2

ENV BUILD_DIR=/build

RUN apt-get update && \
    apt-get install -y wget ca-certificates xz-utils

WORKDIR $BUILD_DIR

ADD https://download.docker.com/linux/static/stable/x86_64/docker-${DOCKER_VERSION}.tgz docker.tgz

RUN tar -xzf docker.tgz

# Stage 3 : iptables (built statically from source)
FROM debian:bookworm AS iptables-builder

ENV BUILD_DIR=/build

RUN apt-get update && apt-get install -y \
    build-essential \
    pkg-config \
    xz-utils \
    bzip2

# Build libmnl static
WORKDIR /src/libmnl
ADD https://www.netfilter.org/pub/libmnl/libmnl-1.0.5.tar.bz2 libmnl.tar.bz2
RUN tar -xf libmnl.tar.bz2 --strip-components=1 && \
    ./configure --disable-shared --enable-static --prefix=/usr/local && \
    make -j"$(nproc)" && make install

# Build libnftnl static
WORKDIR /src/libnftnl
ADD https://www.netfilter.org/pub/libnftnl/libnftnl-1.3.1.tar.xz libnftnl.tar.xz
RUN tar -xf libnftnl.tar.xz --strip-components=1 && \
    ./configure --disable-shared --enable-static --prefix=/usr/local && \
    make -j"$(nproc)" && make install

# Build libnfnetlink static
WORKDIR /src/libnfnetlink
ADD https://www.netfilter.org/pub/libnfnetlink/libnfnetlink-1.0.2.tar.bz2 libnfnetlink.tar.bz2
RUN tar -xf libnfnetlink.tar.bz2 --strip-components=1 && \
    ./configure --disable-shared --enable-static --prefix=/usr/local && \
    make -j"$(nproc)" && make install

# Build iptables static (legacy only, no nftables, no dlopen plugins)
WORKDIR /src/iptables
ADD https://www.netfilter.org/pub/iptables/iptables-1.8.11.tar.xz iptables.tar.xz
ENV PKG_CONFIG_PATH=/usr/local/lib/pkgconfig
RUN tar -xf iptables.tar.xz --strip-components=1 && \
    ./configure --enable-static --prefix=/usr \
        --enable-legacy \
        --disable-nftables \
        --disable-cgroup \
        --disable-nfsynproxy \
        --disable-libsystemd && \
    make -j"$(nproc)" CC=gcc LDFLAGS="-static" && make DESTDIR=$BUILD_DIR/pkg install

# Stage 4 : Build init
FROM debian:bookworm AS init-builder

ENV BUILD_DIR=/build

RUN apt-get update && \
    apt-get install -y gcc libc6-dev

WORKDIR $BUILD_DIR

COPY init.c $BUILD_DIR/init.c

RUN gcc -static init.c -o init

# Stage 5 : RootFS
FROM debian:bookworm AS rootfs

ENV BUILD_DIR=/build

RUN apt-get update && \
    apt-get install -y \
    libseccomp2 \
    iproute2 \
    ca-certificates

RUN mkdir -p \
    /rootfs/etc \
    /rootfs/etc/cni/net.d \
    /rootfs/bin \
    /rootfs/sbin \
    /rootfs/lib \
    /rootfs/lib64 \
    /rootfs/usr/bin \
    /rootfs/usr/lib \
    /rootfs/usr/lib/xtables \
    /rootfs/proc \
    /rootfs/sys \
    /rootfs/sys/fs/cgroup \
    /rootfs/dev \
    /rootfs/run \
    /rootfs/tmp \
    /rootfs/var/lib/docker

COPY --from=docker-download $BUILD_DIR/docker/dockerd /rootfs/sbin/
COPY --from=docker-download $BUILD_DIR/docker/docker /rootfs/usr/bin/
COPY --from=docker-download $BUILD_DIR/docker/docker-proxy /rootfs/usr/bin/
COPY --from=docker-download $BUILD_DIR/docker/docker-init /rootfs/usr/bin/
COPY --from=containerd-download $BUILD_DIR/bin/ /rootfs/usr/bin
COPY --from=init-builder $BUILD_DIR/init /rootfs/init
COPY --from=iptables-builder $BUILD_DIR/pkg/usr /rootfs/usr
RUN mkdir -p /rootfs/etc/ssl/certs && \
    cp /etc/ssl/certs/ca-certificates.crt /rootfs/etc/ssl/certs/ca-certificates.crt
COPY etc /rootfs/etc/

RUN mkdir -p /rootfs/usr/lib && \
    ln -s /etc/os-release /rootfs/usr/lib/os-release

# Copy dockeros config
COPY etc/dockeros/config.ini /rootfs/etc/dockeros/config.ini

# Copy all shared library dependencies for iptables (ldd-based, covers libc + xtables plugins)
RUN apt-get install -y binutils && \
    mkdir -p /rootfs/lib/x86_64-linux-gnu /rootfs/lib64 && \
    ldd /rootfs/usr/sbin/xtables-legacy-multi 2>/dev/null | grep -oP '/[^ ]+' | xargs -I{} cp --no-clobber {} /rootfs/lib/x86_64-linux-gnu/ || true && \
    cp /lib/x86_64-linux-gnu/ld-linux-x86-64.so.2 /rootfs/lib/ && \
    ln -sf /lib/ld-linux-x86-64.so.2 /rootfs/lib64/ld-linux-x86-64.so.2

RUN ln -s /usr/bin/runc /rootfs/sbin/runc

RUN rm -rf \
    /rootfs/usr/share/man \
    /rootfs/bin/bash \
    /rootfs/bin/sh \
    /rootfs/bin/dash \
    /rootfs/usr/bin/bash \
    /rootfs/usr/bin/sh

# Stage 5: GRUB EFI setup (bootable image)
FROM debian:bookworm AS bootloader

ARG TARGETARCH

RUN apt-get update && apt-get install -y \
    grub-efi-amd64-bin \
    grub-efi-ia32-bin \
    mtools \
    xorriso \
    dosfstools && \
    if [ "$TARGETARCH" = "arm64" ]; then \
        apt-get install -y grub-efi-arm64-bin; \
    fi

RUN mkdir -p /efi

COPY --chown=root:root efi /efi

RUN touch /efi/boot-id

RUN if [ "$TARGETARCH" = "amd64" ]; then \
        grub-mkstandalone -O x86_64-efi \
        -o /efi/BOOTX64.EFI \
        boot/grub/grub.cfg=/efi/grub.cfg ; \
    fi

RUN if [ "$TARGETARCH" = "arm64" ]; then \
        grub-mkstandalone -O arm64-efi \
        -o /efi/BOOTAA64.EFI \
        boot/grub/grub.cfg=/efi/grub.cfg ; \
    fi

# Stage 6 : Create tarball
FROM debian:bookworm AS tarball

ARG KERNEL_VERSION

RUN apt-get update && apt-get install -y tar

COPY --from=rootfs /rootfs /rootfs

COPY --from=kernel-builder \
    /build/linux-*/arch/x86/boot/bzImage \
    rootfs/boot/bzImage

RUN tar \
    --numeric-owner \
    --owner=0 \
    --group=0 \
    -C /rootfs \
    -czf /dockerd-os.tar.gz .

# Stage 7 : Build eMMC image
FROM debian:bookworm AS emmc-image

COPY --from=tarball /dockerd-os.tar.gz /
COPY --from=bootloader /efi/BOOTX64.EFI /BOOTX64.EFI
COPY --from=kernel-builder \
    /build/linux-*/arch/x86/boot/bzImage \
    /bzImage
