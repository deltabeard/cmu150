#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# Rebuild cmu_kernel.ko, cmu_stage and cmu_uboot.
#
# Requirements:
#   - ARM cross compiler (default prefix arm-linux-gnueabihf-)
#   - Linux 3.0.35 source tree prepared for the target module ABI in KSRC/KOUT
#
# Environment:
#   KSRC         kernel source tree (required for the module)
#   KOUT         kernel build output tree (defaults to KSRC)
#   CROSS_COMPILE  toolchain prefix (default arm-linux-gnueabihf-)
#   OUT_DIR      output directory (default ./bin)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${HERE}/src"
OUT="${OUT_DIR:-${HERE}/bin}"
CROSS="${CROSS_COMPILE:-arm-linux-gnueabihf-}"

: "${KSRC:?set KSRC to the Linux 3.0.35 source tree}"
KOUT="${KOUT:-${KSRC}}"

command -v "${CROSS}gcc" >/dev/null || { echo "missing ${CROSS}gcc" >&2; exit 1; }
command -v python3 >/dev/null || { echo "missing python3" >&2; exit 1; }
[ -d "${KSRC}" ] || { echo "KSRC not found: ${KSRC}" >&2; exit 1; }
[ -d "${KOUT}" ] || { echo "KOUT not found: ${KOUT}" >&2; exit 1; }

mkdir -p "${OUT}"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

make_blob() {
	local name="$1"
	local elf="${WORK}/${name}.elf"
	local bin="${WORK}/${name}.bin"
	local hdr="${WORK}/mod/${name}_blob.h"

	"${CROSS}gcc" -marm -march=armv7-a -mfloat-abi=soft -static -no-pie \
		-nostdlib -fno-pic -fno-pie -fno-unwind-tables \
		-fno-asynchronous-unwind-tables \
		-Wl,-T,"${SRC}/trampoline.ld" -Wl,--build-id=none -Wl,-N \
		-o "${elf}" "${SRC}/${name}.S"
	"${CROSS}objcopy" -O binary "${elf}" "${bin}"

	python3 - "${bin}" "${hdr}" "${name}" <<'PY'
import sys

data = open(sys.argv[1], "rb").read()
sym = sys.argv[3] + "_blob"
out = [
    f"/* generated from {sys.argv[3]}.bin */",
    f"static const unsigned char {sym}[] = {{",
]
for i in range(0, len(data), 16):
    out.append("    " + ", ".join(f"0x{b:02x}" for b in data[i:i + 16]) + ",")
out.append("};")
out.append(f"static const unsigned int {sym}_len = {len(data)};")
open(sys.argv[2], "w").write("\n".join(out) + "\n")
PY
}

mkdir -p "${WORK}/mod"
cp "${SRC}/cmu_kernel.c" "${WORK}/mod/cmu_kernel.c"
printf 'obj-m += cmu_kernel.o\n' > "${WORK}/mod/Makefile"
make_blob trampoline
make_blob uboot_trampoline

export ARCH=arm
export CROSS_COMPILE="${CROSS}"
export KCFLAGS="${KCFLAGS:--std=gnu89 -Wno-error -fno-pic -fno-pie -fno-unwind-tables -fno-asynchronous-unwind-tables}"
export LOCALVERSION=""

if [ "${KOUT}" = "${KSRC}" ]; then
	make -C "${KSRC}" ARCH=arm CROSS_COMPILE="${CROSS}" \
		M="${WORK}/mod" modules
else
	make -C "${KSRC}" O="${KOUT}" ARCH=arm CROSS_COMPILE="${CROSS}" \
		M="${WORK}/mod" modules
fi

install -m 0644 "${WORK}/mod/cmu_kernel.ko" "${OUT}/cmu_kernel.ko"

for name in cmu_stage cmu_uboot; do
	"${CROSS}gcc" -O2 -static -no-pie -nostdlib -fno-pic -fno-pie \
		-fno-stack-protector -ffreestanding -marm -march=armv7-a \
		-mfloat-abi=soft \
		-Wl,-T,"${SRC}/cmu_stage.ld" -Wl,--build-id=none \
		-o "${OUT}/${name}" "${SRC}/${name}.c"
done

"${CROSS}strip" --strip-debug "${OUT}/cmu_kernel.ko" 2>/dev/null || true
ls -l "${OUT}/cmu_kernel.ko" "${OUT}/cmu_stage" "${OUT}/cmu_uboot"
