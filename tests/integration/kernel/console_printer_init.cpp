// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * A freestanding arm64 Linux /init (C++20, no library) for
 * run_guest_console_printer.py. It logs "cprobe: ready" to the kernel log,
 * then a flood of numbered lines larger than the host's console pipe holds
 * while the host does not read it, timing each write to /dev/kmsg, logs what
 * the writes took, and panics the kernel through /proc/sysrq-trigger.
 */
typedef unsigned long u64;
typedef long s64;

#define AT_FDCWD (-100)
#define O_WRONLY 1
#define CLOCK_MONOTONIC 1
// Each line is about 90 bytes, so the flood is about 80 KiB of text: more
// than a macOS pipe holds (64 KiB), less than the kernel's log buffer.
#define FLOOD_LINES 900

static long sys6(long n, long a, long b, long c, long d, long e, long f)
{
	register long x8 __asm__("x8") = n;
	register long x0 __asm__("x0") = a;
	register long x1 __asm__("x1") = b;
	register long x2 __asm__("x2") = c;
	register long x3 __asm__("x3") = d;
	register long x4 __asm__("x4") = e;
	register long x5 __asm__("x5") = f;
	__asm__ volatile("svc #0" : "+r"(x0) : "r"(x8), "r"(x1), "r"(x2), "r"(x3),
			 "r"(x4), "r"(x5) : "memory");
	return x0;
}
#define S1(n, a) sys6(n, (long)(a), 0, 0, 0, 0, 0)
#define S2(n, a, b) sys6(n, (long)(a), (long)(b), 0, 0, 0, 0)
#define S3(n, a, b, c) sys6(n, (long)(a), (long)(b), (long)(c), 0, 0, 0)
#define S4(n, a, b, c, d) sys6(n, (long)(a), (long)(b), (long)(c), (long)(d), 0, 0)
#define S5(n, a, b, c, d, e) sys6(n, (long)(a), (long)(b), (long)(c), (long)(d), (long)(e), 0)

#define openat_(p, f, m) S4(56, AT_FDCWD, p, f, m)
#define close_(fd) S1(57, fd)
#define write_(fd, b, n) S3(64, fd, b, n)
#define mount_(s, t, f, fl, d) S5(40, s, t, f, fl, d)
#define clock_gettime_(c, t) S2(113, c, t)
#define nanosleep_(t) S2(101, t, 0)

struct timespec_ {
	s64 sec, nsec;
};

static s64 now_us()
{
	timespec_ t{};
	clock_gettime_(CLOCK_MONOTONIC, &t);
	return t.sec * 1000000 + t.nsec / 1000;
}

static char *append(char *at, const char *text)
{
	while (*text)
		*at++ = *text++;
	return at;
}

static char *append_number(char *at, s64 value, int width = 0)
{
	char digits[24];
	int count = 0;

	if (value < 0) {
		*at++ = '-';
		value = -value;
	}
	do {
		digits[count++] = static_cast<char>('0' + value % 10);
		value /= 10;
	} while (value != 0);
	while (count < width)
		digits[count++] = '0';
	while (count)
		*at++ = digits[--count];
	return at;
}

static int kmsg = -1;

// One record at KERN_CRIT, which every console log level prints. Returns how
// long the write took, in microseconds.
static s64 put(const char *line)
{
	char record[256];
	char *at = append(record, "<2>cprobe: ");
	s64 start;

	at = append(at, line);
	start = now_us();
	write_(kmsg, record, at - record);
	return now_us() - start;
}

static void run()
{
	char line[160];
	char *at;
	s64 slowest = 0, total;
	int fd;

	mount_("devtmpfs", "/dev", "devtmpfs", 0, 0);
	mount_("proc", "/proc", "proc", 0, 0);
	kmsg = static_cast<int>(openat_("/dev/kmsg", O_WRONLY, 0));
	if (kmsg < 0)
		return;
	put("ready");
	total = now_us();
	for (int index = 0; index < FLOOD_LINES; index++) {
		s64 took;

		at = append(line, "line ");
		at = append_number(at, index, 4);
		at = append(at, " the printer thread writes this while the host does not read");
		*at = 0;
		took = put(line);
		if (took > slowest)
			slowest = took;
	}
	total = now_us() - total;
	at = append(line, "flood lines=");
	at = append_number(at, FLOOD_LINES);
	at = append(at, " slowest_write_us=");
	at = append_number(at, slowest);
	at = append(at, " total_us=");
	at = append_number(at, total);
	*at = 0;
	put(line);
	fd = static_cast<int>(openat_("/proc/sysrq-trigger", O_WRONLY, 0));
	if (fd < 0) {
		put("no sysrq-trigger");
		return;
	}
	write_(fd, "c", 1);
	close_(fd);
	put("still running after the crash trigger");
}

extern "C" [[noreturn]] void _start()
{
	timespec_ second{1, 0};

	run();
	for (;;)
		nanosleep_(&second);
}
