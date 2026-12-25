// SPDX-License-Identifier: GPL-2.0-only
/* Freestanding ARM helper to stage zImage+DTB and trigger the RAM handoff. */
typedef unsigned int u32;
typedef int s32;

#define DTB_OFF 0x00A00000L
#define CMU_IOC_GO 0x4301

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

static void xexit(int code)
{
	sys1(1, code);
	for (;;) sys0(29);
}

struct cmu_go_args {
	u32 zimage_len;
	u32 dtb_len;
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

long cmain(long argc, char **argv)
{
	long devfd, zlen, dlen;
	struct cmu_go_args args;

	if (argc != 3) {
		wr("usage: cmu_stage <zImage> <dtb>\n");
		return 2;
	}
	devfd = sys3(5, (long)"/dev/cmu_handoff", 2, 0); /* O_RDWR */
	if (devfd < 0) {
		wr("open /dev/cmu_handoff failed\n");
		return 3;
	}
	zlen = copy_to_dev(devfd, argv[1], 0, DTB_OFF - 0x1000);
	if (zlen < 0) {
		wr("stage zImage failed\n");
		return 4;
	}
	dlen = copy_to_dev(devfd, argv[2], DTB_OFF, 0x00100000);
	if (dlen < 0) {
		wr("stage DTB failed\n");
		return 5;
	}
	wr("staged; triggering handoff\n");
	args.zimage_len = (u32)zlen;
	args.dtb_len = (u32)dlen;
	if (sys3(54, devfd, CMU_IOC_GO, (long)&args) < 0) {
		wr("ioctl GO failed\n");
		return 6;
	}
	wr("ioctl GO returned unexpectedly\n");
	return 7;
}

void __attribute__((naked, noreturn)) _start(void)
{
	__asm__ volatile(
		"ldr r0, [sp]\n"
		"add r1, sp, #4\n"
		"bl cmain\n"
		"mov r7, #1\n"
		"svc #0\n");
}
