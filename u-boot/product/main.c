// SPDX-License-Identifier: GPL-2.0+
/* CMU150 RAM product build only. No interactive main loop. */
#include <asm/global_data.h>
#include <blk.h>
#include <cli.h>
#include <command.h>
#include <console.h>
#include <dm.h>
#include <env.h>
#include <fat.h>
#include <fs.h>
#include <hang.h>
#include <image.h>
#include <init.h>
#include <part.h>
#include <serial.h>
#include <usb.h>
#include <version.h>
#include <linux/delay.h>
#include <linux/libfdt.h>

DECLARE_GLOBAL_DATA_PTR;

/*
 * The FIT file is read to 0x12000000 so the kernel zImage inside it can be
 * booted in place: its AUTO_ZRELADDR region is 0x10000000, clear of the FIT
 * buffer. Only the small ramdisk and FDT are copied to their usual addresses.
 */
#define FIT_ADDR ((void *)0x12000000)
#define FIT_MAX  0x1000000
#define CONFIG_NAME "cmu150-usb-os"

#define RAMDISK_LOAD 0x14000000
#define FDT_LOAD     0x15000000

int cmu150_label(void);
extern bool cmu150_read_failed;

struct fit_info {
	u32 file_size;
	struct {
		const char *name;
		u32 addr;
		u32 size;
	} part[3];
};

static struct fit_info fit_info;
static int boot_devnum, boot_part;

/* Re-enable normal console output once a failure path is reached. */
static void cmu150_console_on(void)
{
	if (IS_ENABLED(CONFIG_SILENT_CONSOLE) && gd)
		gd->flags &= ~GD_FLG_SILENT;
}

static bool string_is(const void *fit, int node, const char *key, const char *want)
{
	int len;
	const char *s = fdt_getprop(fit, node, key, &len);

	return s && len == strlen(want) + 1 && !memcmp(s, want, len);
}

static bool addr_is(const void *fit, int node, const char *key, u32 addr)
{
	int len;
	const fdt32_t *p = fdt_getprop(fit, node, key, &len);

	return p && len == 4 && fdt32_to_cpu(*p) == addr;
}

/* Hash all external data in the FIT buffer before booting any component.
 * The image hashes don't cover the configuration or destination addresses. */
static bool valid_fit(const void *fit, int size)
{
	static const struct {
		const char *name, *type;
		u32 load, limit;
	} spec[] = {
		{ "kernel", "kernel", 0x12000000, FIT_MAX },
		{ "ramdisk", "ramdisk", 0x14000000, FIT_MAX },
		{ "fdt", "flat_dt", 0x15000000, 0x100000 },
	};
	int cfg, images, i, prop;
	u32 base;

	memset(&fit_info, 0, sizeof(fit_info));
	fit_info.file_size = size;
	if (size < sizeof(struct fdt_header) || size > FIT_MAX ||
	    fit_check_format(fit, size))
		return false;
	base = ALIGN(fdt_totalsize(fit), 4);
	if (base >= size)
		return false;
	cfg = fdt_path_offset(fit, "/configurations/" CONFIG_NAME);
	images = fdt_path_offset(fit, "/images");
	if (cfg < 0 || images < 0 ||
	    !string_is(fit, fdt_path_offset(fit, "/configurations"),
		       "default", CONFIG_NAME))
		return false;
	/* Disallow additional bootm component references (loadables, etc.). */
	fdt_for_each_property_offset(prop, fit, cfg) {
		const char *key;
		if (!fdt_getprop_by_offset(fit, prop, &key, NULL) ||
		    (strcmp(key, "description") && strcmp(key, "kernel") &&
		     strcmp(key, "ramdisk") && strcmp(key, "fdt")))
			return false;
	}
	for (i = 0; i < ARRAY_SIZE(spec); i++) {
		const char *name = spec[i].name;
		int n = fdt_subnode_offset(fit, images, name);
		int h, len, hlen;
		u32 off, bytes;
		const u8 *data, *val;
		u8 hash[64];

		if (n < 0 || !string_is(fit, cfg, name, name) ||
		    !string_is(fit, n, "type", spec[i].type) ||
		    !string_is(fit, n, "arch", "arm") ||
		    !string_is(fit, n, "compression", "none") ||
		    !addr_is(fit, n, "load", spec[i].load) ||
		    fdt_getprop(fit, n, "data-position", NULL) ||
		    fdt_getprop(fit, n, "data", NULL) ||
		    fit_image_get_data_offset(fit, n, &off) ||
		    fit_image_get_data_size(fit, n, &bytes) ||
		    off > size - base || bytes > size - base - off ||
		    bytes < 48 || bytes > spec[i].limit)
			return false;
		h = fdt_first_subnode(fit, n);
		if (h < 0 || strcmp(fdt_get_name(fit, h, NULL), "hash-1") ||
		    fdt_next_subnode(fit, h) >= 0 ||
		    !string_is(fit, h, "algo", "crc32") ||
		    fdt_getprop(fit, h, FIT_IGNORE_PROP, NULL))
			return false;
		val = fdt_getprop(fit, h, "value", &len);
		if (!val || len != 4)
			return false;
		data = fit + base + off;
		if (calculate_hash(data, bytes, "crc32", hash, &hlen) ||
		    hlen != 4 || memcmp(hash, val, 4)) {
			cmu150_console_on();
			printf("crc32 error!\nBad hash value for 'hash-1' hash "
			       "node in '%s' image node\n", name);
			return false;
		}
		if (i != 2 && !string_is(fit, n, "os", "linux"))
			return false;
		if ((!i && (!addr_is(fit, n, "entry", spec[i].load) ||
			    memcmp(data + 36, "\x18\x28\x6f\x01", 4))) ||
		    (i == 1 && memcmp(data, "\x28\xb5\x2f\xfd", 4)) ||
		    (i == 2 && fdt_check_full(data, bytes)))
			return false;
		fit_info.part[i].name = name;
		fit_info.part[i].addr = (u32)(unsigned long)data;
		fit_info.part[i].size = bytes;
	}
	return true;
}

/* Retry only discovery/I/O failures. Never narrow an ambiguous selection. */
static int scan_volume(void)
{
	struct udevice *dev;
	struct blk_desc *selected = NULL;
	int part = 0, ret, seen = 0;
	bool incomplete = false;

	ret = usb_init();
	if (ret < 0) {
		cmu150_console_on();
		printf("CMU150: usb_init failed %d\n", ret);
		return -EIO;
	}
	/* DM probes LUNs during usb_init; this reports the storage count. */
	usb_stor_scan(1);
	for (ret = blk_first_device(UCLASS_USB, &dev); !ret;
	     ret = blk_next_device(&dev)) {
		struct blk_desc *desc = dev_get_uclass_plat(dev);
		struct disk_partition info;
		int p;

		seen++;
		printf("CMU150: usb %d lun %u blocks %llu table %u\n",
		       desc->devnum, desc->lun, (unsigned long long)desc->lba,
		       desc->part_type);
		if (!desc->lba)
			continue;
		/* Let part_get_info probe UNKNOWN instead of rejecting it. */
		for (p = 1; p <= 4; p++) {
			int label;

			memset(&info, 0, sizeof(info));
			if (part_get_info(desc, p, &info) || !info.size)
				continue;
			printf("CMU150: usb %d:%d type %02x start %llu\n",
			       desc->devnum, p, info.sys_ind,
			       (unsigned long long)info.start);
			/* DOS PBR pseudo-partitions alias the whole disk. */
			if (desc->part_type != PART_TYPE_DOS || !info.start)
				break;
			if (fat_set_blk_dev(desc, &info)) {
				cmu150_console_on();
				printf("CMU150: no readable FAT header\n");
				if (info.sys_ind == 0x0b || info.sys_ind == 0x0c)
					incomplete = true;
				continue;
			}
			label = cmu150_label();
			if (label < 0) {
				cmu150_console_on();
				puts("CMU150: FAT label read failed\n");
				incomplete = true;
				continue;
			}
			if (label && selected) {
				cmu150_console_on();
				puts("CMU150: ambiguous CMU150OS\n");
				return -EEXIST;
			}
			if (label) {
				selected = desc;
				part = p;
			}
		}
	}
	if (ret != -ENODEV || incomplete || !seen || cmu150_read_failed) {
		cmu150_console_on();
		printf("CMU150: incomplete USB scan (blocks=%d rc=%d)\n", seen, ret);
		return -EIO;
	}
	if (!selected) {
		cmu150_console_on();
		puts("CMU150: no CMU150OS FAT32 partition\n");
		return -ENOENT;
	}
	printf("CMU150: selected usb %d:%d\n", selected->devnum, part);
	if (fat_register_device(selected, part)) {
		cmu150_console_on();
		puts("CMU150: FAT reselect failed\n");
		return -EIO;
	}
	boot_devnum = selected->devnum;
	boot_part = part;
	return 0;
}

/* One directory walk. fat_size retries failed file lookups as directories,
 * which can hide an I/O failure behind -ENOTDIR. */
static int load_fit(void)
{
	static const char * const files[] = {
		"system.squashfs", "version.txt", "config.ini", "boot.itb",
	};
	struct fs_dir_stream *dir;
	struct fs_dirent *dent;
	loff_t len = 0;
	unsigned int found = 0;
	int i, ret, left = 4096;

	ret = fat_opendir("/CMU150", &dir);
	if (ret) {
		cmu150_console_on();
		printf("CMU150: open /CMU150 rc=%d\n", ret);
		return cmu150_read_failed ? -EIO : -EINVAL;
	}
	while (left-- && !fat_readdir(dir, &dent)) {
		if (dent->type != FS_DT_REG || dent->size <= 0)
			continue;
		for (i = 0; i < ARRAY_SIZE(files); i++) {
			if (strcasecmp(files[i], dent->name))
				continue;
			found |= BIT(i);
			if (i == ARRAY_SIZE(files) - 1)
				len = dent->size;
		}
		if (found == BIT(ARRAY_SIZE(files)) - 1)
			break;
	}
	fat_closedir(dir);
	if (cmu150_read_failed) {
		cmu150_console_on();
		puts("CMU150: directory I/O failed\n");
		return -EIO;
	}
	for (i = 0; i < ARRAY_SIZE(files); i++) {
		if (!(found & BIT(i))) {
			cmu150_console_on();
			printf("CMU150: missing/empty/unreadable /CMU150/%s\n", files[i]);
			return -EINVAL;
		}
	}
	if (len > FIT_MAX) {
		cmu150_console_on();
		puts("CMU150: FIT too large\n");
		return -EFBIG;
	}
	ret = file_fat_read("/CMU150/boot.itb", FIT_ADDR, len);
	if (ret != len || cmu150_read_failed) {
		cmu150_console_on();
		printf("CMU150: FIT read returned %d\n", ret);
		return -EIO;
	}
	return ret;
}

static void try_usb(void)
{
	int ret, attempt;

	/* Cache even 64 KiB FAT clusters across the label, directory and FIT
	 * lookups. Never reuse cached LBAs after device re-enumeration. */
	blkcache_configure(128, 12);
	/*
	 * nitrogen6x.h defaults usb_pgood_delay to 2000 ms. Board init already
	 * powered VBUS and waited 10 ms, so ask usb_hub_power_on() for only its
	 * 100 ms minimum; the 1000 ms connect/debounce timeout is still active.
	 */
	if (env_set("usb_pgood_delay", "100")) {
		cmu150_console_on();
		puts("CMU150: usb_pgood_delay env failed\n");
		return;
	}
	for (attempt = 0; attempt < 2; attempt++) {
		blkcache_free();
		cmu150_read_failed = false;
		ret = scan_volume();
		if (!ret)
			ret = load_fit();
		if (ret > 0)
			break;
		if (attempt || (ret != -EIO && ret != -ENOENT))
			return;
		cmu150_console_on();
		puts("CMU150: retry USB once\n");
		ret = usb_stop();
		if (ret) {
			printf("CMU150: usb_stop failed %d\n", ret);
			return;
		}
		mdelay(350);
	}
	if (!valid_fit(FIT_ADDR, ret)) {
		cmu150_console_on();
		puts("CMU150: invalid FIT layout or hash\n");
		return;
	}
	if (env_set("verify", "no") || env_set("initrd_high", "ffffffff") ||
	    env_set("fdt_high", "16000000") ||
	    env_set("bootargs", "console=ttymxc1,115200 cma=0 quiet loglevel=3 "
		    "cmu150.volume=LABEL=CMU150OS usb-storage.delay_use=0")) {
		cmu150_console_on();
		puts("CMU150: boot environment failed\n");
		return;
	}
	/* The zImage runs in place in the validated FIT buffer; only the small
	 * ramdisk and FDT are copied to their traditional load addresses. */
	memcpy((void *)RAMDISK_LOAD,
	       (void *)(unsigned long)fit_info.part[1].addr,
	       fit_info.part[1].size);
	memcpy((void *)FDT_LOAD,
	       (void *)(unsigned long)fit_info.part[2].addr,
	       fit_info.part[2].size);
	serial_printf("CMU150: USB %d:%d boot.itb %llu B\n",
		      boot_devnum, boot_part,
		      (unsigned long long)fit_info.file_size);
	serial_printf("CMU150: FIT CRC32 OK\n");
	{
		char cmd[96];

		snprintf(cmd, sizeof(cmd), "bootz %x %x:%x %x",
			 fit_info.part[0].addr, RAMDISK_LOAD,
			 (unsigned)fit_info.part[1].size, FDT_LOAD);
		ret = run_command(cmd, 0);
	}
	cmu150_console_on();
	printf("CMU150: bootz returned %d\n", ret);
}

void main_loop(void)
{
	serial_printf("U-Boot %s CMU150 i.MX6Q\n", PLAIN_VERSION);
	disable_ctrlc(1);
	cli_init();
	try_usb();
	cmu150_console_on();
	puts("CMU150: factory fallback\n");
	memcpy((void *)0x23000000, (void *)0x2024b600, 0x1818f4);
	if (!env_set("bootargs", "console=ttymxc1,115200 lpj=8495104 ldb=sin0 "
		     "loglevel=3 usbcore.authorized_default=0 panic=23 "
		     "mxc_vpu_mempool.max_instances=3"))
		run_command("bootz 20000200 23000000:1818f4", 0);
	hang();
}
