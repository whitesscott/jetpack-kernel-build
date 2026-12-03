#!/bin/bash
# Generate a PCIe C4 endpoint flash configuration for Jetson Thor (R39.2.2).
#
# Creates NEW files only; stock .conf/.dtb files are not modified:
#   Linux_for_Tegra/<name>.conf               sources <base>.conf, then adjusts ODMDATA etc.
#   Linux_for_Tegra/<name>-overlay.dts        kernel DT overlay source (kept for editing)
#   Linux_for_Tegra/kernel/dtb/<name>.dtbo    compiled overlay (flash.sh reads overlays from kernel/dtb/)
#
# What C4 endpoint mode needs (Jetson Linux r39.2.2 Developer Guide,
# "PCIe Endpoint Mode on Jetson Thor" and "Enable PCIe in a Customer CVB Design"):
#   BPMP/UPHY: uphy1-config-0 (UPHY1 lanes 0-7 = PCIe C4 x8 dual-mode),
#              pcie-c4-endpoint-enable, pcie@4 status=okay, pcie-mode=2, clk-scheme
#   Kernel DT: pcie@a808460000 (C4 RP) disabled, pcie-ep@a808460000 enabled
# uphy1-config-0 takes the lanes used by C5 x4 and MGBE0-3 in configs 7/8, so the
# overlay also disables those nodes. On the AGX Thor devkit (p4071) that means no
# NVMe (C5) boot drive and no QSFP; C4 has no connector there ("SNN on Jedha").
#
# Board-specific items this script cannot know (check your schematic):
#   - PEX_L4_RST_N (PERST#) routed to the host and pinmuxed as a GPIO input
#     (default C4 EP reset-gpios = UPHY GPIO D1; override with --perst-pin)
#   - reference clock routing / clock-select GPIOs (or use --clock sris)
#   - MB1 pinmux BCT (PINMUX_CONFIG) matching the above
set -euo pipefail

usage() {
    cat <<EOF
Usage: $0 --base <board> [options]

  --base <board>       existing flash config to build on, without .conf
                       (e.g. p3834-0000-p4071-0000-nvme, jetson-agx-thor-devkit)
  --name <name>        new config name (default: <base>-c4ep)
  --clock common|sris  common: refclk from the root port (default)
                       sris:   endpoint internal refclk, SRIS (clk-scheme=1)
  --boot-device <dev>  set EXTERNAL_DEVICE (e.g. sda1 for USB) when the base
                       config boots from a device that loses its lanes (C5 NVMe)
  --perst-pin <PN>     override C4 EP reset-gpios with UPHY GPIO <port><offset>,
                       e.g. D1 (default in tegra264.dtsi). Pinmux must match.
  --l4t <dir>          Linux_for_Tegra directory (default: next to this script)
  --force              overwrite existing generated files
  -h, --help
EOF
}

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
L4T="$SCRIPT_DIR/Linux_for_Tegra"
BASE="" NAME="" CLOCK=common BOOTDEV="" PERST="" FORCE=0

while [ $# -gt 0 ]; do
    case "$1" in
        --base)        BASE="$2"; shift 2 ;;
        --name)        NAME="$2"; shift 2 ;;
        --clock)       CLOCK="$2"; shift 2 ;;
        --boot-device) BOOTDEV="$2"; shift 2 ;;
        --perst-pin)   PERST="$2"; shift 2 ;;
        --l4t)         L4T="$(cd "$2" && pwd)"; shift 2 ;;
        --force)       FORCE=1; shift ;;
        -h|--help)     usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
    esac
done

[ -n "$BASE" ] || { usage >&2; exit 1; }
BASE="${BASE%.conf}"
NAME="${NAME:-${BASE}-c4ep}"
NAME="${NAME%.conf}"
[ -f "$L4T/$BASE.conf" ] || { echo "Not found: $L4T/$BASE.conf" >&2; exit 1; }
[ -d "$L4T/kernel/dtb" ] || { echo "Not found: $L4T/kernel/dtb" >&2; exit 1; }
command -v dtc >/dev/null || { echo "dtc not found (apt install device-tree-compiler)" >&2; exit 1; }

case "$CLOCK" in
    common) C4_ODM="pcie-c4-endpoint-enable,pcie@4_status=okay_clk-scheme=0_pcie-mode=2" ;;
    sris)   C4_ODM="pcie-c4-endpoint-enable,pcie-c4-endpoint-use-int-refclk,pcie@4_status=okay_clk-scheme=1_pcie-mode=2" ;;
    *) echo "--clock must be common or sris" >&2; exit 1 ;;
esac
# uphy1-config-0 gives all UPHY1 lanes to C4, so C5 has none; disable it in BPMP too.
ODM_ADD="uphy1-config-0,${C4_ODM},pcie@5_status=disabled"

PERST_PROP=""
if [ -n "$PERST" ]; then
    [[ "$PERST" =~ ^([A-Za-z])([0-7])$ ]] || { echo "--perst-pin wants <port letter><0-7>, e.g. D1" >&2; exit 1; }
    port=$(( $(printf '%d' "'${BASH_REMATCH[1]^^}") - 65 ))
    pin=$(( port * 8 + BASH_REMATCH[2] ))
    # TEGRA264_UPHY_GPIO(port, off) = port*8 + off; flag 1 = GPIO_ACTIVE_LOW
    PERST_PROP="reset-gpios = <&gpio_uphy ${pin} 1>;   /* UPHY GPIO ${PERST^^} */"
fi

CONF="$L4T/$NAME.conf"
DTS="$L4T/$NAME-overlay.dts"
DTBO="$L4T/kernel/dtb/$NAME.dtbo"
if [ "$FORCE" -eq 0 ]; then
    for f in "$CONF" "$DTS" "$DTBO"; do
        [ -e "$f" ] && { echo "Exists: $f (use --force)" >&2; exit 1; }
    done
fi

# --- Report the sourced config chain and any ODMDATA set in it ----------------
chain() {
    local f="$1"
    echo "$f"
    { grep -oE 'source "\$\{LDK_DIR\}/[^"]+"' "$L4T/$f" 2>/dev/null || true; } |
        sed -E 's|source "\$\{LDK_DIR\}/([^"]+)"|\1|' |
        while read -r next; do chain "$next"; done
}
echo "Config chain for $BASE.conf:"
CHAIN=$(chain "$BASE.conf")
while read -r f; do
    echo "  $f"
    grep -nE '^[^#]*\bODMDATA\b|^[^#]*EXTERNAL_DEVICE=' "$L4T/$f" 2>/dev/null | sed 's/^/      /' || true
done <<< "$CHAIN"

# --- Generated flash config ---------------------------------------------------
{
cat <<EOF
# $NAME.conf: PCIe C4 endpoint variant of $BASE.conf
# Generated by $(basename "$0") on $(date -I) (--clock $CLOCK${BOOTDEV:+ --boot-device $BOOTDEV}${PERST:+ --perst-pin $PERST})
#
# UPHY1 config 0 = PCIe C4 x8 (dual mode) on lanes 0-7. C5 x4 and MGBE0-3 lose
# their lanes; the overlay $NAME.dtbo disables them in the kernel DT.

source "\${LDK_DIR}/$BASE.conf";

# Keep the base board's ODMDATA except entries for UPHY1, MGBE speeds, C4 and C5,
# then add the C4 endpoint settings. Within one pcie@N entry, properties are
# joined with '_'; entries are separated by ','.
_c4ep_keep=""
IFS=',' read -r -a _c4ep_items <<< "\${ODMDATA:-}"
for _c4ep_i in "\${_c4ep_items[@]}"; do
	case "\${_c4ep_i}" in
		""|uphy1-config-*|mgbe[0-3]-speed-*|pcie@4_*|pcie@5_*|pcie-c4-endpoint-*) ;;
		*) _c4ep_keep+="\${_c4ep_keep:+,}\${_c4ep_i}" ;;
	esac
done
ODMDATA="\${_c4ep_keep:+\${_c4ep_keep},}$ODM_ADD";
unset _c4ep_keep _c4ep_items _c4ep_i

OVERLAY_DTB_FILE+=",$NAME.dtbo";
EOF
if [ -n "$BOOTDEV" ]; then
cat <<EOF

# C5 (NVMe on p4071) has no lanes with uphy1-config-0; boot from another device.
EXTERNAL_DEVICE="$BOOTDEV";
EOF
fi
} > "$CONF"

# --- Kernel DT overlay --------------------------------------------------------
# Applied by UEFI only when ODMDATA contains pcie-c4-endpoint-enable (board_config).
cat > "$DTS" <<EOF
// SPDX-License-Identifier: GPL-2.0-only
// PCIe C4 endpoint overlay for $NAME.conf (generated by $(basename "$0"))
/dts-v1/;
/plugin/;

/ {
	overlay-name = "PCIe C4 Endpoint (uphy1-config-0)";

	fragment@0 {
		target-path = "/bus@0";
		board_config {
			odm-data = "pcie-c4-endpoint-enable";
		};
		__overlay__ {
			/* C4 root port off, C4 endpoint on */
			pcie@a808460000 {
				status = "disabled";
			};
			pcie-ep@a808460000 {
				status = "okay";
				${PERST_PROP:-/* reset-gpios from tegra264.dtsi: UPHY GPIO D1 (PEX_L4_RST_N) */}
			};

			/* uphy1-config-0: C5 x4 and MGBE0-3 have no UPHY lanes */
			pcie@a808480000 {
				status = "disabled";
			};
			ethernet@a808a10000 {
				status = "disabled";
			};
			ethernet@a808b10000 {
				status = "disabled";
			};
			ethernet@a808d10000 {
				status = "disabled";
			};
			ethernet@a808e10000 {
				status = "disabled";
			};
		};
	};
};
EOF

dtc -q -@ -I dts -O dtb -o "$DTBO" "$DTS"

cat <<EOF

Created:
  $CONF
  $DTS
  $DTBO

ODMDATA added: $ODM_ADD

Next:
  1. Review $NAME.conf (and the ODMDATA lines listed above, if any).
     Check that the boot device does not use C5 or UPHY1 lanes.
  2. Check PERST# (PEX_L4_RST_N) wiring/pinmux and refclk on your carrier board.
  3. Flash the endpoint from Linux_for_Tegra:
       sudo ./l4t_initrd_flash.sh $NAME internal
     Then verify the BPMP DTB written with ODMDATA:
       find . -name '*bpmp*_with_odm.dtb'      # then: dtc -I dtb -O dts <file> | grep -nE 'uphy1-config|pcie-c4-endpoint|pcie@4 \{' -A4
  4. On the endpoint after boot:
       ls /sys/kernel/config/pci_ep/controllers/    # expect a808460000.pcie-ep
EOF
