
#!/bin/sh
# ============================================================================
# NOZHAT - Alpine Linux ISO builder
# BIOS + UEFI hybrid ISO with custom Live Boot initramfs.
# Base: Alpine Linux 3.24
# ============================================================================

set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
OVERLAY="$HERE/overlay"
APKS_LIST="$HERE/apks.list"
OUTPUT_DIR="$HERE/output"
WORK_DIR="$HERE/work"

VERSION="${VERSION:-$(cat "$ROOT/VERSION" 2>/dev/null || echo "1.0.0")}"
ARCH="${ARCH:-x86_64}"
ALPINE_BRANCH="${ALPINE_BRANCH:-3.24}"
ISO_NAME="nozhat-${VERSION}-${ARCH}.iso"

ROOTFS="$WORK_DIR/rootfs"
ISO_ROOT="$WORK_DIR/iso"
SQUASHFS="$WORK_DIR/nozhat.squashfs"

echo
echo "============================================================"
echo " NOZHAT ISO Builder"
echo " Version       : $VERSION"
echo " Architecture  : $ARCH"
echo " Alpine branch : v$ALPINE_BRANCH"
echo "============================================================"
echo

# ---------------------------------------------------------------------------
# 1. Check build environment
# ---------------------------------------------------------------------------

if ! grep -qi alpine /etc/os-release 2>/dev/null; then
    echo "ERROR: Run this script inside an Alpine Linux environment."
    exit 1
fi

if [ "$ARCH" != "x86_64" ]; then
    echo "ERROR: This build currently supports x86_64 only."
    exit 1
fi

if [ "$ALPINE_BRANCH" != "3.24" ]; then
    echo "ERROR: This build is configured for Alpine 3.24."
    exit 1
fi

if [ ! -f "$APKS_LIST" ]; then
    echo "ERROR: Package list not found: $APKS_LIST"
    exit 1
fi

if [ ! -d "$OVERLAY" ]; then
    echo "ERROR: Overlay directory not found: $OVERLAY"
    exit 1
fi

# ---------------------------------------------------------------------------
# 2. Install build dependencies
# ---------------------------------------------------------------------------

echo "==> Installing build dependencies"

apk update

apk add --no-cache \
    alpine-sdk \
    apk-tools \
    syslinux \
    grub \
    grub-efi \
    mtools \
    dosfstools \
    xorriso \
    squashfs-tools \
    mkinitfs \
    busybox-extras \
    cpio \
    findutils \
    ca-certificates \
    brotli \
    zstd \
    coreutils \
    grep \
    sed \
    tar

# ---------------------------------------------------------------------------
# 3. Prepare workspace
# ---------------------------------------------------------------------------

echo "==> Preparing workspace"

rm -rf "$WORK_DIR"
mkdir -p "$ROOTFS" "$OUTPUT_DIR"

# ---------------------------------------------------------------------------
# 4. Bootstrap Alpine root filesystem
# ---------------------------------------------------------------------------

echo "==> Bootstrapping Alpine root filesystem"

mkdir -p "$ROOTFS/etc/apk/keys"

if ! find /etc/apk/keys -maxdepth 1 -type f | grep -q .; then
    echo "ERROR: No Alpine APK signing keys found on the build host."
    exit 1
fi

cp -a /etc/apk/keys/. "$ROOTFS/etc/apk/keys/"

if ! find "$ROOTFS/etc/apk/keys" -maxdepth 1 -type f | grep -q .; then
    echo "ERROR: Alpine APK signing keys were not copied."
    exit 1
fi

cat > "$ROOTFS/etc/apk/repositories" <<EOF
https://dl-cdn.alpinelinux.org/alpine/v${ALPINE_BRANCH}/main
https://dl-cdn.alpinelinux.org/alpine/v${ALPINE_BRANCH}/community
EOF

apk --root "$ROOTFS" --initdb --no-cache add \
    alpine-base \
    busybox \
    busybox-extras \
    openrc \
    musl \
    musl-utils \
    gcompat

# ---------------------------------------------------------------------------
# 5. Install system packages
# ---------------------------------------------------------------------------

echo "==> Reading package list"

PKGS=""

while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    line="$(echo "$line" | tr -d '[:space:]')"

    [ -z "$line" ] && continue

    PKGS="$PKGS $line"
done < "$APKS_LIST"

# Kernel and firmware are mandatory.
PKGS="linux-lts linux-firmware $PKGS"

echo "==> Installing requested packages"
echo "==> Alpine repository branch: v${ALPINE_BRANCH}"

if ! apk --root "$ROOTFS" --no-cache add $PKGS; then
    echo
    echo "ERROR: One or more required packages could not be installed."
    echo "The build is stopping instead of silently omitting packages."
    echo "Check build/apks.list against Alpine v${ALPINE_BRANCH} repositories."
    exit 1
fi

# ---------------------------------------------------------------------------
# 6. Apply NOZHAT overlay
# ---------------------------------------------------------------------------

echo "==> Applying system overlay"

cp -a "$OVERLAY/." "$ROOTFS/"

# ---------------------------------------------------------------------------
# 7. System identity
# ---------------------------------------------------------------------------

mkdir -p "$ROOTFS/etc"

cat > "$ROOTFS/etc/os-release" <<EOF
NAME="NOZHAT"
ID=nozhat
ID_LIKE=alpine
VERSION="$VERSION"
VERSION_ID="$(echo "$VERSION" | cut -d. -f1,2)"
PRETTY_NAME="NOZHAT $VERSION"
ANSI_COLOR="0;36"
HOME_URL="https://github.com/milladj-cell/NOZHAT"
BUG_REPORT_URL="https://github.com/milladj-cell/NOZHAT/issues"
EOF

echo "nozhat-live" > "$ROOTFS/etc/hostname"

# ---------------------------------------------------------------------------
# 8. Enable OpenRC services
# ---------------------------------------------------------------------------

echo "==> Configuring OpenRC services"

for svc in \
    devfs dmesg mdev hwclock modules sysctl hostname bootmisc syslog \
    networking dbus elogind networkmanager polkit ly \
    lumina-first-boot lumina-optimize
do
    if [ -x "$ROOTFS/etc/init.d/$svc" ]; then
        chroot "$ROOTFS" rc-update add "$svc" default
    else
        case "$svc" in
            lumina-first-boot|lumina-optimize)
                echo "ERROR: Required NOZHAT service is missing: $svc"
                exit 1
                ;;
        esac
    fi
done

# ---------------------------------------------------------------------------
# 9. Configure live user
# ---------------------------------------------------------------------------

echo "==> Configuring live user"

chroot "$ROOTFS" sh -c '
    addgroup -S lumina
    adduser -D -G lumina -s /bin/sh lumina

    addgroup lumina wheel

    for group in input video audio plugdev; do
        if grep -q "^${group}:" /etc/group; then
            addgroup lumina "$group"
        fi
    done

    echo "lumina:lumina" | chpasswd
    echo "root:root" | chpasswd
'

if [ ! -d "$ROOTFS/home/lumina" ]; then
    echo "ERROR: Live user home directory was not created."
    exit 1
fi

if ! grep -q '^lumina:' "$ROOTFS/etc/group"; then
    echo "ERROR: Primary group lumina was not created."
    exit 1
fi

# ---------------------------------------------------------------------------
# 10. Install desktop configuration for the live user
# ---------------------------------------------------------------------------

echo "==> Installing desktop configuration"

if [ -d "$ROOTFS/root/.config" ]; then
    mkdir -p "$ROOTFS/home/lumina/.config"

    cp -a "$ROOTFS/root/.config/." \
        "$ROOTFS/home/lumina/.config/"

    chroot "$ROOTFS" chown -R lumina:lumina \
        /home/lumina/.config
else
    echo "ERROR: Desktop configuration directory is missing."
    exit 1
fi

# ---------------------------------------------------------------------------
# 11. Configure init and virtual terminals
# ---------------------------------------------------------------------------

echo "==> Configuring virtual terminals"

cat > "$ROOTFS/etc/inittab" <<'EOF'
::sysinit:/sbin/openrc sysinit
::sysinit:/sbin/openrc boot
::wait:/sbin/openrc default

tty1::respawn:/sbin/getty 38400 tty1

::shutdown:/sbin/openrc shutdown
EOF

# Ly owns TTY2. Do not start a second getty on that terminal.

# ---------------------------------------------------------------------------
# 12. Configure custom NOZHAT initramfs
# ---------------------------------------------------------------------------

echo "==> Preparing custom Live Boot initramfs"

INIT_SCRIPT="$ROOTFS/usr/share/lumina/initramfs-init"

if [ ! -f "$INIT_SCRIPT" ]; then
    echo "ERROR: Custom initramfs script not found:"
    echo "       $INIT_SCRIPT"
    exit 1
fi

chmod 0755 "$INIT_SCRIPT"

mkdir -p "$ROOTFS/etc/mkinitfs/features.d"

cat > "$ROOTFS/etc/mkinitfs/features.d/nozhat.modules" <<'EOF'
kernel/fs/isofs
kernel/fs/squashfs
kernel/fs/overlayfs
kernel/drivers/block/loop.ko*
kernel/drivers/usb/host
kernel/drivers/usb/storage
kernel/drivers/ata
kernel/drivers/scsi
kernel/drivers/nvme
kernel/drivers/mmc
EOF

cat > "$ROOTFS/etc/mkinitfs/mkinitfs.conf" <<'EOF'
features="ata base ide scsi usb virtio squashfs vfat fs-uuid nozhat"
EOF

# ---------------------------------------------------------------------------
# 13. Generate initramfs with custom /init
# ---------------------------------------------------------------------------

KERNEL_VER="$(ls "$ROOTFS/lib/modules" 2>/dev/null | head -n 1)"

if [ -z "$KERNEL_VER" ]; then
    echo "ERROR: No kernel modules found."
    echo "       Check whether linux-lts was installed."
    exit 1
fi

echo "==> Kernel version: $KERNEL_VER"

chroot "$ROOTFS" mkinitfs \
    -c /etc/mkinitfs/mkinitfs.conf \
    -i /usr/share/lumina/initramfs-init \
    "$KERNEL_VER"

# ---------------------------------------------------------------------------
# 14. Verify kernel and initramfs
# ---------------------------------------------------------------------------

KERNEL_FILE="$ROOTFS/boot/vmlinuz-lts"
INITRAMFS_FILE="$ROOTFS/boot/initramfs-lts"

if [ ! -s "$KERNEL_FILE" ]; then
    KERNEL_FILE="$ROOTFS/boot/vmlinuz-$KERNEL_VER"
fi

if [ ! -s "$INITRAMFS_FILE" ]; then
    INITRAMFS_FILE="$ROOTFS/boot/initramfs-$KERNEL_VER"
fi

if [ ! -s "$KERNEL_FILE" ]; then
    echo "ERROR: Kernel image not found."
    ls -la "$ROOTFS/boot/"
    exit 1
fi

if [ ! -s "$INITRAMFS_FILE" ]; then
    echo "ERROR: Initramfs image not found."
    ls -la "$ROOTFS/boot/"
    exit 1
fi

# ---------------------------------------------------------------------------
# 15. NOZHAT size diagnostics
# ---------------------------------------------------------------------------

echo
echo "============================================================"
echo " NOZHAT SIZE ANALYSIS"
echo "============================================================"

SIZE_REPORT="$OUTPUT_DIR/nozhat-size-report.txt"

{
    echo "NOZHAT Size Analysis"
    echo "Version: $VERSION"
    echo "Architecture: $ARCH"
    echo "Alpine: $ALPINE_BRANCH"
    echo "Kernel: $KERNEL_VER"
    echo
    echo "===== ROOTFS TOTAL SIZE ====="
    du -sh "$ROOTFS"
    echo
    echo "===== INSTALLED PACKAGE COUNT ====="
    chroot "$ROOTFS" apk info | wc -l
    echo
    echo "===== INSTALLED PACKAGE SIZES ====="
    chroot "$ROOTFS" apk info -s
    echo
    echo "===== TOP LEVEL DIRECTORY SIZES ====="
    du -h -d 1 "$ROOTFS" | sort -hr
    echo
    echo "===== LARGEST ROOTFS DIRECTORIES ====="
    du -h -d 2 "$ROOTFS" | sort -hr | head -n 60
    echo
    echo "===== LARGEST INDIVIDUAL FILES ====="
    find "$ROOTFS" -type f -exec du -h {} + 2>/dev/null \
        | sort -hr \
        | head -n 60
    echo
    echo "===== KERNEL AND INITRAMFS SIZES ====="
    du -h "$KERNEL_FILE" "$INITRAMFS_FILE"
    echo
    echo "===== PACKAGE MANIFEST ====="
    cat "$APKS_LIST"
} > "$SIZE_REPORT"

echo "==> Installed package count:"
chroot "$ROOTFS" apk info | wc -l

echo "==> Root filesystem size:"
du -sh "$ROOTFS"

echo
echo "==> Largest root filesystem directories:"
du -h -d 2 "$ROOTFS" | sort -hr | head -n 30

echo
echo "==> Largest individual files:"
find "$ROOTFS" -type f -exec du -h {} + 2>/dev/null \
    | sort -hr \
    | head -n 30

echo
echo "==> Full size report saved:"
echo "$SIZE_REPORT"

echo "============================================================"
echo

# ---------------------------------------------------------------------------
# 16. Build SquashFS
# ---------------------------------------------------------------------------

echo "==> Building compressed SquashFS image"

mksquashfs "$ROOTFS" "$SQUASHFS" \
    -comp zstd \
    -Xcompression-level 19 \
    -noappend \
    -no-progress

echo "==> Compressed SquashFS size:"
du -h "$SQUASHFS"

# ---------------------------------------------------------------------------
# 17. Prepare ISO directory
# ---------------------------------------------------------------------------

echo "==> Preparing ISO filesystem"

mkdir -p \
    "$ISO_ROOT/boot/syslinux" \
    "$ISO_ROOT/lumina" \
    "$ISO_ROOT/efi/boot"

cp "$KERNEL_FILE" "$ISO_ROOT/boot/vmlinuz"
cp "$INITRAMFS_FILE" "$ISO_ROOT/boot/initramfs"
cp "$SQUASHFS" "$ISO_ROOT/lumina/lumina.squashfs"

# ---------------------------------------------------------------------------
# 18. BIOS bootloader configuration
# ---------------------------------------------------------------------------

cat > "$ISO_ROOT/boot/syslinux/isolinux.cfg" <<'EOF'
DEFAULT nozhat
PROMPT 0
TIMEOUT 30

LABEL nozhat
    MENU LABEL NOZHAT (default)
    LINUX /boot/vmlinuz
    INITRD /boot/initramfs
    APPEND quiet lumina.live=/lumina/lumina.squashfs

LABEL nozhat-safe
    MENU LABEL NOZHAT (safe graphics)
    LINUX /boot/vmlinuz
    INITRD /boot/initramfs
    APPEND quiet nomodeset lumina.live=/lumina/lumina.squashfs

LABEL nozhat-debug
    MENU LABEL NOZHAT (debug)
    LINUX /boot/vmlinuz
    INITRD /boot/initramfs
    APPEND lumina.live=/lumina/lumina.squashfs
EOF

cp "$ISO_ROOT/boot/syslinux/isolinux.cfg" \
   "$ISO_ROOT/boot/syslinux/syslinux.cfg"

# ---------------------------------------------------------------------------
# 19. Locate Syslinux boot files
# ---------------------------------------------------------------------------

SYSLINUX_DIR=""

for d in \
    /usr/share/syslinux \
    /usr/lib/syslinux \
    /usr/lib/syslinux/bios
do
    if [ -s "$d/isolinux.bin" ]; then
        SYSLINUX_DIR="$d"
        break
    fi
done

if [ -z "$SYSLINUX_DIR" ]; then
    echo "ERROR: isolinux.bin was not found."
    exit 1
fi

for f in \
    isolinux.bin \
    ldlinux.c32 \
    menu.c32 \
    libutil.c32 \
    libcom32.c32 \
    vesamenu.c32
do
    if [ -s "$SYSLINUX_DIR/$f" ]; then
        cp "$SYSLINUX_DIR/$f" "$ISO_ROOT/boot/syslinux/"
    fi
done

cp "$SYSLINUX_DIR/isolinux.bin" "$ISO_ROOT/isolinux.bin"

if [ ! -s "$ISO_ROOT/boot/syslinux/isolinux.bin" ]; then
    echo "ERROR: Failed to copy isolinux.bin."
    exit 1
fi

# ---------------------------------------------------------------------------
# 20. Build GRUB EFI executable
# ---------------------------------------------------------------------------

echo "==> Building UEFI bootloader"

cat > "$ISO_ROOT/efi/boot/grub.cfg" <<'EOF'
set timeout=30
set default=0

menuentry "NOZHAT (default)" {
    search --no-floppy --file --set=root /boot/vmlinuz
    linux /boot/vmlinuz quiet lumina.live=/lumina/lumina.squashfs
    initrd /boot/initramfs
}

menuentry "NOZHAT (safe graphics)" {
    search --no-floppy --file --set=root /boot/vmlinuz
    linux /boot/vmlinuz quiet nomodeset lumina.live=/lumina/lumina.squashfs
    initrd /boot/initramfs
}

menuentry "NOZHAT (debug)" {
    search --no-floppy --file --set=root /boot/vmlinuz
    linux /boot/vmlinuz lumina.live=/lumina/lumina.squashfs
    initrd /boot/initramfs
}
EOF

if ! command -v grub-mkstandalone >/dev/null 2>&1; then
    echo "ERROR: grub-mkstandalone is not available."
    exit 1
fi

grub-mkstandalone \
    --format x86_64-efi \
    --output "$ISO_ROOT/efi/boot/bootx64.efi" \
    --modules "part_gpt part_msdos fat iso9660 search search_fs_file normal echo ls linux configfile" \
    "boot/grub/grub.cfg=$ISO_ROOT/efi/boot/grub.cfg"

if [ ! -s "$ISO_ROOT/efi/boot/bootx64.efi" ]; then
    echo "ERROR: GRUB EFI executable was not created."
    exit 1
fi

# ---------------------------------------------------------------------------
# 21. Create a FAT EFI System Partition image
# ---------------------------------------------------------------------------

echo "==> Creating EFI System Partition image"

EFI_IMAGE="$ISO_ROOT/boot/efi.img"

dd if=/dev/zero of="$EFI_IMAGE" bs=1M count=16
mkfs.vfat "$EFI_IMAGE"

mmd -i "$EFI_IMAGE" ::/EFI
mmd -i "$EFI_IMAGE" ::/EFI/BOOT

mcopy -i "$EFI_IMAGE" \
    "$ISO_ROOT/efi/boot/bootx64.efi" \
    ::/EFI/BOOT/BOOTX64.EFI

# ---------------------------------------------------------------------------
# 22. Create hybrid BIOS + UEFI ISO
# ---------------------------------------------------------------------------

echo "==> Assembling hybrid ISO"

ISOHPFPX=""

for f in \
    /usr/share/syslinux/isohdpfx.bin \
    /usr/lib/syslinux/isohdpfx.bin \
    /usr/lib/syslinux/bios/isohdpfx.bin
do
    if [ -s "$f" ]; then
        ISOHPFPX="$f"
        break
    fi
done

mkdir -p "$OUTPUT_DIR"

if [ -n "$ISOHPFPX" ]; then
    xorriso -as mkisofs \
        -iso-level 3 \
        -full-iso9660-filenames \
        -volid "NOZHAT" \
        -eltorito-boot boot/syslinux/isolinux.bin \
        -eltorito-catalog boot/syslinux/boot.cat \
        -no-emul-boot \
        -boot-load-size 4 \
        -boot-info-table \
        -isohybrid-mbr "$ISOHPFPX" \
        -eltorito-alt-boot \
        -e boot/efi.img \
        -no-emul-boot \
        -isohybrid-gpt-basdat \
        -output "$OUTPUT_DIR/$ISO_NAME" \
        "$ISO_ROOT"
else
    xorriso -as mkisofs \
        -iso-level 3 \
        -full-iso9660-filenames \
        -volid "NOZHAT" \
        -eltorito-boot boot/syslinux/isolinux.bin \
        -eltorito-catalog boot/syslinux/boot.cat \
        -no-emul-boot \
        -boot-load-size 4 \
        -boot-info-table \
        -eltorito-alt-boot \
        -e boot/efi.img \
        -no-emul-boot \
        -isohybrid-gpt-basdat \
        -output "$OUTPUT_DIR/$ISO_NAME" \
        "$ISO_ROOT"
fi

# ---------------------------------------------------------------------------
# 23. Verify output and create checksum
# ---------------------------------------------------------------------------

if [ ! -s "$OUTPUT_DIR/$ISO_NAME" ]; then
    echo "ERROR: ISO file was not created."
    exit 1
fi

(
    cd "$OUTPUT_DIR"
    sha256sum "$ISO_NAME" > "$ISO_NAME.sha256"
)

chmod -R a+rX "$OUTPUT_DIR"

echo
echo "============================================================"
echo " NOZHAT build finished"
echo " ISO    : $OUTPUT_DIR/$ISO_NAME"
echo " Size   : $(du -h "$OUTPUT_DIR/$ISO_NAME" | cut -f1)"
echo " SHA256 : $OUTPUT_DIR/$ISO_NAME.sha256"
echo " REPORT : $SIZE_REPORT"
echo "============================================================"
echo
echo "IMPORTANT: A successful build does not prove that the ISO"
echo "boots correctly. Test BIOS and UEFI boot before release."
