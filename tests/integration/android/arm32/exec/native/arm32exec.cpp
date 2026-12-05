// SPDX-License-Identifier: Apache-2.0
// arm32exec: a static AArch32 program (A32 code) without a C library. It makes its system calls itself with svc #0
// and prints one line per check, "ok   NAME DETAIL" or "FAIL NAME DETAIL", then "done N checks, M failed". It exits
// 0 only when every check passed. It never divides with the C operators, which would need a C library's
// __aeabi_uidiv or the divide instructions that one of its checks tests.
#include <asm/fcntl.h>
#include <asm/signal.h>
#include <asm/unistd.h>
#include <linux/mman.h>
#include <linux/utsname.h>

#define AT_FDCWD (-100)
#define CLOCK_MONOTONIC 1
#define DT_DIR 4

typedef unsigned long long u64;

// --- System calls -------------------------------------------------------------------------------------------------

static long sys6(long n, long a, long b, long c, long d, long e, long f) {
    register long r7 __asm__("r7") = n;
    register long r0 __asm__("r0") = a;
    register long r1 __asm__("r1") = b;
    register long r2 __asm__("r2") = c;
    register long r3 __asm__("r3") = d;
    register long r4 __asm__("r4") = e;
    register long r5 __asm__("r5") = f;
    __asm__ volatile("svc #0" : "+r"(r0) : "r"(r7), "r"(r1), "r"(r2), "r"(r3), "r"(r4), "r"(r5) : "memory");
    return r0;
}

#define sys0(n) sys6((n), 0, 0, 0, 0, 0, 0)
#define sys1(n, a) sys6((n), (long)(a), 0, 0, 0, 0, 0)
#define sys2(n, a, b) sys6((n), (long)(a), (long)(b), 0, 0, 0, 0)
#define sys3(n, a, b, c) sys6((n), (long)(a), (long)(b), (long)(c), 0, 0, 0)
#define sys4(n, a, b, c, d) sys6((n), (long)(a), (long)(b), (long)(c), (long)(d), 0, 0)

static int failed_call(long result) {
    return (unsigned long)result >= (unsigned long)-4095;
}

// --- Output -------------------------------------------------------------------------------------------------------

static char line[512];
static unsigned length;
static unsigned checks, failures;

static void put(const char *text) {
    while (*text && length < sizeof line - 1) line[length++] = *text++;
}

static void put_u(u64 value) {
    static const u64 powers[] = {10000000000000000000ULL, 1000000000000000000ULL, 100000000000000000ULL,
                                 10000000000000000ULL, 1000000000000000ULL, 100000000000000ULL, 10000000000000ULL,
                                 1000000000000ULL, 100000000000ULL, 10000000000ULL, 1000000000ULL, 100000000ULL,
                                 10000000ULL, 1000000ULL, 100000ULL, 10000ULL, 1000ULL, 100ULL, 10ULL, 1ULL};
    char digits[2] = {0, 0};
    int started = 0;
    for (unsigned i = 0; i < sizeof powers / sizeof powers[0]; ++i) {
        char digit = '0';
        while (value >= powers[i]) {
            value -= powers[i];
            ++digit;
        }
        if (digit != '0' || started || powers[i] == 1) {
            started = 1;
            digits[0] = digit;
            put(digits);
        }
    }
}

static void put_i(long value) {
    if (value < 0) {
        put("-");
        put_u((u64)0 - (u64)(long long)value);
    } else {
        put_u((u64)value);
    }
}

static void put_hex(unsigned long value) {
    char digits[11] = "0x";
    for (int i = 0; i < 8; ++i) digits[2 + i] = "0123456789abcdef"[(value >> (28 - 4 * i)) & 15];
    digits[10] = 0;
    put(digits);
}

static long write_all(const char *data, unsigned size) {
    return sys3(__NR_write, 1, data, size);
}

/** Starts the line of a check; end() fills in its verdict. */
static void begin(const char *name) {
    length = 0;
    put("____ ");
    put(name);
}

static void end(int ok) {
    const char *verdict = ok ? "ok  " : "FAIL";
    for (int i = 0; i < 4; ++i) line[i] = verdict[i];
    line[length++] = '\n';
    ++checks;
    if (write_all(line, length) != (long)length || !ok) ++failures;
    length = 0;
}

static int same(const char *a, const char *b) {
    while (*a && *a == *b) ++a, ++b;
    return *a == *b;
}

// --- Checks -------------------------------------------------------------------------------------------------------

static void check_write(void) {
    static const char banner[] = "# arm32exec: a static AArch32 program on raw system calls\n";
    long written = write_all(banner, sizeof banner - 1);
    begin("write");
    put(" returned=");
    put_i(written);
    end(written == (long)(sizeof banner - 1));
}

static long check_ids(void) {
    long pid = sys0(__NR_getpid);
    begin("getpid");
    put(" pid=");
    put_i(pid);
    end(pid > 0);
    long tid = sys0(__NR_gettid);
    begin("gettid");
    put(" tid=");
    put_i(tid);
    end(tid == pid);
    return pid;
}

static void check_uname(void) {
    static struct new_utsname names;
    long result = sys1(__NR_uname, &names);
    begin("uname");
    put(" sysname=");
    put(names.sysname);
    put(" release=");
    put(names.release);
    put(" machine=");
    put(names.machine);
    end(result == 0 && same(names.sysname, "Linux"));
}

static void check_clocks(void) {
    struct {
        long sec, nsec;
    } first = {0, 0}, second = {0, 0};
    long a = sys2(__NR_clock_gettime, CLOCK_MONOTONIC, &first);
    long b = sys2(__NR_clock_gettime, CLOCK_MONOTONIC, &second);
    begin("clock_gettime");
    put(" monotonic=");
    put_i(second.sec);
    put("s");
    int ordered = second.sec > first.sec || (second.sec == first.sec && second.nsec >= first.nsec);
    end(a == 0 && b == 0 && first.nsec >= 0 && first.nsec < 1000000000 && second.nsec >= 0 &&
        second.nsec < 1000000000 && ordered);

    struct {
        long long sec, nsec;
    } wide = {0, 0};
    long c = sys2(__NR_clock_gettime64, CLOCK_MONOTONIC, &wide);
    begin("clock_gettime64");
    put(" monotonic=");
    put_u((u64)wide.sec);
    put("s");
    end(c == 0 && wide.nsec >= 0 && wide.nsec < 1000000000 && wide.sec >= second.sec);
}

static void check_mmap(void) {
    const unsigned size = 8192;
    long address = sys6(__NR_mmap2, 0, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    begin("mmap2");
    if (failed_call(address)) {
        put(" error=");
        put_i(address);
        end(0);
        return;
    }
    volatile unsigned *words = (volatile unsigned *)address;
    unsigned zero = 0, wrong = 0;
    for (unsigned i = 0; i < size / 4; ++i) zero |= words[i];
    for (unsigned i = 0; i < size / 4; ++i) words[i] = i * 2654435761u;
    for (unsigned i = 0; i < size / 4; ++i) wrong += words[i] != i * 2654435761u;
    long unmapped = sys2(__NR_munmap, address, size);
    put(" address=");
    put_hex((unsigned long)address);
    put(" zeroed=");
    put(zero ? "no" : "yes");
    put(" mismatches=");
    put_u(wrong);
    put(" munmap=");
    put_i(unmapped);
    end(zero == 0 && wrong == 0 && unmapped == 0 && ((unsigned long)address & 4095) == 0);
}

/** Entries of a directory listing: their count, a hash of their names in order, and the type of ".". */
struct listing {
    long error;
    unsigned count, hash, dot_type;
};

static void note(struct listing *listing, const char *name, unsigned type) {
    if (same(name, ".")) listing->dot_type = type;
    ++listing->count;
    for (; *name; ++name) listing->hash = (listing->hash ^ (unsigned char)*name) * 16777619u;
    listing->hash = (listing->hash ^ '/') * 16777619u;
}

static struct listing list_directory(int wide) {
    static char buffer[4096] __attribute__((aligned(8)));
    struct listing listing = {0, 0, 2166136261u, 0};
    long fd = wide ? sys4(__NR_openat, AT_FDCWD, "/proc/self", O_RDONLY | O_DIRECTORY, 0)
                   : sys3(__NR_open, "/proc/self", O_RDONLY | O_DIRECTORY, 0);
    if (failed_call(fd)) {
        listing.error = fd;
        return listing;
    }
    for (;;) {
        long size = sys3(wide ? __NR_getdents64 : __NR_getdents, fd, buffer, sizeof buffer);
        if (failed_call(size)) {
            listing.error = size;
            break;
        }
        if (size == 0) break;
        for (long at = 0; at < size;) {
            const char *entry = buffer + at;
            unsigned short record;
            const char *name;
            unsigned type;
            if (wide) {
                // struct linux_dirent64: u64 d_ino, s64 d_off, u16 d_reclen, u8 d_type, char d_name[].
                record = *(const unsigned short *)(entry + 16);
                type = (unsigned char)entry[18];
                name = entry + 19;
            } else {
                // struct linux_dirent: unsigned long d_ino, d_off, u16 d_reclen, char d_name[]; d_type is its
                // last byte.
                record = *(const unsigned short *)(entry + 8);
                type = (unsigned char)entry[record - 1];
                name = entry + 10;
            }
            if (record == 0) {
                listing.error = -1;
                break;
            }
            note(&listing, name, type);
            at += record;
        }
        if (listing.error) break;
    }
    sys1(__NR_close, fd);
    return listing;
}

static void check_getdents(void) {
    struct listing old = list_directory(0);
    begin("getdents");
    put(" /proc/self entries=");
    put_u(old.count);
    put(" error=");
    put_i(old.error);
    end(old.error == 0 && old.count > 2 && old.dot_type == DT_DIR);

    struct listing wide = list_directory(1);
    begin("getdents64");
    put(" /proc/self entries=");
    put_u(wide.count);
    put(" error=");
    put_i(wide.error);
    put(wide.hash == old.hash ? " names=as-getdents" : " names=differ");
    end(wide.error == 0 && wide.count == old.count && wide.hash == old.hash && wide.dot_type == DT_DIR);
}

static long sdiv(long a, long b) {
    long q;
    __asm__(".arch_extension idiv\n\tsdiv %0, %1, %2" : "=r"(q) : "r"(a), "r"(b));
    return q;
}

static unsigned long udiv(unsigned long a, unsigned long b) {
    unsigned long q;
    __asm__(".arch_extension idiv\n\tudiv %0, %1, %2" : "=r"(q) : "r"(a), "r"(b));
    return q;
}

static void check_divide(void) {
    volatile long a = -100, b = 7, zero = 0, minimum = (long)0x80000000ul, minus_one = -1;
    volatile unsigned long c = 0xfffffff0ul, d = 16;
    long q1 = sdiv(a, b), q2 = sdiv(a, zero), q3 = sdiv(minimum, minus_one);
    unsigned long q4 = udiv(c, d);
    begin("idiv");
    put(" -100/7=");
    put_i(q1);
    put(" x/0=");
    put_i(q2);
    put(" min/-1=");
    put_hex((unsigned long)q3);
    put(" 0xfffffff0/16=");
    put_hex(q4);
    end(q1 == -14 && q2 == 0 && q3 == minimum && q4 == 0x0ffffffful);
}

static void check_neon(void) {
    static unsigned a[4] __attribute__((aligned(16))) = {1, 2, 3, 0xffffffffu};
    static unsigned b[4] __attribute__((aligned(16))) = {10, 20, 30, 2};
    static unsigned sum[4] __attribute__((aligned(16)));
    static float x[4] __attribute__((aligned(16))) = {1.5f, -2.0f, 0.25f, 8.0f};
    static float product[4] __attribute__((aligned(16)));
    __asm__ volatile("vld1.32 {d0-d1}, [%[a]]\n\t"
                     "vld1.32 {d2-d3}, [%[b]]\n\t"
                     "vadd.i32 q0, q0, q1\n\t"
                     "vst1.32 {d0-d1}, [%[sum]]\n\t"
                     "vld1.32 {d4-d5}, [%[x]]\n\t"
                     "vmul.f32 q2, q2, q2\n\t"
                     "vst1.32 {d4-d5}, [%[product]]"
                     :
                     : [a] "r"(a), [b] "r"(b), [sum] "r"(sum), [x] "r"(x), [product] "r"(product)
                     : "d0", "d1", "d2", "d3", "d4", "d5", "memory");
    begin("neon");
    put(" vadd.i32=");
    for (int i = 0; i < 4; ++i) {
        put(i ? "," : "");
        put_u(sum[i]);
    }
    int squares = product[0] == 2.25f && product[1] == 4.0f && product[2] == 0.0625f && product[3] == 64.0f;
    put(squares ? " vmul.f32=ok" : " vmul.f32=wrong");
    end(sum[0] == 11 && sum[1] == 22 && sum[2] == 33 && sum[3] == 1 && squares);
}

__attribute__((target("thumb"), noinline)) static unsigned thumb_mix(unsigned a, unsigned b) {
    return (a << 3) ^ (b >> 2) ^ 0x5a5a5a5au;
}

static void check_thumb(void) {
    volatile unsigned a = 0x12345678u, b = 0x9abcdef0u;
    unsigned (*volatile function)(unsigned, unsigned) = thumb_mix;
    unsigned got = function(a, b);
    unsigned want = (a << 3) ^ (b >> 2) ^ 0x5a5a5a5au;
    begin("thumb");
    put(" interworking=");
    put_hex(got);
    end(got == want && ((unsigned long)function & 1) == 1);
}

static void check_arm_calls(void) {
    const unsigned long value = 0x5a5a1230ul;
    unsigned long tls = 0;
    long set = sys1(__ARM_NR_set_tls, value);
    __asm__ volatile("mrc p15, 0, %0, c13, c0, 3" : "=r"(tls));
    begin("set_tls");
    put(" TPIDRURO=");
    put_hex(tls);
    end(set == 0 && tls == value);

    static char code[256] __attribute__((aligned(64)));
    long flushed = sys3(__ARM_NR_cacheflush, code, code + sizeof code, 0);
    begin("cacheflush");
    put(" returned=");
    put_i(flushed);
    end(flushed == 0);
}

static volatile int caught_signal, caught_info;

static void on_signal(int signal, void *info, void *context) {
    (void)context;
    caught_signal = signal;
    caught_info = *(int *)info;  // siginfo_t.si_signo
}

__attribute__((naked)) static void restore(void) {
    __asm__ volatile("mov r7, %0\n\tsvc #0" : : "i"(__NR_rt_sigreturn));
}

static void check_signal(long pid) {
    // The kernel's struct sigaction for rt_sigaction: handler, flags, restorer, a 64-bit mask.
    struct {
        void (*handler)(int, void *, void *);
        unsigned long flags;
        void (*restorer)(void);
        unsigned long mask[2];
    } action = {on_signal, SA_SIGINFO | SA_RESTORER, restore, {0, 0}};
    long installed = sys4(__NR_rt_sigaction, SIGUSR1, &action, 0, 8);
    // A program keeps the signal mask of the thread that started it: an application's runtime
    // blocks SIGUSR1 in its threads, so it is unblocked here.
    unsigned long unblock[2] = {1ul << (SIGUSR1 - 1), 0};
    long unblocked = sys4(__NR_rt_sigprocmask, SIG_UNBLOCK, unblock, 0, 8);
    volatile unsigned survivor = 0xc0ffee11u;
    long sent = sys3(__NR_tgkill, pid, sys0(__NR_gettid), SIGUSR1);
    begin("signal");
    put(" rt_sigaction=");
    put_i(installed);
    put(" rt_sigprocmask=");
    put_i(unblocked);
    put(" tgkill=");
    put_i(sent);
    put(" handler=");
    put_i(caught_signal);
    end(installed == 0 && unblocked == 0 && sent == 0 && caught_signal == SIGUSR1 && caught_info == SIGUSR1 &&
        survivor == 0xc0ffee11u);
}

// --- Entry --------------------------------------------------------------------------------------------------------

extern "C" int arm32exec_main(void) __attribute__((used));

int arm32exec_main(void) {
    check_write();
    long pid = check_ids();
    check_uname();
    check_clocks();
    check_mmap();
    check_getdents();
    check_divide();
    check_neon();
    check_thumb();
    check_arm_calls();
    check_signal(pid);
    length = 0;
    put("done ");
    put_u(checks);
    put(" checks, ");
    put_u(failures);
    put(" failed\n");
    write_all(line, length);
    return failures == 0 ? 0 : 1;
}

extern "C" __attribute__((naked, noreturn)) void _start(void) {
    __asm__ volatile("bic sp, sp, #7\n\t"
                     "bl arm32exec_main\n\t"
                     "mov r7, %0\n\t"
                     "svc #0"
                     :
                     : "i"(__NR_exit_group));
}
