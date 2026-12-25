// SPDX-License-Identifier: GPL-2.0-only
/*
 * cmu_kernel: RAM handoff staging device for the CMU150.
 *
 * Allocates a 16 MiB contiguous staging block in DRAM. Direct entry requires
 * high RAM. /dev/cmu_handoff layout:
 *   offset 0x000000 : target zImage or U-Boot payload
 *   offset 0x0a00000: target DTB
 * and on ioctl CMU_IOC_GO copies the embedded trampoline, flushes inner and
 * outer caches, masks IRQ/FIQ, stops CPU1, sets up reboot identity mappings,
 * and invokes the trampoline to enter the target zImage with the DTB.
 * CMU_IOC_GO_UBOOT copies or enters a raw U-Boot payload.
 *
 * No storage is accessed or written.
 */
#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/mm.h>
#include <linux/fs.h>
#include <linux/miscdevice.h>
#include <linux/uaccess.h>
#include <linux/preempt.h>
#include <linux/delay.h>
#include <asm/io.h>
#include <asm/outercache.h>
#include <asm/memory.h>

#include "trampoline_blob.h"
#include "uboot_trampoline_blob.h"

#define STAGE_ORDER 12
#define STAGE_ATTEMPTS 8
#define STAGE_SIZE (PAGE_SIZE << STAGE_ORDER)
#define ZIMAGE_OFF 0UL
#define DTB_OFF 0x00A00000UL
#define TRAMP_OFF 0x00B00000UL
#define UBOOT_TRAMP_OFF 0x00B01000UL
#define STACK_TOP_OFF 0x00FFF000UL
#define ZIMAGE_MAX (DTB_OFF - 0x1000UL)
#define DTB_MAX 0x00100000UL
#define CMU_IOC_GO 0x4301
#define CMU_IOC_GO_UBOOT 0x4302

struct cmu_go_args {
	uint32_t zimage_len;
	uint32_t dtb_len;
};

struct cmu_uboot_args {
	uint32_t image_len;
	uint32_t copy_pa;
};

static unsigned long kallsyms_addr;
module_param(kallsyms_addr, ulong, 0);

typedef unsigned long (*lookup_fn_t)(const char *name);
typedef void (*setup_mm_fn_t)(char mode);
typedef void (*flush_all_fn_t)(void);
typedef void (*stop_fn_t)(void);
typedef void (*restart_fn_t)(char mode, const char *cmd);
typedef void (*tramp_fn_t)(unsigned long zimage_pa, unsigned long dtb_pa,
			   unsigned long stack_pa);
typedef void (*uboot_tramp_fn_t)(unsigned long src, unsigned long dst,
				 unsigned long len, unsigned long stack);

static struct page *stage_page;
static void *stage_va;
static unsigned long stage_pa;
static unsigned long sym_setup_mm, sym_flush_all, sym_restart, sym_smp_stop;
static int handoff_started;

static inline void cmu_irq_fiq_disable(void)
{
	unsigned long flags;

	__asm__ volatile(
		"mrs %0, cpsr\n"
		"orr %0, %0, #0xc0\n"
		"msr cpsr_c, %0\n"
		: "=&r" (flags) :: "memory");
}

static unsigned long lookup_sym(lookup_fn_t lookup, const char *name)
{
	unsigned long a = lookup(name);
	printk(KERN_INFO "CMU_KERNEL sym %s=0x%08lx\n", name, a);
	return a;
}

/*
 * Quiesce the one factory timer/UART interrupt pair inherited by the
 * target kernel and clear any GIC pending/active bits. UART2 stays enabled
 * in PIO mode so the target earlycon can use it until the new UART driver
 * takes over.
 */
static void cmu_quiesce_inherited_irqs(void)
{
	void __iomem *uart = ioremap(0x021e8000, 0x1000);
	void __iomem *gpt = ioremap(0x02098000, 0x1000);
	void __iomem *gicd = ioremap(0x00a01000, 0x1000);
	u32 v;

	if (uart) {
		v = __raw_readl(uart + 0x80);
		v &= ~((1u << 15) | (1u << 13) | (1u << 12) | (1u << 9) |
		       (1u << 8) | (1u << 7) | (1u << 6) | (1u << 5) |
		       (1u << 3) | (1u << 2) | (1u << 1));
		__raw_writel(v, uart + 0x80);
		v = __raw_readl(uart + 0x84);
		v &= ~((1u << 15) | (1u << 4) | (1u << 3));
		__raw_writel(v, uart + 0x84);
	}
	if (gpt) {
		__raw_writel(0, gpt + 0x0c); /* V2_IR: disable GPT interrupt */
		__raw_writel(0, gpt + 0x00); /* MXC_TCTL: stop GPT */
		__raw_writel(1, gpt + 0x08); /* V2_TSTAT: clear OF1 */
	}
	if (gicd) {
		__raw_writel(1u << 27, gicd + 0x280); /* ICPENDR0: UART2 SPI 27 */
		__raw_writel(1u << 27, gicd + 0x380); /* ICACTIVER0 */
		__raw_writel(1u << 23, gicd + 0x284); /* ICPENDR1: GPT SPI 55 */
		__raw_writel(1u << 23, gicd + 0x384); /* ICACTIVER1 */
	}
	if (uart)
		iounmap(uart);
	if (gpt)
		iounmap(gpt);
	if (gicd)
		iounmap(gicd);
}

static int cmu_kernel_open(struct inode *inode, struct file *file)
{
	return 0;
}

static int cmu_kernel_release(struct inode *inode, struct file *file)
{
	return 0;
}

static loff_t cmu_kernel_llseek(struct file *file, loff_t offset, int whence)
{
	loff_t base;

	switch (whence) {
	case SEEK_SET:
		base = 0;
		break;
	case SEEK_CUR:
		base = file->f_pos;
		break;
	case SEEK_END:
		base = STAGE_SIZE;
		break;
	default:
		return -EINVAL;
	}
	if (offset < 0 || base + offset < 0 ||
	    base + offset > (loff_t)STAGE_SIZE)
		return -EINVAL;
	file->f_pos = base + offset;
	return file->f_pos;
}

static ssize_t cmu_kernel_write(struct file *file, const char __user *buf,
				size_t count, loff_t *ppos)
{
	unsigned long pos = (unsigned long)*ppos;
	size_t n;

	if (pos >= STAGE_SIZE || count == 0)
		return 0;
	if (count > STAGE_SIZE - pos)
		count = STAGE_SIZE - pos;
	if (handoff_started)
		return -EBUSY;
	n = copy_from_user((char *)stage_va + pos, buf, count);
	if (n)
		return -EFAULT;
	*ppos += count;
	return count;
}

static int cmu_resolve_symbols(lookup_fn_t lookup, int need_smp)
{
	sym_setup_mm = lookup_sym(lookup, "setup_mm_for_reboot");
	sym_flush_all = lookup_sym(lookup, "v7_flush_kern_cache_all");
	sym_restart = lookup_sym(lookup, "arm_machine_restart");
	sym_smp_stop = lookup_sym(lookup, "smp_send_stop");
	if (!sym_setup_mm || !sym_flush_all || !sym_restart ||
	    (need_smp && !sym_smp_stop)) {
		printk(KERN_ERR "CMU_KERNEL required symbol missing\n");
		return -ENOENT;
	}
	return 0;
}

static void cmu_flush_inner_outer(void)
{
	((flush_all_fn_t)sym_flush_all)();
	outer_flush_all();
}

/*
 * Common non-returning tail: flush, quiesce inherited sources, stop CPU1,
 * mask interrupts, switch to reboot identity mappings, drop outer cache,
 * then verify the trampoline is visible at its physical address.
 */
static void cmu_identity_enter(unsigned long tramp_pa,
			       const unsigned char *blob)
{
	unsigned int expect0, got0;

	cmu_flush_inner_outer();
	cmu_quiesce_inherited_irqs();
	if (sym_smp_stop)
		((stop_fn_t)sym_smp_stop)();
	preempt_disable();
	cmu_irq_fiq_disable();
	((setup_mm_fn_t)sym_setup_mm)(0);
	cmu_flush_inner_outer();
	outer_disable();
	outer_inv_all();

	/* Identity-visible sanity check: trampoline first word. */
	expect0 = (unsigned int)blob[0] |
		  ((unsigned int)blob[1] << 8) |
		  ((unsigned int)blob[2] << 16) |
		  ((unsigned int)blob[3] << 24);
	got0 = *(volatile unsigned int *)tramp_pa;
	if (got0 != expect0) {
		printk(KERN_ERR "CMU_KERNEL identity trampoline mismatch\n");
		((restart_fn_t)sym_restart)('0', "");
		for (;;)
			cpu_relax();
	}
}

static void cmu_force_restart(void)
{
	((restart_fn_t)sym_restart)('0', "");
	for (;;)
		cpu_relax();
}

static bool cmu_stage_is_high(void)
{
	return stage_pa >= 0x42000000UL && stage_pa < 0x4f000000UL;
}

static long cmu_go_zimage(unsigned long arg)
{
	struct cmu_go_args args;
	lookup_fn_t lookup;
	unsigned long tramp_pa = stage_pa + TRAMP_OFF;
	unsigned long dtb_pa = stage_pa + DTB_OFF;
	unsigned long stack_pa = stage_pa + STACK_TOP_OFF;

	if (handoff_started)
		return -EBUSY;
	if (!cmu_stage_is_high())
		return -ERANGE;
	if (copy_from_user(&args, (void __user *)arg, sizeof(args)))
		return -EFAULT;
	if (args.zimage_len == 0 || args.zimage_len > ZIMAGE_MAX ||
	    args.dtb_len == 0 || args.dtb_len > DTB_MAX)
		return -EINVAL;

	/* Basic sanity of staged content before leaving Linux. */
	if (((unsigned char *)stage_va)[DTB_OFF] != 0xd0 ||
	    ((unsigned char *)stage_va)[DTB_OFF + 1] != 0x0d ||
	    ((unsigned char *)stage_va)[DTB_OFF + 2] != 0xfe ||
	    ((unsigned char *)stage_va)[DTB_OFF + 3] != 0xed) {
		printk(KERN_ERR "CMU_KERNEL invalid DTB magic\n");
		return -EINVAL;
	}
	if (trampoline_blob_len == 0 || trampoline_blob_len > PAGE_SIZE) {
		printk(KERN_ERR "CMU_KERNEL trampoline too large\n");
		return -EINVAL;
	}

	if (!kallsyms_addr) {
		printk(KERN_ERR "CMU_KERNEL missing kallsyms_addr\n");
		return -EINVAL;
	}
	lookup = (lookup_fn_t)kallsyms_addr;
	if (cmu_resolve_symbols(lookup, 0))
		return -ENOENT;

	handoff_started = 1;
	printk(KERN_INFO "CMU_KERNEL GO stage_pa=0x%08lx zimage_len=%u "
	       "dtb_len=%u tramp_pa=0x%08lx\n",
	       stage_pa, args.zimage_len, args.dtb_len, tramp_pa);

	/* Copy the trampoline into the same validated staging block. */
	memcpy((char *)stage_va + TRAMP_OFF, trampoline_blob,
	       trampoline_blob_len);

	cmu_identity_enter(tramp_pa, trampoline_blob);
	((tramp_fn_t)tramp_pa)(stage_pa + ZIMAGE_OFF, dtb_pa, stack_pa);
	/* Must not return. */
	cmu_force_restart();
	return 0;
}

static int cmu_uboot_validate(const struct cmu_uboot_args *args,
			      unsigned long *dst, unsigned long *copy_len)
{
	unsigned long pa = args->copy_pa;
	unsigned long end;
	unsigned long stage_end = stage_pa + STAGE_SIZE;

	if (args->image_len == 0 || args->image_len > ZIMAGE_MAX)
		return -EINVAL;

	/* copy_pa 0 (or the staging base itself) means direct RAM entry. */
	if (pa == 0 || pa == stage_pa) {
		if (!cmu_stage_is_high())
			return -ERANGE;
		*dst = stage_pa;
		*copy_len = 0;
		return 0;
	}

	if (pa & 3UL)
		return -EINVAL;
	if (pa < 0x10000000UL || pa >= 0x50000000UL)
		return -EINVAL;
	if (args->image_len > 0x50000000UL - pa)
		return -EINVAL;

	end = pa + args->image_len;
	if (pa < stage_end && end > stage_pa)
		return -EINVAL;

	*dst = pa;
	*copy_len = args->image_len;
	return 0;
}

static long cmu_go_uboot(unsigned long arg)
{
	struct cmu_uboot_args args;
	lookup_fn_t lookup;
	unsigned long tramp_pa = stage_pa + UBOOT_TRAMP_OFF;
	unsigned long stack_pa = stage_pa + STACK_TOP_OFF;
	unsigned long dst, copy_len;
	int ret;

	if (handoff_started)
		return -EBUSY;
	if (copy_from_user(&args, (void __user *)arg, sizeof(args)))
		return -EFAULT;

	ret = cmu_uboot_validate(&args, &dst, &copy_len);
	if (ret)
		return ret;
	if (uboot_trampoline_blob_len == 0 ||
	    uboot_trampoline_blob_len > PAGE_SIZE) {
		printk(KERN_ERR "CMU_KERNEL U-Boot trampoline too large\n");
		return -EINVAL;
	}
	if (!kallsyms_addr) {
		printk(KERN_ERR "CMU_KERNEL missing kallsyms_addr\n");
		return -EINVAL;
	}
	lookup = (lookup_fn_t)kallsyms_addr;
	if (cmu_resolve_symbols(lookup, 1))
		return -ENOENT;

	handoff_started = 1;
	printk(KERN_INFO "CMU_KERNEL UBOOT stage_pa=0x%08lx image_len=%u "
	       "copy_pa=0x%08lx dst=0x%08lx copy_len=0x%08lx "
	       "tramp_pa=0x%08lx\n",
	       stage_pa, args.image_len, (unsigned long)args.copy_pa,
	       dst, copy_len, tramp_pa);

	/* Copy the copy/enter trampoline into the validated staging block. */
	memcpy((char *)stage_va + UBOOT_TRAMP_OFF, uboot_trampoline_blob,
	       uboot_trampoline_blob_len);

	cmu_identity_enter(tramp_pa, uboot_trampoline_blob);
	((uboot_tramp_fn_t)tramp_pa)(stage_pa, dst, copy_len, stack_pa);
	/* Must not return. */
	cmu_force_restart();
	return 0;
}

static long cmu_kernel_ioctl(struct file *file, unsigned int cmd,
			     unsigned long arg)
{
	switch (cmd) {
	case CMU_IOC_GO:
		return cmu_go_zimage(arg);
	case CMU_IOC_GO_UBOOT:
		return cmu_go_uboot(arg);
	default:
		return -EINVAL;
	}
}

static const struct file_operations cmu_kernel_fops = {
	.owner = THIS_MODULE,
	.open = cmu_kernel_open,
	.release = cmu_kernel_release,
	.llseek = cmu_kernel_llseek,
	.write = cmu_kernel_write,
	.unlocked_ioctl = cmu_kernel_ioctl,
};

static struct miscdevice cmu_kernel_misc = {
	.minor = MISC_DYNAMIC_MINOR,
	.name = "cmu_handoff",
	.fops = &cmu_kernel_fops,
};

static int __init cmu_kernel_init(void)
{
	struct page *rejected[STAGE_ATTEMPTS];
	struct page *page;
	unsigned long pa;
	int held = 0;
	int err = -ERANGE;

	/* Hold rejects so the buddy allocator cannot return them again. */
	while (held < STAGE_ATTEMPTS) {
		page = alloc_pages(GFP_KERNEL | __GFP_ZERO, STAGE_ORDER);
		if (!page) {
			printk(KERN_ERR "CMU_KERNEL order-%d allocation failed "
			       "on attempt %d\n", STAGE_ORDER, held + 1);
			err = -ENOMEM;
			break;
		}
		pa = (unsigned long)page_to_phys(page);
		if (pa >= 0x10000000UL && pa <= 0x50000000UL - STAGE_SIZE) {
			stage_page = page;
			stage_pa = pa;
			break;
		}
		printk(KERN_INFO "CMU_KERNEL attempt %d rejected pa=0x%08lx\n",
		       held + 1, pa);
		rejected[held++] = page;
	}
	while (held)
		__free_pages(rejected[--held], STAGE_ORDER);

	if (!stage_page) {
		if (err == -ERANGE)
			printk(KERN_ERR "CMU_KERNEL no usable stage in %d attempts\n",
			       STAGE_ATTEMPTS);
		return err;
	}
	stage_va = page_address(stage_page);
	printk(KERN_INFO "CMU_KERNEL stage pa=0x%08lx size=0x%lx\n",
	       stage_pa, (unsigned long)STAGE_SIZE);

	if (misc_register(&cmu_kernel_misc)) {
		printk(KERN_ERR "CMU_KERNEL misc_register failed\n");
		__free_pages(stage_page, STAGE_ORDER);
		stage_page = NULL;
		return -ENODEV;
	}
	printk(KERN_INFO "CMU_KERNEL ready /dev/cmu_handoff\n");
	return 0;
}

static void __exit cmu_kernel_exit(void)
{
	misc_deregister(&cmu_kernel_misc);
	if (stage_page) {
		__free_pages(stage_page, STAGE_ORDER);
		stage_page = NULL;
	}
	printk(KERN_INFO "CMU_KERNEL unloaded\n");
}

module_init(cmu_kernel_init);
module_exit(cmu_kernel_exit);

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("CMU150 RAM handoff loader");
MODULE_AUTHOR("cmu150");
