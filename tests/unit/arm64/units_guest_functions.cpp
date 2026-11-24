// SPDX-License-Identifier: GPL-2.0-or-later
// Functions the units differential test builds twice: for the guest, as an
// aarch64 Linux ELF that lift_a64.py lifts, and natively. Each takes and
// returns integers, or works on the buffers it is given.
#include <stddef.h>
#include <stdint.h>

#define F extern "C" __attribute__((noinline, used))

F uint64_t f_arith(uint64_t a, uint64_t b, uint64_t c) { return a * 3 + (b >> 7) - (c << 13) + (a ^ ~b) + (b | 0xff00ff00ff00ff00ULL); }
F uint32_t f_arith32(uint32_t a, uint32_t b, uint32_t c) { return a * 7 + (b >> 3) - (c << 5) + (a ^ ~b) + (int32_t)c / 3; }
F int64_t f_div(int64_t a, int64_t b) { return b ? a / b + a % b : 0; }
F uint64_t f_udiv(uint64_t a, uint64_t b) { return b ? a / b * 3 + a % b : 7; }
F int32_t f_div32(int32_t a, int32_t b) { return b ? a / b - a % b : 0; }
F uint64_t f_mulh(uint64_t a, uint64_t b) { return (uint64_t)(((unsigned __int128)a * b) >> 64) ^ (uint64_t)(((__int128)(int64_t)a * (int64_t)b) >> 64); }
F int64_t f_widen(int32_t a, int32_t b, int64_t c) { return (int64_t)a * b + c - (int64_t)(uint32_t)a * (uint32_t)b; }
F uint64_t f_bits(uint64_t a) { return __builtin_clzll(a | 1) + __builtin_ctzll(a | 0x8000000000000000ULL) * 64 + __builtin_bswap64(a) + __builtin_bitreverse64(a); }
F uint32_t f_bits32(uint32_t a) { return __builtin_clz(a | 1) + __builtin_bswap32(a) + (uint16_t)__builtin_bswap16((uint16_t)a) + __builtin_bitreverse32(a); }
F int64_t f_sext(int64_t a) { return (int8_t)a + (int16_t)(a >> 3) + (int32_t)(a >> 7) + ((a << 5) >> 9); }
F uint64_t f_field(uint64_t a, uint64_t b) { return ((a >> 13) & 0x7ff) | ((b & 0x3f) << 20) | (((a >> 40) & 0xff) << 48); }
F uint64_t f_bfi(uint64_t a, uint64_t b) { a &= ~(0xffULL << 8); a |= (b & 0xff) << 8; a = (a & ~0xfffULL) | (b >> 52); return a; }
F int f_cmp(int64_t a, int64_t b) { return (a < b) * 1 + (a == b) * 2 + ((uint64_t)a > (uint64_t)b) * 4 + (a >= 0 && b < 0) * 8; }
F int64_t f_select(int64_t a, int64_t b, int64_t c) { int64_t x = a > b ? a : b; int64_t y = c < 0 ? -c : c; return (a & 1 ? x + 1 : ~y) + (b == c ? 5 : -a); }
F uint64_t f_ccmp(uint64_t a, uint64_t b, uint64_t c) { return (a == 3 || b == 7) + 2 * (a > b && b > c) + 4 * (a != c && (int64_t)b < 0); }
F uint64_t f_carry(uint64_t a, uint64_t b, uint64_t c, uint64_t d) { unsigned __int128 x = ((unsigned __int128)a << 64 | b) + ((unsigned __int128)c << 64 | d); unsigned __int128 y = ((unsigned __int128)a << 64 | b) - ((unsigned __int128)c << 64 | d); return (uint64_t)(x >> 64) ^ (uint64_t)x ^ (uint64_t)(y >> 64) ^ (uint64_t)y; }
F uint64_t f_rot(uint64_t a, unsigned s) { return (a << (s & 63)) ^ (a >> (s & 63)) ^ (uint64_t)((int64_t)a >> (s & 63)) ^ ((a >> (s & 63)) | (a << ((64 - s) & 63))); }
F uint32_t f_rot32(uint32_t a, unsigned s) { return (a << (s & 31)) ^ (a >> (s & 31)) ^ (uint32_t)((int32_t)a >> (s & 31)) ^ ((a >> (s & 31)) | (a << ((32 - s) & 31))); }
F uint64_t f_loop(uint64_t n) { uint64_t s = 0; for (uint64_t i = 0; i < n; i++) s = s * 31 + (i ^ (s >> 3)); return s; }
F uint64_t f_sum8(const uint8_t *p, size_t n) { uint64_t s = 0; for (size_t i = 0; i < n; i++) s += p[i] * (i + 1); return s; }
F int64_t f_sum16(const int16_t *p, size_t n) { int64_t s = 0; for (size_t i = 0; i < n; i++) s += p[i]; return s; }
F uint64_t f_sum32(const uint32_t *p, const int32_t *q, size_t n) { uint64_t s = 0; for (size_t i = 0; i < n; i++) s += p[i] + (int64_t)q[n - 1 - i]; return s; }
F void f_copy(uint64_t *d, const uint64_t *s, size_t n) { for (size_t i = 0; i < n; i += 2) { d[i] = s[i] + 1; d[i + 1] = s[i + 1] ^ s[i]; } }
F void f_bytes(uint8_t *d, const uint8_t *s, size_t n) { while (n--) *d++ = (uint8_t)(*s++ + 3); }
F uint64_t f_index(const uint64_t *p, const uint32_t *idx, size_t n) { uint64_t s = 0; for (size_t i = 0; i < n; i++) s += p[idx[i] & 63] + p[(int32_t)idx[i] >> 30 & 7]; return s; }
F uint64_t f_switch(uint64_t a) { switch (a & 7) { case 0: return a * 3; case 1: return a + 77; case 2: return a ^ 0x1234; case 3: return a >> 2; case 4: return ~a; case 5: return a - 9; case 6: return a << 4; default: return 1; } }
F uint64_t f_leaf(uint64_t a) { return a * a + 1; }
F uint64_t f_calls(uint64_t a, uint64_t b) { return f_leaf(a) + f_leaf(b) * 3 + f_leaf(a ^ b); }
F uint64_t f_fib(uint64_t n) { return n < 2 ? n : f_fib(n - 1) + f_fib(n - 2); }
F uint64_t f_stack(uint64_t a, uint64_t b) { volatile uint64_t buf[24]; for (int i = 0; i < 24; i++) buf[i] = a + i * b; uint64_t s = 0; for (int i = 23; i >= 0; i -= 3) s ^= buf[i]; return s; }
F uint64_t f_struct(const uint8_t *p) { struct { uint8_t a; uint16_t b; uint32_t c; uint64_t d; int8_t e; int16_t f; int32_t g; } x; __builtin_memcpy(&x, p, sizeof x); return x.a + x.b + x.c + x.d + x.e + x.f + x.g; }
F int f_strlen(const char *s) { int n = 0; while (s[n]) n++; return n; }
F uint64_t f_mix(uint64_t a, uint64_t b) { uint64_t x = a; for (int i = 0; i < 37; i++) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; x += b * i; if (x & 0x100) x = ~x; } return x; }
F void f_dcopy(double *d, const double *s, size_t n) { for (size_t i = 0; i < n; i++) d[i] = s[n - 1 - i]; }
F void f_fcopy(float *d, const float *s, size_t n) { for (size_t i = 0; i < n; i++) d[2 * i] = s[i]; }
F void f_qcopy(uint8_t *d, const uint8_t *s, size_t n) { for (size_t i = 0; i < n; i++) __builtin_memcpy(d + 48 * i, s + 40 * i, 48); }
F uint64_t f_ordered(uint64_t *p, uint32_t *q, uint64_t v) { uint64_t a = __atomic_load_n(p, __ATOMIC_ACQUIRE); __atomic_store_n(p, a + v, __ATOMIC_RELEASE); uint32_t b = __atomic_load_n(q, __ATOMIC_ACQUIRE); __atomic_store_n(q, b ^ (uint32_t)v, __ATOMIC_RELEASE); return a * 3 + b; }
#include <arm_neon.h>
static inline double as_double(uint64_t v) { double d; __builtin_memcpy(&d, &v, 8); return d; }
static inline uint64_t double_bits(double d) { uint64_t v; __builtin_memcpy(&v, &d, 8); return v; }
static inline float as_float(uint32_t v) { float f; __builtin_memcpy(&f, &v, 4); return f; }
static inline uint32_t float_bits(float f) { uint32_t v; __builtin_memcpy(&v, &f, 4); return v; }
F uint64_t f_fmath(uint64_t x, uint64_t y) { double a = as_double(x), b = as_double(y); return double_bits(a * b + a / (b + 1.5) - __builtin_sqrt(__builtin_fabs(a)) + __builtin_fma(a, b, 0.25)); }
F uint32_t f_fmath32(uint32_t x, uint32_t y) { float a = as_float(x), b = as_float(y); return float_bits(a * b - a / (b + 3.0f) + __builtin_sqrtf(__builtin_fabsf(b))); }
F int64_t f_fconv(int64_t x, uint64_t y) { double d = (double)x * 0.5 + (double)(uint32_t)y; float f = (float)d; return (int64_t)d + (int32_t)f + (int64_t)(uint64_t)__builtin_fabs(d * 0.25) + (int64_t)__builtin_round(d / 3.0); }
F int f_fcmp(uint64_t x, uint64_t y) { double a = as_double(x), b = as_double(y); return (a < b) + 2 * (a == b) + 4 * (a > b) + 8 * (a != a) + 16 * (a <= b); }
F uint64_t f_fsel(uint64_t x, uint64_t y, uint64_t z) { double a = as_double(x), b = as_double(y), c = as_double(z); double m = a < b ? a : b; return double_bits(c > m ? c - m : m + c); }
F uint64_t f_neon(const uint8_t *p, size_t n) { uint32x4_t acc = vdupq_n_u32(0); for (size_t i = 0; i < n; i++) { uint8x16_t v = vld1q_u8(p + 16 * i); acc = vpadalq_u16(acc, vpaddlq_u8(veorq_u8(v, vdupq_n_u8((uint8_t)i)))); } return vaddvq_u32(acc) + vgetq_lane_u32(acc, 2); }
F void f_fma4(float *d, const float *a, const float *b, size_t n) { for (size_t i = 0; i < n; i++) { float32x4_t x = vld1q_f32(a + 4 * i), y = vld1q_f32(b + 4 * i); vst1q_f32(d + 4 * i, vfmaq_f32(vmulq_n_f32(x, 0.5f), x, y)); } }
F uint64_t f_tbl(const uint8_t *t, uint64_t idx) { uint8x16x2_t tab = {{vld1q_u8(t), vld1q_u8(t + 16)}}; uint8x8_t r = vtbl2_u8((uint8x8x2_t){{vget_low_u8(tab.val[0]), vget_low_u8(tab.val[1])}}, vcreate_u8(idx & 0x0f0f0f0f0f0f0f0fULL)); uint8x16_t q = vqtbl2q_u8(tab, vcombine_u8(vcreate_u8(idx), vcreate_u8(~idx))); return vget_lane_u64(vreinterpret_u64_u8(r), 0) ^ vgetq_lane_u64(vreinterpretq_u64_u8(q), 1); }
F uint64_t f_jump(uint64_t a) { switch (a % 13) { case 0: return a * 7; case 1: return a + 99; case 2: return a ^ 0xabcdef; case 3: return a >> 5; case 4: return ~a + 3; case 5: return a - 19; case 6: return a << 9; case 7: return a * a; case 8: return a | 0xf0f0; case 9: return a & 0x0ff0ff; case 10: return a / 3; case 11: return a % 1000; default: return 42; } }
F uint64_t f_leaf_a(uint64_t a) { return a * 5 + 1; }
F uint64_t f_leaf_b(uint64_t a) { return a ^ (a >> 11); }
F uint64_t f_callptr(uint64_t a, uint64_t b) { uint64_t (*volatile fp)(uint64_t) = (a & 1) ? f_leaf_a : f_leaf_b; uint64_t r = fp(b); fp = (b & 2) ? f_leaf : f_leaf_a; return r + fp(a) * 3; }
F uint64_t f_atomic(uint64_t *p, uint32_t *q, uint8_t *r, uint64_t v) { uint64_t a = __atomic_fetch_add(p, v, __ATOMIC_ACQ_REL); uint32_t b = __atomic_exchange_n(q, (uint32_t)v, __ATOMIC_RELAXED); uint8_t e = (uint8_t)a; bool swapped = __atomic_compare_exchange_n(r, &e, (uint8_t)(v >> 8), false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST); return a ^ b ^ e ^ (swapped ? 0x100 : 0); }
// CRC32 and CRC32C of each width, which the lifter runs as the host's own.
F uint64_t f_crc(uint64_t a, uint64_t b)
{
	uint32_t r = (uint32_t)a;
	__asm__(".arch_extension crc\n\t"
		"crc32b %w0, %w0, %w1\n\tcrc32h %w0, %w0, %w1\n\tcrc32w %w0, %w0, %w1\n\t"
		"crc32x %w0, %w0, %x2\n\tcrc32cb %w0, %w0, %w1\n\tcrc32ch %w0, %w0, %w1\n\t"
		"crc32cw %w0, %w0, %w1\n\tcrc32cx %w0, %w0, %x2"
		: "+r"(r) : "r"((uint32_t)b), "r"(b));
	return r;
}
// LD1 and ST1 of several registers (one wrapping from v31 to v0) and LD1R,
// with and without post-indexing, as the guest's string functions use them.
F uint64_t f_vstruct(uint8_t *d, const uint8_t *p, uint64_t step)
{
	const uint8_t *p0 = p;
	uint8_t *d0 = d;
	__asm__ volatile(
		"ld1 {v16.16b, v17.16b}, [%[p]], #32\n\t"
		"ld1 {v18.8b, v19.8b, v20.8b}, [%[p]], %[step]\n\t"
		"ld1r {v21.4s}, [%[p]], #4\n\t"
		"ld1r {v22.8b}, [%[p]]\n\t"
		"ld1 {v23.16b, v24.16b, v25.16b, v26.16b}, [%[p]]\n\t"
		"ld1 {v31.16b, v0.16b}, [%[p]], %[step]\n\t"
		"ld1r {v27.2d}, [%[p]], %[step]\n\t"
		"eor v16.16b, v16.16b, v21.16b\n\t"
		"st1 {v16.16b, v17.16b}, [%[d]], #32\n\t"
		"st1 {v18.8b, v19.8b, v20.8b}, [%[d]], #24\n\t"
		"st1 {v21.16b, v22.16b, v23.16b, v24.16b}, [%[d]], %[step]\n\t"
		"st1 {v25.8b}, [%[d]], #8\n\t"
		"st1 {v31.16b, v0.16b}, [%[d]]\n\t"
		"add %[d], %[d], #32\n\t"
		"st1 {v26.16b, v27.16b}, [%[d]]"
		: [p] "+r"(p), [d] "+r"(d) : [step] "r"(step)
		: "v0", "v16", "v17", "v18", "v19", "v20", "v21", "v22", "v23", "v24", "v25",
		  "v26", "v27", "v31", "memory");
	return (uint64_t)(p - p0) + (uint64_t)(d - d0) * 1000;
}
// The flags a block sets reach a later block through one that leaves them
// alone, so each block must pass them on.
F uint64_t f_flags_through(uint64_t a, uint64_t b, uint64_t c)
{
	uint64_t r;
	__asm__ volatile("cmp %x[a], %x[b]\n\t"
		"b 1f\n"
		"1:\tadd %x[c], %x[c], #1\n\t"
		"b 2f\n"
		"2:\tcsel %x[r], %x[a], %x[c], lt"
		: [r] "=&r"(r), [c] "+r"(c) : [a] "r"(a), [b] "r"(b) : "cc");
	return r;
}
// An instruction the lifter leaves to the streams begins the block after the
// branch, so that block retires nothing and is no entry. Never run.
F void f_streams_leader(void) { __asm__ volatile("b 1f\n1:\tudf #0"); }
// The LSE atomics of each width and ordering, as the guest's libraries use
// them; the comparison runs CAS both ways.
F uint64_t f_lse(uint64_t *p, uint32_t *q, uint8_t *r, uint16_t *h, uint64_t v, uint64_t expected)
{
	uint64_t a, e = expected, z = v;
	uint32_t b, c, w = (uint32_t)v;
	uint32_t d, f, g = (uint32_t)v;
	__asm__ volatile(".arch_extension lse\n\t"
		"ldaddal %x[v], %x[a], [%[p]]\n\t"
		"ldclr %w[v], %w[b], [%[q]]\n\t"
		"ldeorlb %w[v], %w[d], [%[r]]\n\t"
		"ldsetah %w[v], %w[f], [%[h]]\n\t"
		"ldsmax %w[v], %w[c], [%[q]]\n\t"
		"lduminl %x[v], xzr, [%[p]]\n\t"
		"stumax %x[v], [%[p]]\n\t"
		"swpal %w[w], %w[w], [%[q]]\n\t"
		"casal %x[e], %x[z], [%[p]]\n\t"
		"casab %w[g], %w[v], [%[r]]\n\t"
		: [a] "=&r"(a), [b] "=&r"(b), [c] "=&r"(c), [d] "=&r"(d), [f] "=&r"(f),
		  [e] "+&r"(e), [w] "+&r"(w), [g] "+&r"(g)
		: [v] "r"(v), [z] "r"(z), [p] "r"(p), [q] "r"(q), [r] "r"(r), [h] "r"(h)
		: "memory");
	return a ^ ((uint64_t)b << 1) ^ ((uint64_t)c << 2) ^ d ^ ((uint64_t)f << 3) ^
		(e << 5) ^ ((uint64_t)w << 7) ^ ((uint64_t)g << 11);
}
