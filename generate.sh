#!/usr/bin/env bash

# File structure for eMMC flash drive
#/mmcblk0
#├── p1  BOOT              128M
#├── p2  ROOTFS            512M
#└── p3  DOCKER-DATA       reste

# File structure
#/
#├── init
#├── sbin/dockerd
#├── etc/
#├── lib/
#├── lib64/
#├── proc/
#├── sys/
#├── dev/
#├── run/
#├── tmp/
#└── var/
#

set -Eeuo pipefail

ARCH="${1:-}"
START="${2:-}"

IMG="artifacts/${ARCH}/emmc.img"
CID=""
loop_1=""
loop_2=""

case "$ARCH" in
amd64)
    PLATFORM="linux/amd64"
    KERNEL_FILE="bzImage"
    ;;
arm64)
    PLATFORM="linux/arm64"
    KERNEL_FILE="Image"
    ;;
*)
    echo "Usage: $0 {amd64|arm64}"
    exit 1
    ;;
esac

clean() {
    echo "Cleaning"
    docker rm -f "${CID}" >/dev/null 2>&1 || true
    sudo losetup -d "$loop_1" || true
    sudo losetup -d "$loop_2" || true

    sudo umount /mnt/rootfs || true
    sudo rm -rf /mnt/rootfs || true
}

OUTDIR="artifacts/${ARCH}"
if [[ -z "$START" ]]; then
    trap clean EXIT

    mkdir -p "${OUTDIR}"

    # echo Building

    docker buildx build \
        --platform "${PLATFORM}" \
        -f Dockerfile \
        -t dockeros:"${ARCH}" \
        --load \
        --target=emmc-image .

    CID="$(docker create dockeros:${ARCH})"

    echo "Copying artifacts"

    for file in \
        dockerd-os.tar.gz \
        BOOTX64.EFI \
        "${KERNEL_FILE}"; do
        docker cp "${CID}:/${file}" \
            "${OUTDIR}/${file}"
    done

    # echo "Checksum"
    # (
    #     cd "${OUTDIR}"
    #     sha256sum * >SHA256SUMS
    # )

    echo "Getting data"
    tar -tf "${OUTDIR}"/dockerd-os.tar.gz
    du -hs "${OUTDIR}"/dockerd-os.tar.gz

    rm -f "$IMG"
    echo "creating image disk"
    truncate -s 2G "$IMG"

    sgdisk --clear "$IMG"
    sgdisk -n 1:2048:+256M -t 1:ef00 "$IMG"
    sgdisk -n 2:0:+1024M -t 2:8300 "$IMG"
    sgdisk -n 3:0:0 -t 3:8300 "$IMG"

    sgdisk -e "$IMG"

    loop_1=$(sudo losetup -Pf --show "$IMG")

    sudo partprobe "$loop_1" || true
    sleep 1

    sudo mkfs.vfat -F32 "${loop_1}p1"
    sudo mkfs.ext4 -F "${loop_1}p2"
    sudo mkfs.ext4 -F "${loop_1}p3"

    # ROOTFS
    sudo mkdir -p /mnt/rootfs
    sudo mount "${loop_1}p2" /mnt/rootfs
    sudo tar -xpf "${OUTDIR}/dockerd-os.tar.gz" -C /mnt/rootfs

    P2_UUID=$(sudo blkid -s UUID -o value "${loop_1}p2")
    P3_UUID=$(sudo blkid -s UUID -o value "${loop_1}p3")
    sudo sed -i \
        -e "s|ROOTFS_UUID|${P2_UUID}|g" \
        -e "s|DOCKER_UUID|${P3_UUID}|g" \
        /mnt/rootfs/etc/fstab

    cat /mnt/rootfs/etc/fstab

    sudo mkdir -p /mnt/rootfs/EFI/BOOT
    sudo cp "${OUTDIR}/${KERNEL_FILE}" /mnt/rootfs/EFI/BOOT/Image
    sudo umount /mnt/rootfs
    # BOOT partition
    sudo mount "${loop_1}p1" /mnt/rootfs
    sudo mkdir -p /mnt/rootfs/EFI/BOOT
    if [[ "$ARCH" == "arm64" ]]; then
        BOOT_FIRMWARE="BOOTAA64.EFI"
    else
        BOOT_FIRMWARE="BOOTX64.EFI"
    fi
    sudo cp "${OUTDIR}/${BOOT_FIRMWARE}" /mnt/rootfs/EFI/BOOT/
    sudo cp efi/grub.cfg /mnt/rootfs/EFI/BOOT/grub.cfg
    sudo cp "${OUTDIR}/${KERNEL_FILE}" /mnt/rootfs/EFI/BOOT/Image

    # Generate TLS certs for Docker daemon (if not already present)
    CERTS_DIR="${OUTDIR}/certs"
    mkdir -p "${CERTS_DIR}"

    if [[ ! -f "${CERTS_DIR}/ca.pem" ]] || [[ ! -f "${CERTS_DIR}/cert.pem" ]]; then
        echo "Generating TLS certs..."

        # CA key + cert
        openssl genrsa -out "${CERTS_DIR}/ca-key.pem" 4096
        openssl req -new -x509 -days 3650 -key "${CERTS_DIR}/ca-key.pem" \
            -out "${CERTS_DIR}/ca.pem" \
            -subj "/CN=DockerOS-CA"

        # Server key + cert (valid for 10.0.2.15 and localhost)
        openssl genrsa -out "${CERTS_DIR}/server-key.pem" 4096
        openssl req -new -key "${CERTS_DIR}/server-key.pem" \
            -out "${CERTS_DIR}/server.csr" \
            -subj "/CN=docker-server"
        echo "subjectAltName = IP:10.0.2.15,IP:127.0.0.1" >"${CERTS_DIR}/server-ext.cnf"
        openssl x509 -req -days 3650 \
            -in "${CERTS_DIR}/server.csr" \
            -CA "${CERTS_DIR}/ca.pem" \
            -CAkey "${CERTS_DIR}/ca-key.pem" \
            -CAcreateserial \
            -extfile "${CERTS_DIR}/server-ext.cnf" \
            -out "${CERTS_DIR}/server-cert.pem"

        # Client key + cert
        openssl genrsa -out "${CERTS_DIR}/key.pem" 4096
        openssl req -new -key "${CERTS_DIR}/key.pem" \
            -out "${CERTS_DIR}/client.csr" \
            -subj "/CN=docker-client"
        echo "extendedKeyUsage = clientAuth" >"${CERTS_DIR}/client-ext.cnf"
        openssl x509 -req -days 3650 \
            -in "${CERTS_DIR}/client.csr" \
            -CA "${CERTS_DIR}/ca.pem" \
            -CAkey "${CERTS_DIR}/ca-key.pem" \
            -CAcreateserial \
            -extfile "${CERTS_DIR}/client-ext.cnf" \
            -out "${CERTS_DIR}/cert.pem"

        chmod 0400 "${CERTS_DIR}/"*key.pem
        echo "Certs written to ${CERTS_DIR}"
    fi

    # Mount rootfs partition and inject server certs
    sudo mkdir -p /mnt/rootfs
    loop_2=$(sudo losetup -Pf --show "$IMG")
    sudo mount "${loop_2}p2" /mnt/rootfs
    sudo mkdir -p /mnt/rootfs/etc/docker/tls
    sudo cp "${CERTS_DIR}/ca.pem" /mnt/rootfs/etc/docker/tls/
    sudo cp "${CERTS_DIR}/server-cert.pem" /mnt/rootfs/etc/docker/tls/
    sudo cp "${CERTS_DIR}/server-key.pem" /mnt/rootfs/etc/docker/tls/
    sudo chmod 0400 /mnt/rootfs/etc/docker/tls/server-key.pem
    sudo umount /mnt/rootfs
    # sudo losetup -d "$loop_2"

    echo "Client certs for DOCKER_HOST usage:"
    echo "  export DOCKER_HOST=tcp://127.0.0.1:2376"
    echo "  export DOCKER_TLS_VERIFY=1"
    echo "  export DOCKER_CERT_PATH=${CERTS_DIR}"

    du -hs "$IMG"
    echo "Generated:"
    find "${OUTDIR}" -maxdepth 1 -type f | sort
fi

if [[ -n "$START" ]]; then
    if [[ "$ARCH" == "arm64" ]]; then
        # ARM64 QEMU with UEFI
        sudo qemu-system-aarch64 \
            -m 512 \
            -smp 4 \
            -cpu cortex-a72 \
            -machine virt \
            -pflash /usr/share/QEMU/edk2-aarch64-code.fd \
            -drive file="$IMG",format=raw,if=none,id=hd \
            -device virtio-blk-device,drive=hd \
            -netdev user,id=net0,hostfwd=tcp::2376-:2376 \
            -device virtio-net-device,netdev=net0 \
            -serial mon:stdio \
            -no-reboot
    elif [[ "$ARCH" == "amd64" ]]; then
        # x86_64 QEMU with OVMF
        sudo qemu-system-x86_64 \
            -m 512 \
            -smp 4 \
            -drive file="$IMG",format=raw \
            -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
            -drive if=pflash,format=raw,file=/usr/share/OVMF/OVMF_VARS_4M.fd \
            -nographic \
            -netdev user,id=n1,hostfwd=tcp::2376-:2376 \
            -device virtio-net-pci,netdev=n1
    fi
fi
