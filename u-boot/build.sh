#!/bin/bash
# SPDX-License-Identifier: GPL-2.0+
# Build the CMU150 product RAM U-Boot payload from a clean U-Boot 2026.10 tree.
#
# The source tree given in UBOOT_SRC is never modified: it is copied to a
# disposable build tree under OUT_DIR, then the repo's patches and product
# files are applied there. The result is a raw ARM payload linked at
# 0x4d000000 for entry via the RAM handoff helper (`cmu_uboot`).
#
# Required environment:
#   UBOOT_SRC      clean U-Boot 2026.10 source tree
# Optional environment:
#   OUT_DIR        output/build directory (default: ${TMPDIR:-/tmp}/cmu150-uboot)
#   CROSS_COMPILE  toolchain prefix (default: arm-linux-gnueabihf-)
#   JOBS           parallel make jobs (default: nproc)
#   FACTORY_TOOB   optional factory TOOB file; appended after the raw image
#                  to produce u-boot-factory.bin (the file itself is not
#                  included in this repository)
#
# Outputs in OUT_DIR:
#   u-boot.bin          raw product payload (linked at 0x4d000000)
#   u-boot.elf          ELF with entry 0x4d000000
#   u-boot-factory.bin  only when FACTORY_TOOB is set: u-boot.bin + factory TOOB
#   build-summary.txt   config dump and artifact hashes
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UBOOT_DIR="${REPO_ROOT}/u-boot"

UBOOT_SRC="${UBOOT_SRC:-}"
OUT_DIR="${OUT_DIR:-${TMPDIR:-/tmp}/cmu150-uboot}"
CROSS_COMPILE="${CROSS_COMPILE:-arm-linux-gnueabihf-}"
JOBS="${JOBS:-$(nproc)}"
FACTORY_TOOB="${FACTORY_TOOB:-}"

TEXT_BASE="0x4d000000"
DEFCONFIG_NAME="cmu150"
PRODUCT_DEFCONFIG="cmu150_product"

BOARD_PATCH="${UBOOT_DIR}/0001-cmu150-board-port.patch"
RAM_PORT_PATCH="${UBOOT_DIR}/0002-cmu150-ram-port.patch"
DEFCONFIG_SRC="${UBOOT_DIR}/${DEFCONFIG_NAME}_defconfig"
PRODUCT_DIR="${UBOOT_DIR}/product"

while [ $# -gt 0 ]; do
	case "$1" in
		-j) JOBS="$2"; shift 2 ;;
		-j*) JOBS="${1#-j}"; shift ;;
		-h|--help) sed -n '2,30p' "$0"; exit 0 ;;
		*) echo "unknown argument: $1" >&2; exit 2 ;;
	esac
done

die() { echo "error: $*" >&2; exit 1; }

[ -n "${UBOOT_SRC}" ] || die "set UBOOT_SRC to a clean U-Boot 2026.10 source tree"
[ -d "${UBOOT_SRC}" ] || die "U-Boot source tree not found: ${UBOOT_SRC}"
[ -f "${UBOOT_SRC}/Makefile" ] || die "not a U-Boot source tree: ${UBOOT_SRC}"
[ -f "${DEFCONFIG_SRC}" ] || die "defconfig not found: ${DEFCONFIG_SRC}"
[ -f "${BOARD_PATCH}" ] || die "board patch not found: ${BOARD_PATCH}"
[ -f "${RAM_PORT_PATCH}" ] || die "RAM port patch not found: ${RAM_PORT_PATCH}"
for f in fragment main.c storage.patch console.patch label.inc; do
	[ -f "${PRODUCT_DIR}/${f}" ] || die "product file not found: ${PRODUCT_DIR}/${f}"
done
[ -z "${FACTORY_TOOB}" ] || [ -f "${FACTORY_TOOB}" ] \
	|| die "FACTORY_TOOB not found: ${FACTORY_TOOB}"
command -v "${CROSS_COMPILE}gcc" >/dev/null 2>&1 \
	|| die "toolchain not found: ${CROSS_COMPILE}gcc"
for tool in make patch python3 sha256sum sed awk od readelf stat file; do
	command -v "${tool}" >/dev/null 2>&1 || die "required tool not found: ${tool}"
done

# The patches and product files target U-Boot 2026.10 specifically.
grep -qx 'VERSION = 2026' "${UBOOT_SRC}/Makefile" \
	&& grep -qx 'PATCHLEVEL = 10' "${UBOOT_SRC}/Makefile" \
	|| die "UBOOT_SRC is not U-Boot 2026.10: ${UBOOT_SRC}"

mkdir -p "${OUT_DIR}"
OUT_DIR="$(cd "${OUT_DIR}" && pwd)"
SUMMARY="${OUT_DIR}/build-summary.txt"
: > "${SUMMARY}"
log() { echo "$*" | tee -a "${SUMMARY}"; }

log "U-Boot source: ${UBOOT_SRC}"
log "build tree:    ${OUT_DIR}/src"

# ---------------------------------------------------------------------------
# Prepare a disposable, patched source tree
# ---------------------------------------------------------------------------
SRC="${OUT_DIR}/src"
rm -rf "${SRC}"
mkdir -p "${SRC}"
cp -a "${UBOOT_SRC}/." "${SRC}/"

log "applying 0001-cmu150-board-port.patch"
patch --batch --fuzz=0 -d "${SRC}" -p1 < "${BOARD_PATCH}" | tee -a "${SUMMARY}"
log "applying 0002-cmu150-ram-port.patch"
patch --batch --fuzz=0 -d "${SRC}" -p1 < "${RAM_PORT_PATCH}" | tee -a "${SUMMARY}"

# Generate the product defconfig: base config minus the interactive/hush/FAT
# write/ext4 keys, plus the product fragment.
{
	grep -vE '^CONFIG_(BOOTCOMMAND|BOOTDELAY|FAT_WRITE|HUSH_PARSER|FS_EXT4|CMD_EXT4)=' "${DEFCONFIG_SRC}"
	cat "${PRODUCT_DIR}/fragment"
} > "${SRC}/configs/${PRODUCT_DEFCONFIG}_defconfig"

cp "${PRODUCT_DIR}/main.c" "${SRC}/common/main.c"
log "applying product/storage.patch"
patch --batch --fuzz=0 -d "${SRC}" -p1 < "${PRODUCT_DIR}/storage.patch" | tee -a "${SUMMARY}"
log "applying product/console.patch"
patch --batch --fuzz=0 -d "${SRC}" -p1 < "${PRODUCT_DIR}/console.patch" | tee -a "${SUMMARY}"
cat "${PRODUCT_DIR}/label.inc" >> "${SRC}/fs/fat/fat.c"

# ---------------------------------------------------------------------------
# Configure and build
# ---------------------------------------------------------------------------
OBJ="${OUT_DIR}/obj"
rm -rf "${OBJ}"
make -C "${SRC}" O="${OBJ}" "${PRODUCT_DEFCONFIG}_defconfig"
"${SRC}/scripts/config" --file "${OBJ}/.config" --set-val TEXT_BASE "${TEXT_BASE}"
make -C "${SRC}" O="${OBJ}" olddefconfig

CFG="${OBJ}/.config"

got="$(sed -n 's/^CONFIG_TEXT_BASE=//p' "${CFG}")"
[ "${got,,}" = "${TEXT_BASE}" ] \
	|| die "CONFIG_TEXT_BASE did not survive olddefconfig (want ${TEXT_BASE}, got ${got:-unset})"

# Required features.
for key in CMU150_PAYLOAD FIT FIT_FULL_CHECK CRC32 CMD_BOOTM CMD_BOOTZ \
	SUPPORT_RAW_INITRD BLOCK_CACHE SUPPORT_PASSING_ATAGS ENV_IS_NOWHERE \
	SILENT_CONSOLE SILENT_U_BOOT_ONLY SILENT_CONSOLE_UNTIL_ENV; do
	grep -qx "CONFIG_${key}=y" "${CFG}" || die "missing CONFIG_${key}=y"
done
grep -qx 'CONFIG_BOOTDELAY=-2' "${CFG}" || die "unexpected bootdelay"
grep -qE '^CONFIG_BOOTCOMMAND=""$' "${CFG}" || die "unexpected bootcommand"

# Must not be enabled.
for key in MMC DM_MMC MMC_WRITE CMD_MMC FS_EXT4 CMD_EXT4 NET CMD_NET \
	NETDEVICES USB_HOST_ETHER USB_ETHER_ASIX USB_ETHER_MCS7830 \
	USB_ETHER_SMSC95XX SHA256 FIT_SIGNATURE TOOLS_LIBCRYPTO \
	TOOLS_KWBIMAGE HUSH_PARSER FAT_WRITE; do
	if grep -qE "^CONFIG_${key}=(y|m)" "${CFG}"; then
		die "unexpected CONFIG_${key} enabled"
	fi
done
for key in FIT_SIGNATURE TOOLS_LIBCRYPTO HUSH_PARSER FAT_WRITE \
	MMC FS_EXT4 CMD_EXT4 NET SHA256; do
	grep -qx "# CONFIG_${key} is not set" "${CFG}" \
		|| die "CONFIG_${key} is not explicitly disabled"
done

make -C "${SRC}" O="${OBJ}" -j"${JOBS}" \
	ARCH=arm CROSS_COMPILE="${CROSS_COMPILE}"

# ---------------------------------------------------------------------------
# Verify and emit artifacts
# ---------------------------------------------------------------------------
BIN="${OUT_DIR}/u-boot.bin"
ELF="${OUT_DIR}/u-boot.elf"
install -m 644 "${OBJ}/u-boot.bin" "${BIN}"
install -m 644 "${OBJ}/u-boot" "${ELF}"

entry="$(readelf -h "${ELF}" \
	| awk -F: '/Entry point address/{print $2}' \
	| tr -d '[:space:]')"
size="$(stat -c %s "${BIN}")"
sha="$(sha256sum "${BIN}" | awk '{print $1}')"
first_bytes="$(od -An -tx1 -N4 "${BIN}" | tr -d '[:space:]')"
first_word="$(od -An -tx4 -N4 "${BIN}" | tr -d '[:space:]')"

[ -n "${entry}" ] || die "could not read ELF entry from ${ELF}"
[ "${entry,,}" = "${TEXT_BASE}" ] \
	|| die "ELF entry ${entry} != CONFIG_TEXT_BASE ${TEXT_BASE}"
[ "${size}" -gt 0 ] || die "empty binary: ${BIN}"
[ "${first_bytes}" != "d12020d1" ] \
	|| die "u-boot.bin starts with an i.MX IVT header, not raw U-Boot"
[ "${first_word:0:2}" = "ea" ] \
	|| die "u-boot.bin does not start with an ARM branch (first word 0x${first_word})"
[ ! -e "${OBJ}/spl/u-boot-spl.bin" ] \
	|| die "unexpected SPL build output in ${OBJ}/spl"

log ""
log "artifact: ${BIN}"
log "  size:   ${size} bytes"
log "  sha256: ${sha}"
log "  entry:  ${entry}"
log "  first word: 0x${first_word} (ARM branch; bytes ${first_bytes}, no IVT header)"

if [ -n "${FACTORY_TOOB}" ]; then
	PAYLOAD="${OUT_DIR}/u-boot-factory.bin"
	cat "${BIN}" "${FACTORY_TOOB}" > "${PAYLOAD}"
	psize="$(stat -c %s "${PAYLOAD}")"
	psha="$(sha256sum "${PAYLOAD}" | awk '{print $1}')"
	log "factory payload: ${PAYLOAD}"
	log "  size:   ${psize} bytes (u-boot.bin + ${FACTORY_TOOB})"
	log "  sha256: ${psha}"
fi

log ""
log "config (selected):"
for key in TEXT_BASE CMU150_PAYLOAD FIT FIT_FULL_CHECK CRC32 CMD_BOOTM \
	CMD_BOOTZ SUPPORT_RAW_INITRD BLOCK_CACHE SUPPORT_PASSING_ATAGS \
	ENV_IS_NOWHERE SILENT_CONSOLE SILENT_U_BOOT_ONLY SILENT_CONSOLE_UNTIL_ENV \
	BOOTDELAY MMC DM_MMC MMC_WRITE CMD_MMC FS_EXT4 CMD_EXT4 NET CMD_NET \
	SHA256 FIT_SIGNATURE HUSH_PARSER FAT_WRITE; do
	line="$(grep -m1 -E "^(# )?CONFIG_${key}(=| is not set)" "${CFG}" || true)"
	log "  ${line:-CONFIG_${key}=<missing>}"
done
log ""
log "done. summary: ${SUMMARY}"
