// SPDX-License-Identifier: GPL-2.0-or-later
//
// Guest probe: the system calls the host answers at the SVC (bridge ABI 31,
// the kernel's arch/arm64/um/quick_syscall.c) answer as the ordinary calls
// do, and the host answers them.
//
// The kernel answers clock_gettime, clock_getres and gettimeofday for the
// clocks that only read the timekeeper, getcpu, and getpid, getppid, gettid
// and get[e]uid/get[e]gid without leaving the engine's run, unless the
// ordinary path would do something observable around the call. The probe
// switches the answers with abi.quick_syscalls and checks:
//
// - each clock's time read with the answers on lies between two reads with
//   them off, its resolution is the ordinary call's, and gettimeofday's time
//   and time zone are the ordinary call's;
// - a task whose real and effective IDs all differ reads each of them, and
//   its own, its thread's and its parent's process ID;
// - a call whose store would fault fails as the ordinary call fails: no
//   address, a read-only page, a page past the end of a mapping, a time zone
//   that faults after the time was stored, and a tagged address while the
//   task has not enabled the tagged-address ABI; a page never touched, a
//   timespec across two pages and (with the ABI enabled) a tagged address
//   succeed;
// - seccomp still decides: a filter that refuses getppid refuses it, a
//   filter that looks at clock_gettime's clock refuses the clock it names and
//   no other, and strict mode kills a task at getpid;
// - a tracer that follows a task's system calls sees getppid's entry and
//   exit;
// - with the answers on, getppid and clock_gettime take at most two thirds of
//   their time with them off, the best of several rounds each, so that a
//   kernel that never answers fails.
//
// It must run as root. It prints one line per case and exits with the number
// of failures. It needs no libc: build it in a guest with
//   c++ -std=c++20 -O2 -ffreestanding -nostdlib -static -no-pie
//       -fno-stack-protector -fno-exceptions -fno-rtti quick_syscalls_probe.cpp
// or with the host's clang and ld.lld for aarch64-linux-gnu.

#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>

extern "C" {

void *memcpy(void *destination, const void *source, size_t size);
void *memset(void *destination, int byte, size_t size);
int memcmp(const void *left, const void *right, size_t size);

// The compiler may emit these calls whatever the flags; the empty asm keeps
// it from turning the loops into calls to themselves.
void *memcpy(void *destination, const void *source, size_t size)
{
	auto *to = static_cast<unsigned char *>(destination);
	auto *from = static_cast<const unsigned char *>(source);
	while (size--) {
		*to++ = *from++;
		asm volatile("" ::: "memory");
	}
	return destination;
}

void *memset(void *destination, int byte, size_t size)
{
	auto *to = static_cast<unsigned char *>(destination);
	while (size--) {
		*to++ = static_cast<unsigned char>(byte);
		asm volatile("" ::: "memory");
	}
	return destination;
}

int memcmp(const void *left, const void *right, size_t size)
{
	auto *a = static_cast<const unsigned char *>(left);
	auto *b = static_cast<const unsigned char *>(right);
	for (; size; size--, a++, b++)
		if (*a != *b)
			return *a < *b ? -1 : 1;
	return 0;
}

}

namespace {

// ---- System calls (the arm64 numbers) -------------------------------------

constexpr long nr_openat = 56;
constexpr long nr_close = 57;
constexpr long nr_write = 64;
constexpr long nr_pwrite64 = 68;
constexpr long nr_exit = 93;
constexpr long nr_exit_group = 94;
constexpr long nr_clock_gettime = 113;
constexpr long nr_clock_getres = 114;
constexpr long nr_ptrace = 117;
constexpr long nr_kill = 129;
constexpr long nr_setresuid = 147;
constexpr long nr_setresgid = 149;
constexpr long nr_prctl = 167;
constexpr long nr_getcpu = 168;
constexpr long nr_gettimeofday = 169;
constexpr long nr_getpid = 172;
constexpr long nr_getppid = 173;
constexpr long nr_getuid = 174;
constexpr long nr_geteuid = 175;
constexpr long nr_getgid = 176;
constexpr long nr_getegid = 177;
constexpr long nr_gettid = 178;
constexpr long nr_munmap = 215;
constexpr long nr_clone = 220;
constexpr long nr_mmap = 222;
constexpr long nr_mprotect = 226;
constexpr long nr_wait4 = 260;
constexpr long nr_seccomp = 277;

constexpr long error_perm = 1;
constexpr long error_access = 13;
constexpr long error_fault = 14;
constexpr long error_inval = 22;

constexpr long page = 4096;

[[gnu::noinline]] long syscall6(long number, long a0 = 0, long a1 = 0,
				long a2 = 0, long a3 = 0, long a4 = 0,
				long a5 = 0)
{
	register long x8 asm("x8") = number;
	register long x0 asm("x0") = a0;
	register long x1 asm("x1") = a1;
	register long x2 asm("x2") = a2;
	register long x3 asm("x3") = a3;
	register long x4 asm("x4") = a4;
	register long x5 asm("x5") = a5;

	asm volatile("svc #0"
		     : "+r"(x0)
		     : "r"(x1), "r"(x2), "r"(x3), "r"(x4), "r"(x5), "r"(x8)
		     : "memory", "cc");
	return x0;
}

template<typename T>
long address(T *pointer)
{
	return reinterpret_cast<long>(pointer);
}

// ---- Output ---------------------------------------------------------------

void put(const char *text, size_t size)
{
	while (size) {
		long written = syscall6(nr_write, 1, address(text),
					static_cast<long>(size));
		if (written <= 0)
			return;
		text += written;
		size -= static_cast<size_t>(written);
	}
}

// A small printf: %s %d %ld %lu %lx.
void say(const char *format, ...)
{
	char line[256];
	size_t at = 0;
	va_list arguments;

	va_start(arguments, format);
	auto emit = [&](char c) {
		if (at < sizeof(line) - 1)
			line[at++] = c;
	};
	auto digits = [&](unsigned long value, unsigned base) {
		char reversed[24];
		int count = 0;
		do {
			unsigned digit = static_cast<unsigned>(value % base);
			reversed[count++] = static_cast<char>(
				digit < 10 ? '0' + digit : 'a' + digit - 10);
			value /= base;
		} while (value);
		while (count)
			emit(reversed[--count]);
	};
	for (const char *p = format; *p; p++) {
		if (*p != '%') {
			emit(*p);
			continue;
		}
		p++;
		bool is_long = false;
		if (*p == 'l') {
			is_long = true;
			p++;
		}
		switch (*p) {
		case 's':
			for (const char *text = va_arg(arguments, const char *);
			     *text; text++)
				emit(*text);
			break;
		case 'd': {
			long value = is_long ? va_arg(arguments, long) :
					       va_arg(arguments, int);
			if (value < 0) {
				emit('-');
				digits(0UL - static_cast<unsigned long>(value), 10);
			} else {
				digits(static_cast<unsigned long>(value), 10);
			}
			break;
		}
		case 'u':
			digits(is_long ? va_arg(arguments, unsigned long) :
					 va_arg(arguments, unsigned), 10);
			break;
		case 'x':
			digits(is_long ? va_arg(arguments, unsigned long) :
					 va_arg(arguments, unsigned), 16);
			break;
		default:
			emit('?');
			break;
		}
	}
	va_end(arguments);
	put(line, at);
}

int failures;

#define CHECK(condition, ...)              \
	do {                               \
		if (condition) {           \
			say("ok   ");      \
		} else {                   \
			failures++;        \
			say("FAIL ");      \
		}                          \
		say(__VA_ARGS__);          \
		say("\n");                 \
	} while (0)

// ---- The switch -----------------------------------------------------------

int switch_fd = -1;

void set_quick(bool on)
{
	syscall6(nr_pwrite64, switch_fd, address(on ? "1\n" : "0\n"), 2, 0);
}

// ---- Time -----------------------------------------------------------------

struct Timespec {
	long seconds;
	long nanoseconds;
};

struct Timeval {
	long seconds;
	long microseconds;
};

struct Timezone {
	int minutes_west;
	int dst_time;
};

long nanoseconds(const Timespec &time)
{
	return time.seconds * 1000000000L + time.nanoseconds;
}

bool not_after(const Timespec &earlier, const Timespec &later)
{
	return earlier.seconds < later.seconds ||
	       (earlier.seconds == later.seconds &&
		earlier.nanoseconds <= later.nanoseconds);
}

long monotonic_now()
{
	Timespec now{};
	syscall6(nr_clock_gettime, 1, address(&now));
	return nanoseconds(now);
}

struct Clock {
	int id;
	const char *name;
};

constexpr Clock clocks[] = {
	{0, "CLOCK_REALTIME"},
	{1, "CLOCK_MONOTONIC"},
	{4, "CLOCK_MONOTONIC_RAW"},
	{5, "CLOCK_REALTIME_COARSE"},
	{6, "CLOCK_MONOTONIC_COARSE"},
	{7, "CLOCK_BOOTTIME"},
	{11, "CLOCK_TAI"},
};

void check_clocks()
{
	for (const auto &clock : clocks) {
		Timespec before{}, answered{}, after{};
		set_quick(false);
		long first = syscall6(nr_clock_gettime, clock.id, address(&before));
		set_quick(true);
		long second = syscall6(nr_clock_gettime, clock.id, address(&answered));
		set_quick(false);
		long third = syscall6(nr_clock_gettime, clock.id, address(&after));
		CHECK(first == 0 && second == 0 && third == 0 &&
			      not_after(before, answered) && not_after(answered, after),
		      "%s: the answered time %ld lies between %ld and %ld",
		      clock.name, nanoseconds(answered), nanoseconds(before),
		      nanoseconds(after));

		Timespec ordinary{-1, -1}, quick{-2, -2};
		first = syscall6(nr_clock_getres, clock.id, address(&ordinary));
		set_quick(true);
		second = syscall6(nr_clock_getres, clock.id, address(&quick));
		long none = syscall6(nr_clock_getres, clock.id, 0);
		CHECK(first == 0 && second == 0 && none == 0 &&
			      !memcmp(&ordinary, &quick, sizeof(quick)),
		      "%s: the answered resolution is %ld ns, as the call's",
		      clock.name, nanoseconds(quick));
	}

	set_quick(true);
	Timespec time{};
	CHECK(syscall6(nr_clock_gettime, 99, address(&time)) == -error_inval,
	      "an unknown clock fails with EINVAL");
	Timespec thread{};
	CHECK(syscall6(nr_clock_gettime, 3, address(&thread)) == 0 &&
		      nanoseconds(thread) > 0,
	      "CLOCK_THREAD_CPUTIME_ID still reads the thread's time");

	Timeval before{}, answered{}, after{};
	Timezone ordinary_zone{-1, -1}, quick_zone{-2, -2};
	set_quick(false);
	long first = syscall6(nr_gettimeofday, address(&before),
			      address(&ordinary_zone));
	set_quick(true);
	long second = syscall6(nr_gettimeofday, address(&answered),
			       address(&quick_zone));
	set_quick(false);
	long third = syscall6(nr_gettimeofday, address(&after), 0);
	auto micro = [](const Timeval &value) {
		return value.seconds * 1000000L + value.microseconds;
	};
	CHECK(first == 0 && second == 0 && third == 0 &&
		      micro(before) <= micro(answered) &&
		      micro(answered) <= micro(after) &&
		      answered.microseconds < 1000000,
	      "gettimeofday: the answered time %ld us lies between %ld and %ld",
	      micro(answered), micro(before), micro(after));
	CHECK(!memcmp(&ordinary_zone, &quick_zone, sizeof(quick_zone)),
	      "gettimeofday: the answered time zone is the call's (%d, %d)",
	      quick_zone.minutes_west, quick_zone.dst_time);

	set_quick(true);
	unsigned cpu = ~0U, node = ~0U;
	CHECK(syscall6(nr_getcpu, address(&cpu), address(&node), 0) == 0 &&
		      cpu < 1024 && node == 0,
	      "getcpu answers CPU %u, node %u", cpu, node);
	CHECK(syscall6(nr_getcpu, 0, 0, 0) == 0, "getcpu with no pointers succeeds");
}

// ---- Processes ------------------------------------------------------------

constexpr long signal_child = 17;
constexpr long signal_kill = 9;
constexpr long signal_stop = 19;
constexpr long signal_trap = 5;

long fork_process()
{
	return syscall6(nr_clone, signal_child, 0, 0, 0, 0);
}

[[noreturn]] void exit_now(long status)
{
	syscall6(nr_exit_group, status);
	for (;;)
		;
}

int wait_for(long pid)
{
	int status = 0;
	syscall6(nr_wait4, pid, address(&status), 0, 0);
	return status;
}

bool exited_with(int status, int code)
{
	return (status & 0x7f) == 0 && ((status >> 8) & 0xff) == code;
}

void check_identity()
{
	set_quick(true);
	long parent = syscall6(nr_getpid);
	long child = fork_process();
	if (child == 0) {
		int wrong = 0;
		if (syscall6(nr_setresgid, 3000, 4000, 4000) != 0 ||
		    syscall6(nr_setresuid, 1000, 2000, 2000) != 0)
			exit_now(100);
		wrong |= syscall6(nr_getuid) != 1000;
		wrong |= (syscall6(nr_geteuid) != 2000) << 1;
		wrong |= (syscall6(nr_getgid) != 3000) << 2;
		wrong |= (syscall6(nr_getegid) != 4000) << 3;
		wrong |= (syscall6(nr_getppid) != parent) << 4;
		wrong |= (syscall6(nr_gettid) != syscall6(nr_getpid)) << 5;
		exit_now(wrong);
	}
	int status = wait_for(child);
	CHECK(exited_with(status, 0),
	      "a task reads its distinct IDs and its process IDs (status %x)",
	      status);
	CHECK(syscall6(nr_getpid) == parent && syscall6(nr_gettid) == parent,
	      "the probe's getpid and gettid answer %ld", parent);
}

// ---- Faults ---------------------------------------------------------------

constexpr long protection_read = 1;
constexpr long protection_write = 2;
constexpr long map_private = 2;
constexpr long map_anonymous = 0x20;

char *map_pages(long count)
{
	return reinterpret_cast<char *>(syscall6(nr_mmap, 0, count * page,
		protection_read | protection_write,
		map_private | map_anonymous, -1, 0));
}

void check_faults()
{
	set_quick(true);
	CHECK(syscall6(nr_clock_gettime, 1, 0) == -error_fault,
	      "clock_gettime with no address fails with EFAULT");
	CHECK(syscall6(nr_clock_gettime, 1, 16) == -error_fault,
	      "clock_gettime to an unmapped address fails with EFAULT");

	char *pages = map_pages(3);
	// pages[0]: touched below; pages + page: never touched;
	// pages + 2 * page: unmapped.
	pages[0] = 1;
	CHECK(syscall6(nr_clock_gettime, 1, address(pages + page)) == 0 &&
		      reinterpret_cast<Timespec *>(pages + page)->seconds > 0,
	      "clock_gettime to a page never touched succeeds");
	CHECK(syscall6(nr_clock_gettime, 1, address(pages + page - 8)) == 0,
	      "clock_gettime across two pages succeeds");
	syscall6(nr_munmap, address(pages + 2 * page), page);
	memset(pages + page, 0x5a, page);
	CHECK(syscall6(nr_clock_gettime, 1, address(pages + 2 * page - 8)) ==
			      -error_fault,
	      "clock_gettime across the end of a mapping fails with EFAULT");

	syscall6(nr_mprotect, address(pages), page, protection_read);
	CHECK(syscall6(nr_clock_gettime, 1, address(pages + 64)) == -error_fault &&
		      pages[64] == 0,
	      "clock_gettime to a read-only page fails with EFAULT");
	syscall6(nr_mprotect, address(pages), page,
		 protection_read | protection_write);

	// The time is stored before the time zone faults, as natively.
	auto *time = reinterpret_cast<Timeval *>(pages + 128);
	time->seconds = 0;
	CHECK(syscall6(nr_gettimeofday, address(time), 16) == -error_fault &&
		      time->seconds > 0,
	      "gettimeofday whose time zone faults fails with EFAULT after "
	      "storing the time");

	constexpr unsigned long tag = 0x5aUL << 56;
	auto *target = reinterpret_cast<Timespec *>(pages + 256);
	target->seconds = 0;
	long tagged = static_cast<long>(reinterpret_cast<unsigned long>(target) | tag);
	CHECK(syscall6(nr_clock_gettime, 1, tagged) == -error_fault &&
		      target->seconds == 0,
	      "a tagged address fails with EFAULT without the tagged-address ABI");
	constexpr long set_tagged_addr_ctrl = 55;
	if (syscall6(nr_prctl, set_tagged_addr_ctrl, 1, 0, 0, 0) == 0) {
		CHECK(syscall6(nr_clock_gettime, 1, tagged) == 0 &&
			      target->seconds > 0,
		      "a tagged address stores to its untagged address with the "
		      "tagged-address ABI");
		syscall6(nr_prctl, set_tagged_addr_ctrl, 0, 0, 0, 0);
	} else {
		say("skip the tagged-address ABI is not available\n");
	}
	syscall6(nr_munmap, address(pages), 2 * page);
}

// ---- Seccomp --------------------------------------------------------------

struct Filter {
	uint16_t code;
	uint8_t jump_true;
	uint8_t jump_false;
	uint32_t value;
};

struct Program {
	uint16_t length;
	const Filter *filter;
};

constexpr uint16_t load_word = 0x20;	// BPF_LD | BPF_W | BPF_ABS
constexpr uint16_t jump_equal = 0x15;	// BPF_JMP | BPF_JEQ | BPF_K
constexpr uint16_t return_value = 0x06;	// BPF_RET | BPF_K
constexpr uint32_t allow = 0x7fff0000U;
constexpr uint32_t refuse = 0x00050000U; // SECCOMP_RET_ERRNO

bool install(const Filter *filter, uint16_t length)
{
	constexpr long set_no_new_privs = 38;
	const Program program{length, filter};
	return syscall6(nr_prctl, set_no_new_privs, 1, 0, 0, 0) == 0 &&
	       syscall6(nr_seccomp, 1, 0, address(&program)) == 0;
}

void check_seccomp()
{
	set_quick(true);
	long child = fork_process();
	if (child == 0) {
		const Filter filter[] = {
			{load_word, 0, 0, 0},
			{jump_equal, 0, 1, static_cast<uint32_t>(nr_getppid)},
			{return_value, 0, 0, refuse | error_perm},
			{return_value, 0, 0, allow},
		};
		if (!install(filter, 4))
			exit_now(100);
		int wrong = syscall6(nr_getppid) != -error_perm;
		wrong |= (syscall6(nr_getpid) <= 0) << 1;
		exit_now(wrong);
	}
	int status = wait_for(child);
	CHECK(exited_with(status, 0),
	      "a filter that refuses getppid refuses it (status %x)", status);

	child = fork_process();
	if (child == 0) {
		const Filter filter[] = {
			{load_word, 0, 0, 0},
			{jump_equal, 0, 3, static_cast<uint32_t>(nr_clock_gettime)},
			{load_word, 0, 0, 16},
			{jump_equal, 0, 1, 0x4242},
			{return_value, 0, 0, refuse | error_access},
			{return_value, 0, 0, allow},
		};
		if (!install(filter, 6))
			exit_now(100);
		Timespec time{};
		int wrong = syscall6(nr_clock_gettime, 0x4242, address(&time)) !=
			    -error_access;
		wrong |= (syscall6(nr_clock_gettime, 1, address(&time)) != 0 ||
			  time.seconds <= 0) << 1;
		wrong |= (syscall6(nr_getuid) != 0) << 2;
		exit_now(wrong);
	}
	status = wait_for(child);
	CHECK(exited_with(status, 0),
	      "a filter on clock_gettime's clock refuses that clock alone "
	      "(status %x)", status);

	child = fork_process();
	if (child == 0) {
		constexpr long set_seccomp = 22;
		if (syscall6(nr_prctl, set_seccomp, 1, 0, 0, 0) != 0)
			exit_now(100);
		syscall6(nr_getpid);
		syscall6(nr_exit, 0);
		for (;;)
			;
	}
	status = wait_for(child);
	CHECK((status & 0x7f) == signal_kill,
	      "strict mode kills a task at getpid (status %x)", status);
}

// ---- Tracing --------------------------------------------------------------

constexpr long trace_me = 0;
constexpr long trace_continue_syscall = 24;
constexpr long trace_set_options = 0x4200;
constexpr long trace_get_register_set = 0x4204;
constexpr long trace_good_syscall = 1;

struct Registers {
	uint64_t x[31];
	uint64_t sp;
	uint64_t pc;
	uint64_t pstate;
};

struct Vector {
	void *base;
	size_t length;
};

void check_tracing()
{
	set_quick(true);
	long child = fork_process();
	if (child == 0) {
		syscall6(nr_ptrace, trace_me, 0, 0, 0);
		syscall6(nr_kill, syscall6(nr_getpid), signal_stop);
		syscall6(nr_getppid);
		exit_now(0);
	}
	int status = wait_for(child);
	syscall6(nr_ptrace, trace_set_options, child, 0, trace_good_syscall);
	int stops = 0;
	for (int round = 0; round < 64; round++) {
		syscall6(nr_ptrace, trace_continue_syscall, child, 0, 0);
		status = wait_for(child);
		if ((status & 0x7f) != 0x7f)
			break;
		if (((status >> 8) & 0xff) != (signal_trap | 0x80))
			continue;
		Registers registers{};
		Vector vector{&registers, sizeof(registers)};
		syscall6(nr_ptrace, trace_get_register_set, child, 1,
			 address(&vector));
		if (registers.x[8] == static_cast<uint64_t>(nr_getppid))
			stops++;
	}
	CHECK(stops == 2 && exited_with(status, 0),
	      "a tracer sees getppid's entry and exit (%d stops, status %x)",
	      stops, status);
}

// ---- Speed ----------------------------------------------------------------

template<typename Call>
long best_time(bool quick, Call call)
{
	constexpr long calls = 100000;
	set_quick(quick);
	long best = -1;
	for (int round = 0; round < 7; round++) {
		long start = monotonic_now();
		for (long index = 0; index < calls; index++)
			call();
		long elapsed = (monotonic_now() - start) / (calls / 100);
		if (best < 0 || elapsed < best)
			best = elapsed;
	}
	return best; // hundredths of a nanosecond per call
}

void check_speed()
{
	auto getppid = [] { syscall6(nr_getppid); };
	long ordinary = best_time(false, getppid);
	long quick = best_time(true, getppid);
	CHECK(quick * 3 <= ordinary * 2,
	      "getppid takes %ld.%ld ns answered, %ld.%ld ns ordinarily",
	      quick / 100, quick % 100 / 10, ordinary / 100,
	      ordinary % 100 / 10);
	Timespec time{};
	auto clock = [&time] { syscall6(nr_clock_gettime, 1, address(&time)); };
	ordinary = best_time(false, clock);
	quick = best_time(true, clock);
	CHECK(quick * 3 <= ordinary * 2,
	      "clock_gettime takes %ld.%ld ns answered, %ld.%ld ns ordinarily",
	      quick / 100, quick % 100 / 10, ordinary / 100,
	      ordinary % 100 / 10);
}

int run()
{
	constexpr long current_directory = -100;
	constexpr long read_write = 2;
	switch_fd = static_cast<int>(syscall6(nr_openat, current_directory,
		address("/proc/sys/abi/quick_syscalls"), read_write, 0));
	CHECK(switch_fd >= 0, "abi.quick_syscalls exists (%d)", switch_fd);
	if (switch_fd < 0)
		return failures;
	check_clocks();
	check_identity();
	check_faults();
	check_seccomp();
	check_tracing();
	check_speed();
	set_quick(true);
	syscall6(nr_close, switch_fd);
	return failures;
}

}

extern "C" [[noreturn]] void probe_start(long *)
{
	int status = run();
	say("%d failures\n", status);
	exit_now(status > 255 ? 255 : status);
}

asm(".text\n"
    ".globl _start\n"
    ".type _start, %function\n"
    "_start:\n"
    "	mov	x29, xzr\n"
    "	mov	x30, xzr\n"
    "	mov	x0, sp\n"
    "	bl	probe_start\n");
