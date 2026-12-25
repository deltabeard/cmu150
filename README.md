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
| [`u-boot/cmu150_defconfig`](u-boot/cmu150_defconfig) | U-Boot 2026.10 base configuration (patched board port) |
| [`u-boot/0001-cmu150-board-port.patch`](u-boot/0001-cmu150-board-port.patch) | Board Kconfig/`CONFIG_CMU150_PAYLOAD` port patch for a clean U-Boot 2026.10 tree |
| [`u-boot/0002-cmu150-ram-port.patch`](u-boot/0002-cmu150-ram-port.patch) | CMU150 RAM hardware port (DTB, pinmux, USB OTG/VBUS, console, CPU1 reset) |
| [`u-boot/product/`](u-boot/product) | Product RAM configuration fragment, boot loop, storage/console patches and FAT label helper |
| [`u-boot/build.sh`](u-boot/build.sh) | Self-contained product RAM U-Boot builder (`UBOOT_SRC` -> raw payload at `0x4d000000`) |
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

Representative UART2 capture assembled from bench boot logs using the product RAM payload: module initialisation, entry into RAM U-Boot, the compact four-line product boot output, and handoff to Linux. Unrelated stock userspace/initramfs output and hardware-identifying lines are elided with `...`.

```text
/tmp # insmod /tmp/cmu_kernel.ko kallsyms_addr=0x800b1aac
[  529.076060] CMU_KERNEL stage pa=0x4d000000 size=0x1000000
[  529.079230] CMU_KERNEL ready /dev/cmu_handoff
/tmp # /tmp/cmu_uboot /tmp/uboot-ram-4d000000.bin 0x4d000000
staged; triggering U-Boot copy to 4d000000

U-Boot 2026.10 CMU150 i.MX6Q
CMU150: USB 0:1 boot.itb 8712296 B
CMU150: FIT CRC32 OK
Starting kernel ...
...
CMU150-INITRAMFS: boot-only init starting
CMU150-INITRAMFS: cmdline: console=ttymxc1,115200 cma=0 quiet loglevel=3 cmu150.volume=LABEL=CMU150OS
```

In this capture the staging base and destination were both `0x4d000000`, so U-Boot was entered in place despite the helper's copy message. On any failure path the product payload re-enables the normal console and prints full USB/READ10/BOT/FIT/fallback diagnostics; the four-line output is only the success path.

Hardware notes from the CMU150 port:

- The exposed USB socket is the OTG controller in host mode. Drive OTG VBUS (GPIO 111) high before `usb start`; GPIO 95 controls the separate host1 rail. The product build additionally waits 100 ms for USB power-good (`usb_pgood_delay=100`, 1000 ms debounce timeout) and 10 ms board VBUS settle.
- Disable `CONFIG_SYS_MALLOC_CLEAR_ON_INIT`. Clearing the 10 MB malloc area hung during `mem_malloc_init()` on this board.
- The stock kernel's `smp_send_stop()` can leave CPU1 spinning with the old MMU, caches and SCU active. Before starting any kernel from U-Boot, clear `SRC_GPR3`/`SRC_GPR4`, clear `CORE1_ENABLE`, assert `CORE1_RST`, and poll for self-clear.
- When using an appended fallback image, copy that image's initrd out of the kernel decompression range before `bootz`.

## U-Boot configuration

The U-Boot text inputs target a clean U-Boot 2026.10 source tree. `cmu150_defconfig` is the base configuration; the product payload is built by `u-boot/build.sh`, which copies `UBOOT_SRC` to a disposable build tree, applies both board patches plus the product changes, generates `cmu150_product_defconfig` from the base defconfig and `product/fragment`, sets `CONFIG_TEXT_BASE=0x4d000000`, and verifies the required/disabled Kconfig assertions before emitting a raw ARM payload.

```sh
UBOOT_SRC=/path/to/u-boot-2026.10 \
OUT_DIR=/path/to/output \
CROSS_COMPILE=arm-linux-gnueabihf- \
  bash u-boot/build.sh -j"$(nproc)"
```

Outputs are `u-boot.bin` (raw payload linked at `0x4d000000`), `u-boot.elf` (same image, ELF entry `0x4d000000`) and `build-summary.txt` (artifact hashes and selected config). No factory blob is included; if `FACTORY_TOOB=/path/to/factory.toob` is supplied, the script also writes `u-boot-factory.bin` as `u-boot.bin` followed by that file. Copy the raw payload to the unit as `/tmp/uboot-ram-4d000000.bin` and enter it with `cmu_uboot` as shown above.

The product build (`u-boot/product/`):

- Boots `/CMU150/boot.itb` from the USB FAT32 partition labelled `CMU150OS` (scanned across USB LUNs/partitions, with one retry on discovery/I/O failure and fallback to the embedded factory kernel/initramfs).
- Keeps success output compact at four lines (banner, `boot.itb` size, `FIT CRC32 OK`, `Starting kernel ...`), using silent-console options with direct serial writes; failure paths restore the full console and diagnostics.
- Verifies the FIT once with CRC32 (`FIT_FULL_CHECK=y`, `CRC32=y`; `SHA256`, `FIT_SIGNATURE` and host crypto are disabled), loading the FIT once in a single FAT pass.
- Boots the kernel zImage directly from the validated FIT buffer with `bootz` (no 8.2 MB kernel copy); only the ramdisk and FDT are copied to `0x14000000`/`0x15000000`.
- Uses stock 240-sector READ(10) transfers with 100/50/50 us command/data pacing, retries, short-read/CSW checks and BOT error handling.
- Configures 100 ms USB power-good (`usb_pgood_delay=100`) plus 10 ms board VBUS settle, preserving the 1000 ms connect/debounce timeout, and passes `usb-storage.delay_use=0`.
- Disables `MMC`/`DM_MMC`/`CMD_MMC`, `FS_EXT4`/`CMD_EXT4`, `NET`/`CMD_NET`/USB Ethernet and `SHA256`; `FAT_WRITE`, `HUSH_PARSER` and `FIT_SIGNATURE` are also off.

The base `cmu150_defconfig` links at the TOOB entry address `0x10808200` and retains the original staging boot command for reference; the product build applies the fragment and relinks at `0x4d000000` for RAM handoff. `0001-cmu150-board-port.patch` patches the nitrogen6x board Kconfig/C file, and `0002-cmu150-ram-port.patch` adds the CMU150 RAM port on top (board DTB, pinmux, USB OTG/VBUS setup, console handling and CPU1 reset). Keep the patches stacked in numeric order. The patches reuse upstream file paths and Kconfig symbols so they apply cleanly; CMU150 overrides are gated by `CONFIG_CMU150_PAYLOAD`.

No factory image, firmware or fallback blob is included.

## Binaries and rebuild

The committed binaries in `ram-handoff/bin/` are built from the sources in `ram-handoff/src/`. Rebuild them with an ARM cross compiler and a prepared Linux 3.0.35 tree matching the target kernel ABI:

```sh
KSRC=/path/to/linux-3.0.35 \
KOUT=/path/to/linux-3.0.35-build \
CROSS_COMPILE=arm-linux-gnueabihf- \
  bash ram-handoff/build.sh
```

## License

Repository content is GPL-2.0-only, except the U-Boot configuration, patches, product sources and build script, which carry compatible GPL-2.0+ terms in their headers. See [`LICENSE`](LICENSE).
