#!/bin/bash
# Build kernel + NVIDIA OOT modules + DTBs from Linux_for_Tegra/source, install
# them into Linux_for_Tegra/rootfs, then chroot into the rootfs to run depmod
# and nv-update-initrd. Also stages Image and DTBs in Linux_for_Tegra/kernel/
# so flash.sh / l4t_initrd_flash.sh pick them up.
#
# Native aarch64 (Thor) only: the chroot runs rootfs binaries directly.
#
# The full OOT build already includes pcie-tegra264-ep.ko and
# tegra-pcie-dma-lib.ko (nvidia-oot/drivers/pci/controller/Makefile builds them
# when CONFIG_TEGRA_OOT_MODULE=m), so no Makefile or configs/ edits are needed.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
cd "$SCRIPT_DIR"

L4T="$SCRIPT_DIR/Linux_for_Tegra"
SRC="$L4T/source"
ROOTFS="$L4T/rootfs"
OUT="$SRC/kernel_out"

if [ "$(uname -m)" != aarch64 ]; then
    echo "This script runs on aarch64 only (it chroots into an arm64 rootfs)." >&2
    exit 1
fi
[ -d "$ROOTFS/usr/sbin" ] || { echo "Missing rootfs: $ROOTFS" >&2; exit 1; }

# shellcheck source=/dev/null
source ./jetpack-env.sh

# --- Toolchain -----------------------------------------------------------------
# The kernel and OOT Makefiles assign CC/LD themselves (CC := $(CROSS_COMPILE)gcc),
# which overrides CC/LD exported from the environment. Put plain-named symlinks
# first in PATH instead, so `gcc`, `ld`, ... resolve to the 13.2.0 toolchain.
# A binary called as `gcc` also prints the same --version line as the stock
# kernel's CONFIG_CC_VERSION_TEXT.
unset CC LD CXX
SHIM="$SCRIPT_DIR/.toolchain-shim"
mkdir -p "$SHIM"
TB="$TOOLROOT/usr/bin"
for t in gcc:aarch64-linux-gnu-gcc-13 g++:aarch64-linux-gnu-g++-13 cpp:aarch64-linux-gnu-cpp-13 \
         ld:aarch64-linux-gnu-ld ld.bfd:aarch64-linux-gnu-ld.bfd as:aarch64-linux-gnu-as \
         ar:aarch64-linux-gnu-ar nm:aarch64-linux-gnu-nm objcopy:aarch64-linux-gnu-objcopy \
         objdump:aarch64-linux-gnu-objdump strip:aarch64-linux-gnu-strip \
         readelf:aarch64-linux-gnu-readelf ranlib:aarch64-linux-gnu-ranlib; do
    ln -sfn "$TB/${t#*:}" "$SHIM/${t%%:*}"
done
export PATH="$SHIM:$PATH"
echo "Using: $(gcc --version | head -1)  /  $(ld --version | head -1)"

export ARCH=arm64
export INSTALL_MOD_PATH="$ROOTFS"

cd "$SRC"

# --- Kernel config (same flow as nvbuild-kernel-dtb-and-Modules.sh) ------------
if [ ! -f ./defconfig ]; then
    zcat /proc/config.gz > ./defconfig
else
    echo "./defconfig already exists; not overwriting it"
fi
cp ./defconfig kernel/kernel-noble/arch/arm64/configs/

read -r -p "Run make menuconfig to review/edit kernel config before building? [y/N] " response
if [[ "${response,,}" == "y" ]]; then
    make ARCH=arm64 -C kernel/kernel-noble menuconfig
fi
if [ -f kernel/kernel-noble/.config ]; then
    pushd kernel/kernel-noble >/dev/null
    make ARCH=arm64 olddefconfig
    make ARCH=arm64 savedefconfig
    cp -p defconfig arch/arm64/configs/defconfig
    popd >/dev/null
fi

# --- Build: kernel Image, in-tree modules, OOT modules, DTBs -------------------
./nvbuild.sh -o "$OUT"

KREL="$(cat "$OUT/kernel/kernel-noble/include/config/kernel.release")"
echo "Built kernel release: $KREL"
if [ -d "$ROOTFS/lib/modules" ] && [ ! -d "$ROOTFS/lib/modules/$KREL" ]; then
    echo "Note: rootfs has modules for: $(ls "$ROOTFS/lib/modules" | xargs); new release is $KREL"
fi

# --- Install into rootfs (host side; the build tree lives outside the chroot) --
# Equivalent of `make install` for the kernel: Image -> rootfs/boot/Image and
# in-tree modules_install, then OOT modules_install into updates/.
# nvbuild.sh -i uses `sudo -E make`; no compiling happens at install time.
./nvbuild.sh -o "$OUT" -i

# modules_install points lib/modules/<rel>/build at this host's kernel_out tree,
# which doesn't exist on the target. Point it back at the headers shipped in the
# rootfs (nvidia-l4t-kernel-headers owns this link).
HDRS="/usr/src/linux-headers-${KREL}-ubuntu24.04_aarch64/3rdparty/canonical/linux-noble"
if [ -d "$ROOTFS$HDRS" ]; then
    sudo ln -sfn "$HDRS" "$ROOTFS/lib/modules/$KREL/build"
else
    echo "Note: $HDRS not in rootfs; lib/modules/$KREL/build left pointing at $(readlink "$ROOTFS/lib/modules/$KREL/build")"
fi

# --- Stage Image + DTBs for flashing ------------------------------------------
# flash.sh reads Linux_for_Tegra/kernel/Image and kernel/dtb/. Keep one copy of
# the stock files the first time.
[ -e "$L4T/kernel/Image.stock" ] || cp -p "$L4T/kernel/Image" "$L4T/kernel/Image.stock"
[ -e "$L4T/kernel/dtb.stock" ]   || cp -a "$L4T/kernel/dtb" "$L4T/kernel/dtb.stock"
cp -p "$OUT/kernel/kernel-noble/arch/arm64/boot/Image" "$L4T/kernel/Image"
cp -p "$OUT"/build/nvidia-public/devicetree/generic-dtbs/*.dtb* "$L4T/kernel/dtb/"

# --- chroot: depmod + nv-update-initrd -----------------------------------------
MOUNTS=()
cleanup() {
    for ((i=${#MOUNTS[@]}-1; i>=0; i--)); do
        sudo umount -l "${MOUNTS[$i]}" 2>/dev/null || true
    done
}
trap cleanup EXIT

for m in dev dev/pts proc sys; do
    sudo mount --bind "/$m" "$ROOTFS/$m"
    MOUNTS+=("$ROOTFS/$m")
done

# depmod gets the release explicitly: inside the chroot `uname -r` is the
# running kernel, not necessarily the one just installed.
# nv-update-initrd reads the version from /boot/Image itself.
sudo chroot "$ROOTFS" /bin/bash -euc "
    /usr/sbin/depmod -a '$KREL'
    /usr/sbin/nv-update-initrd
"

cleanup
trap - EXIT

cat <<EOF

Done. Kernel $KREL installed into $ROOTFS
  rootfs/boot/Image, rootfs/boot/initrd (regenerated)
  rootfs/lib/modules/$KREL/{kernel,updates}  + depmod
  Linux_for_Tegra/kernel/Image and kernel/dtb/ updated (stock copies: Image.stock, dtb.stock)

Do NOT run apply_binaries.sh after this; it reinstalls the stock kernel and
modules from the .debs. If you need it, run it first, then this script.

To flash, from Linux_for_Tegra:
    sudo ./l4t_initrd_flash.sh jetson-agx-thor-devkit internal
EOF
