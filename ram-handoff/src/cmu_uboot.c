// SPDX-License-Identifier: GPL-2.0-only
/* Freestanding ARM helper to stage a raw U-Boot payload and trigger handoff. */
typedef unsigned int u32;
typedef int s32;

#define CMU_IOC_GO_UBOOT 0x4302
#define UBOOT_MAX 0x9FF000L

static inline long sys0(long n)
{
	register long r7 __asm__("r7") = n;
	register long r0 __asm__("r0") = 0;
	__asm__ volatile("svc 0" : "+r"(r0) : "r"(r7) : "memory");
	return r0;
}

static inline long sys1(long n, long a)
{
	register long r7 __asm__("r7") = n;
	register long r0 __asm__("r0") = a;
	__asm__ volatile("svc 0" : "+r"(r0) : "r"(r7) : "memory");
	return r0;
}

static inline long sys3(long n, long a, long b, long c)
{
	register long r7 __asm__("r7") = n;
	register long r0 __asm__("r0") = a;
	register long r1 __asm__("r1") = b;
	register long r2 __asm__("r2") = c;
	__asm__ volatile("svc 0" : "+r"(r0) : "r"(r1), "r"(r2), "r"(r7) : "memory");
	return r0;
}

static void wr(const char *s)
{
	long n = 0;
	while (s[n]) n++;
	sys3(4, 2, (long)s, n);
}

static void wrhex(unsigned long v)
{
	char buf[11];
	int i = 10;

	buf[10] = 0;
	buf[0] = '0';
	buf[1] = 'x';
	while (i > 2) {
		int d = v & 0xf;
		buf[--i] = d < 10 ? '0' + d : 'a' + d - 10;
		v >>= 4;
	}
	while (i > 2 && buf[i] == '0' && buf[i + 1])
		i++;
	wr(&buf[i]);
}

static void xexit(int code)
{
	sys1(1, code);
	for (;;) sys0(29);
}

struct cmu_uboot_args {
	u32 image_len;
	u32 copy_pa;
};

static long copy_to_dev(long devfd, const char *path, long offset, long maxlen)
{
	char buf[8192];
	long ifd, total = 0, n;

	ifd = sys3(5, (long)path, 0, 0); /* open O_RDONLY */
	if (ifd < 0) return -1;
	if (sys3(19, devfd, offset, 0) != offset) { /* lseek SEEK_SET */
		sys1(6, ifd);
		return -2;
	}
	while ((n = sys3(3, ifd, (long)buf, sizeof(buf))) > 0) {
		long off = 0;
		if (total + n > maxlen) {
			sys1(6, ifd);
			return -3;
		}
		while (off < n) {
			long w = sys3(4, devfd, (long)(buf + off), n - off);
			if (w <= 0) {
				sys1(6, ifd);
				return -4;
			}
			off += w;
		}
		total += n;
	}
	sys1(6, ifd);
	if (n < 0) return -5;
	return total;
}

/* Accept decimal or 0x-prefixed hexadecimal. */
static int parse_ulong(const char *s, unsigned long *out)
{
	unsigned long v = 0;
	int base = 10;

	if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) {
		base = 16;
		s += 2;
	}
	if (!*s) return -1;
	while (*s) {
		char c = *s++;
		int d;
		if (c >= '0' && c <= '9') d = c - '0';
		else if (c >= 'a' && c <= 'f') d = c - 'a' + 10;
		else if (c >= 'A' && c <= 'F') d = c - 'A' + 10;
		else return -1;
		if (d >= base) return -1;
		v = v * base + d;
	}
	*out = v;
	return 0;
}

long cmain(long argc, char **argv)
{
	long devfd, len;
	unsigned long copy_pa = 0;
	struct cmu_uboot_args args;

	if (argc != 2 && argc != 3) {
		wr("usage: cmu_uboot <payload> [copy_pa]\n");
		return 2;
	}
	if (argc == 3 && parse_ulong(argv[2], &copy_pa)) {
		wr("invalid copy_pa\n");
		return 2;
	}
	devfd = sys3(5, (long)"/dev/cmu_handoff", 2, 0); /* O_RDWR */
	if (devfd < 0) {
		wr("open /dev/cmu_handoff failed\n");
		return 3;
	}
	len = copy_to_dev(devfd, argv[1], 0, UBOOT_MAX);
	if (len < 0) {
		wr("stage payload failed\n");
		return 4;
	}
	wr("staged");
	if (copy_pa) {
		wr("; triggering U-Boot copy to ");
		wrhex(copy_pa);
		wr("\n");
	} else {
		wr("; triggering U-Boot RAM entry\n");
	}
	args.image_len = (u32)len;
	args.copy_pa = (u32)copy_pa;
	if (sys3(54, devfd, CMU_IOC_GO_UBOOT, (long)&args) < 0) {
		wr("ioctl GO_UBOOT failed\n");
		return 6;
	}
	wr("ioctl GO_UBOOT returned unexpectedly\n");
	return 7;
}

void __attribute__((naked, noreturn)) _start(void)
{
	__asm__ volatile(
		"ldr r0, [sp]\n"
		"add r1, sp, #4\n"
		"bl cmain\n"
		"mov r7, #1\n"
		"svc #0");
}
