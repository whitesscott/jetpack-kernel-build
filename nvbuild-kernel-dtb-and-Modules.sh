#!/bin/bash
set -euo pipefail

export ARCH=arm64
export KERNEL_HEADERS="$PWD/Linux_for_Tegra/source/kernel/kernel-noble"
export kernel_name=noble
export INSTALL_MOD_PATH="$PWD/Linux_for_Tegra/rootfs/"
source ./jetpack-env.sh

clear

echo ""
echo ""

cd Linux_for_Tegra/source || exit 1

# On Thor this gets current .config. If on host, scp it from Thor and cp as shown.
case "$(uname -m)" in
    aarch64)
        if [ ! -f ./defconfig ]; then
            zcat /proc/config.gz > ./defconfig
        else
            echo "./defconfig already exists; not overwriting it"
        fi

        cp ./defconfig kernel/kernel-noble/arch/arm64/configs/
        ;;
    x86_64|amd64)
        echo "On x86_64: manually copy the target kernel defconfig from Thor into:"
        echo "  kernel/kernel-noble/arch/arm64/configs/defconfig"
        ;;
    *)
        echo "Unsupported architecture: $(uname -m)"
        exit 1
        ;;
esac

clear
# Optional: run menuconfig to edit kernel config before building
echo ""
echo ""
echo "During following pause, if you don't need menuconfig, open a second terminal"
echo "and cp or scp defconfig $PWD/kernel/kernel-noble/.config"
echo ""
echo ""
read -r -p "Run make menuconfig to review/edit kernel config before building? [y/N] " response
if [[ "${response,,}" == "y" ]]; then
    echo "Launching menuconfig — modify options as needed, then Save and Exit to continue the build."
    make ARCH=arm64 -C kernel/kernel-noble menuconfig
    # No need to run make olddefconfig after menuconfig — menuconfig already writes a complete .config.
    echo "menuconfig done. Continuing build..."
fi

# If menuconfig wrote a .config, normalize it and save a minimized defconfig
# back to configs/defconfig for nvbuild.sh.
if [ -f "kernel/kernel-noble/.config" ]; then
    echo "Found kernel/kernel-noble/.config; running olddefconfig and savedefconfig..."
    pushd kernel/kernel-noble >/dev/null

    make ARCH=arm64 olddefconfig
    make ARCH=arm64 savedefconfig

    cp -p defconfig arch/arm64/configs/defconfig

    popd >/dev/null

    echo ".config minimized and saved to kernel/kernel-noble/arch/arm64/configs/defconfig"
else
    echo "No kernel/kernel-noble/.config found; leaving arch/arm64/configs/defconfig unchanged."
fi

# Build kernel, modules and dtbs
# nvbuild.sh syncs kernel source into kernel_out/kernel/ before building.
read -r -p "Build modules only (m) or full kernel, modules, dtbs (A) [m/A] " response
case "$response" in
    m|M) ./nvbuild.sh -m -o "$PWD/kernel_out" ;;
    a|A) ./nvbuild.sh -o "$PWD/kernel_out" ;;
    *) echo "Invalid option '$response'. Enter 'm' for modules only or 'A' for all." ; exit 1 ;;
esac

clear
echo ""
echo ""

cat <<'EOF'
Build completed.

If building kernel for flashing, first run from Linux_for_Tegra:

    sudo ./apply_binaries.sh --openrm

To install kernel and modules to Linux_for_Tegra/rootfs, run:

    [[ "$(basename "$PWD")" == source && "$(basename "$(dirname "$PWD")")" == Linux_for_Tegra ]] || cd Linux_for_Tegra/source
    source ../../jetpack-env.sh
    ./nvbuild.sh -o "$PWD/kernel_out" -i

To flash Thor, run from Linux_for_Tegra:

    sudo ./l4t_initrd_flash.sh jetson-agx-thor-devkit internal

EOF

