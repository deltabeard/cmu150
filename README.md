# CMU150 RAM handoff and serial bootstrap

Tools for booting a custom Linux kernel or U-Boot on a CMU150 from the running stock firmware, plus a serial bootstrap that enables SSH on the stock firmware. Intended for isolated bench testing only.

The handoff code runs from RAM and does not access internal storage, but it discards the running kernel without an orderly shutdown, so pending writes can be lost. Any kernel, DTB or U-Boot payload supplied to the handoff tools runs with full control of the hardware. The SSH helper stops the stock firewall at runtime and can install an RSA public key in the config partition.

> [!NOTE]
> AI tools were used to help develop this repository, including its code and documentation. Review and test everything before relying on it.

> [!CAUTION]
> This work is provided "as is" and without warranty of any kind. Use it at your own risk; it is intended for isolated bench testing on compatible hardware.

## Index

| Path | Purpose |
|---|---|
| [`ssh/cmu_ssh_setup.ps1`](ssh/cmu_ssh_setup.ps1) | Host-side serial bootstrap: logs in over UART, uploads the helper and key, configures `ssh cmu` |
| [`ssh/cmu_ssh_remote.sh`](ssh/cmu_ssh_remote.sh) | On-device script run over serial to stop the firewall and install the key |
| [`ram-handoff/bin/cmu_kernel.ko`](ram-handoff/bin/cmu_kernel.ko) | Prebuilt staging module for the stock `3.0.35` kernel (`3.0.35 SMP preempt mod_unload ARMv7`) |
| [`ram-handoff/bin/cmu_stage`](ram-handoff/bin/cmu_stage) | Prebuilt static ARM helper: stages a `zImage` + DTB and starts the kernel handoff |
| [`ram-handoff/bin/cmu_uboot`](ram-handoff/bin/cmu_uboot) | Prebuilt static ARM helper: stages and enters a RAM U-Boot payload |
| [`ram-handoff/src/`](ram-handoff/src) | Module, helper, linker-script and trampoline sources |
| [`ram-handoff/build.sh`](ram-handoff/build.sh) | Rebuilds the module and both helpers |
| [`u-boot/cmu150_defconfig`](u-boot/cmu150_defconfig) | U-Boot 2026.10 RAM configuration linked at `0x4d000000` |
| [`u-boot/0001-cmu150-ram-port.patch`](u-boot/0001-cmu150-ram-port.patch) | Board port patch for a clean U-Boot 2026.10 tree |
| [`LICENSE`](LICENSE) | GPL-2.0-only license text |

## SSH over UART

The stock firmware exposes UART2 as `ttymxc1` at `115200 8N1`. The console login is `cmu`, and SSH runs on port `36000` with key-only authentication (RSA keys; Ed25519 is not supported by the stock server).

1. Connect a USB-UART adapter to the console and note its port (for example `COM4`). Assert DTR on the adapter; some bridges do not forward UART traffic without it.
2. Run the host bootstrap from PowerShell:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass `
  -File ssh\cmu_ssh_setup.ps1 `
  -Port COM4 -SerialPassword '<serial-password>'
```

If the serial console is already logged in as root, omit `-SerialPassword`.

The script creates `~/.ssh/id_rsa_cmu` if needed, logs in over serial, uploads `cmu_ssh_remote.sh`, stops the stock firewall, adds the public key to `/config-mfg/authorized_keys`, and activates it immediately. The key is also committed with the stock config update helper so it survives reboots; that step writes the config partition. Use `-SkipFirewall` or `-SkipKeyInstall` to skip either change.

The script then writes a managed `Host cmu` block to `~/.ssh/config`, detects the unit address (`wlan0`, then `usb0`, then `eth0`), tests key login, and opens a terminal. Afterwards:

```sh
ssh cmu
```

The firewall stop is runtime-only and must be repeated after a reboot. Pass `-CmuHost <address>` if automatic address detection is not suitable.

Security note: this disables the stock firewall, creates an unencrypted local RSA key, and accepts a new host key on first connection. Restore the firewall and remove the key when bench work is done.

## Boot a Linux kernel from stock firmware

This path enters a new ARM Linux kernel from the running stock kernel. It requires root on the unit (for example via `ssh cmu`) and a target `zImage` and DTB prepared for the CMU150.

```sh
scp ram-handoff/bin/cmu_kernel.ko ram-handoff/bin/cmu_stage /path/to/zImage /path/to/dtb cmu:/tmp/
ssh cmu 'addr=$(awk "/ kallsyms_lookup_name$/{print \$1; exit}" /proc/kallsyms); insmod /tmp/cmu_kernel.ko kallsyms_addr=0x$addr'
ssh cmu '/tmp/cmu_stage /tmp/zImage /tmp/dtb'
```

How it works:

1. `cmu_kernel.ko` resolves the helper symbols the stock kernel does not export, allocates a 16 MiB contiguous staging block, and creates `/dev/cmu_handoff`. Check `dmesg | grep CMU_KERNEL` for `CMU_KERNEL stage pa=...` and `CMU_KERNEL ready /dev/cmu_handoff`.
2. `cmu_stage` copies the `zImage` to offset `0x000000` and the DTB to offset `0xA00000`, then sends ioctl `0x4301`.
3. The module quiesces inherited UART2/GPT interrupts and GIC pending bits, calls `smp_send_stop()`, masks IRQ/FIQ, flushes the inner and outer caches, switches to reboot identity mappings, and enters the embedded trampoline.
4. The trampoline turns off the MMU, caches and TLB, then jumps to the `zImage` with `r0 = 0`, `r1 = ~0`, `r2 = physical DTB`.

Direct entry requires the staging block in `[0x42000000, 0x4f000000)`; otherwise `cmu_stage` fails at the ioctl. The target kernel and DTB are not included in this repository. The handoff code itself performs no storage access or writes. A reset or watchdog timeout returns to the stock boot chain.

## RAM U-Boot handoff

The same module can enter a raw U-Boot binary from RAM. Supply a U-Boot build linked at the destination address; for a copy-mode handoff the destination can be the normal U-Boot link address (for example `0x4d000000`):

```sh
scp ram-handoff/bin/cmu_kernel.ko ram-handoff/bin/cmu_uboot /path/to/uboot-ram.bin cmu:/tmp/
ssh cmu 'addr=$(awk "/ kallsyms_lookup_name$/{print \$1; exit}" /proc/kallsyms); insmod /tmp/cmu_kernel.ko kallsyms_addr=0x$addr'
ssh cmu '/tmp/cmu_uboot /tmp/uboot-ram.bin 0x4d000000'
```

`cmu_uboot <payload> [copy_pa]` loads the payload into `/dev/cmu_handoff`. With `copy_pa` set to a 4-byte-aligned address in `[0x10000000, 0x50000000)`, the module enters the U-Boot trampoline, which masks IRQ/FIQ, turns off the MMU, caches and TLB, copies the payload from the staging block to `copy_pa`, and jumps there with `r0`-`r3` cleared. If `copy_pa` is omitted, zero, or equal to the staging block base, the payload must already be linked at the staging block address and is entered in place without copying; `cmu_uboot` still prints its generic copy message when an address is supplied.

The U-Boot payload must be a raw ARM binary (no SPL or IVT header) linked at `copy_pa`. It runs entirely in RAM and can load the next kernel/DTB from USB without touching internal storage. The payload itself is not included here.

### Serial capture

Representative UART2 capture assembled from bench boot logs: module initialisation, entry into RAM U-Boot, USB load, and the start of the new kernel. Unrelated stock userspace output and hardware-identifying lines are elided with `...`. The kernel runs with `loglevel=3`, so its initramfs is the first visible kernel output.

```text
/tmp # insmod /tmp/cmu_kernel.ko kallsyms_addr=0x800b1aac
[  529.076060] CMU_KERNEL stage pa=0x4d000000 size=0x1000000
[  529.079230] CMU_KERNEL ready /dev/cmu_handoff
/tmp # /tmp/cmu_uboot /tmp/uboot-ram-4d000000.bin 0x4d000000
staged; triggering U-Boot copy to 4d000000

U-Boot 2026.10 (Dec 24 2026 - 12:50:34 +0000)
...
Board: CMU150
DRAM:  1 GiB
CMU150: CPU1 held in reset (SCR=0x00000520)
...
USB EHCI 1.00
Bus usb@2184000: 2 USB Device(s) found
...
CMU150: boot.itb 8281492 bytes
...
   Verifying Hash Integrity ... sha256+ OK
...
Starting kernel ...


CMU150-INITRAMFS: boot-only init starting
CMU150-INITRAMFS: cmdline: console=ttymxc1,115200 cma=0 quiet loglevel=3 cmu150.volume=LABEL=CMU150OS
```

In this capture the staging base and destination were both `0x4d000000`, so U-Boot was entered in place despite the helper's copy message. The capture used a FIT-booting build of the same board port; the configuration below boots a `zImage` + DTB pair from USB.

Hardware notes from the CMU150 port:

- The exposed USB socket is the OTG controller in host mode. Drive OTG VBUS (GPIO 111) high before `usb start`; GPIO 95 controls the separate host1 rail.
- Disable `CONFIG_SYS_MALLOC_CLEAR_ON_INIT`. Clearing the 10 MB malloc area hung during `mem_malloc_init()` on this board.
- The stock kernel's `smp_send_stop()` can leave CPU1 spinning with the old MMU, caches and SCU active. Before starting any kernel from U-Boot, clear `SRC_GPR3`/`SRC_GPR4`, clear `CORE1_ENABLE`, assert `CORE1_RST`, and poll for self-clear.
- When using an appended fallback image, copy that image's initrd out of the kernel decompression range before `bootz`.

## U-Boot configuration

The included configuration targets U-Boot 2026.10 and builds a raw RAM payload linked at `0x4d000000`, matching the `cmu_uboot` example. Apply the board port patch to a clean U-Boot 2026.10 source tree, then build:

```sh
cd /path/to/u-boot-2026.10
patch -p1 < /path/to/cmu150/u-boot/0001-cmu150-ram-port.patch
make O=build cmu150_defconfig
make O=build -j"$(nproc)" ARCH=arm CROSS_COMPILE=arm-linux-gnueabihf-
```

The result is `build/u-boot.bin`. Copy it to the unit as `/tmp/uboot-ram.bin` and enter it with `cmu_uboot` as shown above.

The default boot command runs `usb start`, loads `zImage` and `dtb-full.dtb` from FAT partition 1 on USB device 0 (`usb 0:1`) into RAM, and calls `bootz`. Edit `CONFIG_BOOTCOMMAND` in the defconfig or override the environment at the U-Boot prompt for a different USB layout or boot protocol.

The patch reuses an upstream reference board target and keeps upstream file paths and Kconfig symbols so it applies cleanly; CMU150 overrides are gated by `CONFIG_CMU150_BOARD`. No fallback image or firmware is included. A fallback path requires a user-supplied payload, preservation before U-Boot relocation, and a custom boot command.

## Binaries and rebuild

The committed binaries in `ram-handoff/bin/` are built from the sources in `ram-handoff/src/`. Rebuild them with an ARM cross compiler and a prepared Linux 3.0.35 tree matching the target kernel ABI:

```sh
KSRC=/path/to/linux-3.0.35 \
KOUT=/path/to/linux-3.0.35-build \
CROSS_COMPILE=arm-linux-gnueabihf- \
  bash ram-handoff/build.sh
```

## License

Repository content is GPL-2.0-only, except the U-Boot configuration and port patch, which carry compatible GPL-2.0+ terms in their headers. See [`LICENSE`](LICENSE).
