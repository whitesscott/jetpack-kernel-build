#!/bin/bash
set -euo pipefail

S=~/.git/jp722/Linux_for_Tegra/source
T=~/.git/jp722/gcc-13.2.0/usr/bin
KDIR=/lib/modules/6.8.12-1029-tegra/build
D=$S/nvidia-oot/drivers/pci/controller

mkdir -p /tmp/gcc1320-shim
ln -sf $T/aarch64-linux-gnu-gcc-13 /tmp/gcc1320-shim/gcc

TC="CC=/tmp/gcc1320-shim/gcc LD=$T/aarch64-linux-gnu-ld AR=$T/aarch64-linux-gnu-ar \
    NM=$T/aarch64-linux-gnu-nm OBJCOPY=$T/aarch64-linux-gnu-objcopy \
    OBJDUMP=$T/aarch64-linux-gnu-objdump STRIP=$T/aarch64-linux-gnu-strip"

# Generate the conftest headers
cd $S
make MAKECMDGOALS=modules conftest KERNEL_HEADERS=$KDIR $TC

K="make -j$(nproc) ARCH=arm64 -C $KDIR M=$D \
   CONFIG_TEGRA_OOT_MODULE=m $TC"

$K clean
$K KCPPFLAGS="-I$S/out/nvidia-conftest -I$S/nvidia-oot/include" \
   ccflags-y="-Werror -Wmissing-prototypes" \
   modules

sudo install -m644 -D $D/{pcie-tegra264-ep,tegra-pcie-dma-lib}.ko \
     -t /lib/modules/6.8.12-1029-tegra/updates/drivers/pci/controller/
sudo depmod -a 6.8.12-1029-tegra
