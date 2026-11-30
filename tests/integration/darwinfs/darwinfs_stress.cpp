// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * A freestanding arm64 Linux program (C++20, no library) that checks a
 * directory's data against a model of what it wrote, for darwinfs:
 *
 *	darwinfs_stress DIR SEED ROUND [WORKERS [OPERATIONS]]
 *
 * It first checks the files that DIR/manifest names (the last round's),
 * then runs a round: WORKERS processes each change their own files with
 * writes, positioned writes, appends, shared mappings, truncations,
 * replacements by rename, exchanges and hard links, keeping a model of every
 * file's bytes and checking files against it as they go, while two readers
 * read and stat every file. Each worker then checks its files against its
 * model, the round writes the model's sizes and FNV-1a 64 hashes to
 * DIR/manifest, syncs, and prints "darwinfs-stress: RESULT ...". A host can
 * hash the same files to check they reached it. Every byte is the model's,
 * not the filesystem's, so a lost or misplaced write shows as a difference.
 */
typedef unsigned long u64;
typedef long s64;
typedef unsigned int u32;
typedef int s32;
typedef unsigned char u8;

#define AT_FDCWD (-100)
#define O_RDONLY 0
#define O_WRONLY 1
#define O_RDWR 2
#define O_CREAT 0100
#define O_TRUNC 01000
#define O_APPEND 02000
#define O_DIRECTORY 040000
#define RENAME_EXCHANGE 2
#define PROT_READ 1
#define PROT_WRITE 2
#define MAP_SHARED 1
#define MAP_PRIVATE 2
#define MAP_ANONYMOUS 0x20
#define MS_SYNC 4
#define SIGCHLD 17
#define SIGKILL 9
#define EPERM 1
#define ENOENT 2
#define EACCES 13
#define EEXIST 17

struct kstat {
	u64 dev, ino;
	u32 mode, nlink, uid, gid;
	u64 rdev, pad1;
	s64 size;
	s32 blksize, pad2;
	s64 blocks;
	s64 atime, atime_ns, mtime, mtime_ns, ctime, ctime_ns;
	u32 unused[2];
};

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
#define S0(n) sys6(n, 0, 0, 0, 0, 0, 0)
#define S1(n, a) sys6(n, (long)(a), 0, 0, 0, 0, 0)
#define S2(n, a, b) sys6(n, (long)(a), (long)(b), 0, 0, 0, 0)
#define S3(n, a, b, c) sys6(n, (long)(a), (long)(b), (long)(c), 0, 0, 0)
#define S4(n, a, b, c, d) sys6(n, (long)(a), (long)(b), (long)(c), (long)(d), 0, 0)
#define S5(n, a, b, c, d, e) sys6(n, (long)(a), (long)(b), (long)(c), (long)(d), (long)(e), 0)
#define S6(n, a, b, c, d, e, f) sys6(n, (long)(a), (long)(b), (long)(c), (long)(d), (long)(e), (long)(f))

#define openat_(p, f, m) S4(56, AT_FDCWD, p, f, m)
#define close_(fd) S1(57, fd)
#define read_(fd, b, n) S3(63, fd, b, n)
#define write_(fd, b, n) S3(64, fd, b, n)
#define pread_(fd, b, n, o) S4(67, fd, b, n, o)
#define pwrite_(fd, b, n, o) S4(68, fd, b, n, o)
#define fsync_(fd) S1(82, fd)
#define ftruncate_(fd, n) S2(46, fd, n)
#define fstat_(fd, s) S2(80, fd, s)
#define stat_(p, s) S4(79, AT_FDCWD, p, s, 0)
#define mkdir_(p, m) S3(34, AT_FDCWD, p, m)
#define unlink_(p) S3(35, AT_FDCWD, p, 0)
#define link_(a, b) S5(37, AT_FDCWD, a, AT_FDCWD, b, 0)
#define rename2_(a, b, f) S5(276, AT_FDCWD, a, AT_FDCWD, b, f)
#define mmap_(a, l, p, f, fd, o) S6(222, a, l, p, f, fd, o)
#define munmap_(a, l) S2(215, a, l)
#define msync_(a, l, f) S3(227, a, l, f)
#define fork_() S5(220, SIGCHLD, 0, 0, 0, 0)
#define wait4_(p, s) S4(260, p, s, 0, 0)
#define kill_(p, s) S2(129, p, s)
#define sync_() S0(81)
#define exit_(c) S1(94, c)

extern "C" {

void *memset(void *d, int c, unsigned long n)
{
	u8 *p = static_cast<u8 *>(d);
	while (n--)
		*p++ = static_cast<u8>(c);
	return d;
}

void *memcpy(void *d, const void *s, unsigned long n)
{
	u8 *p = static_cast<u8 *>(d);
	const u8 *q = static_cast<const u8 *>(s);
	while (n--)
		*p++ = *q++;
	return d;
}

int memcmp(const void *a, const void *b, unsigned long n)
{
	const u8 *p = static_cast<const u8 *>(a);
	const u8 *q = static_cast<const u8 *>(b);
	for (; n; n--, p++, q++)
		if (*p != *q)
			return *p - *q;
	return 0;
}

unsigned long strlen(const char *s)
{
	unsigned long n = 0;
	while (s[n])
		n++;
	return n;
}

}

#define FILES 8
#define MAX_SIZE (1536L * 1024)
#define CHUNK 65536

static char line[512];

static char *append(char *at, const char *s)
{
	while (*s && at < line + sizeof(line) - 2)
		*at++ = *s++;
	return at;
}

static char *append_number(char *at, long value)
{
	char digits[24];
	int n = 0;
	unsigned long v = static_cast<unsigned long>(value < 0 ? -value : value);
	if (value < 0)
		*at++ = '-';
	do {
		digits[n++] = static_cast<char>('0' + v % 10);
		v /= 10;
	} while (v);
	while (n)
		*at++ = digits[--n];
	return at;
}

static char *append_hex(char *at, u64 value)
{
	for (int shift = 60; shift >= 0; shift -= 4)
		*at++ = "0123456789abcdef"[(value >> shift) & 15];
	return at;
}

static void say(char *end)
{
	*end++ = '\n';
	write_(1, line, end - line);
}

static long parse(const char *s)
{
	long v = 0;
	while (*s >= '0' && *s <= '9')
		v = v * 10 + (*s++ - '0');
	return v;
}

static u64 fnv(const u8 *data, long size, u64 hash = 0xcbf29ce484222325UL)
{
	for (long i = 0; i < size; i++)
		hash = (hash ^ data[i]) * 0x100000001b3UL;
	return hash;
}

struct prng {
	u64 state;
	u64 next()
	{
		state ^= state >> 12;
		state ^= state << 25;
		state ^= state >> 27;
		return state * 0x2545f4914f6cdd1dUL;
	}
	long below(long n) { return static_cast<long>(next() % static_cast<u64>(n)); }
	void fill(u8 *p, long n)
	{
		for (long i = 0; i < n; i++)
			p[i] = static_cast<u8>(next() >> 32);
	}
};

static const char *directory;

/* DIR/NAME in a buffer of the caller's. */
static const char *path_of(char *buffer, const char *name)
{
	char *at = buffer;
	for (const char *s = directory; *s; s++)
		*at++ = *s;
	*at++ = '/';
	for (const char *s = name; *s; s++)
		*at++ = *s;
	*at = 0;
	return buffer;
}

static void file_name(char *buffer, int worker, int index, char kind = 'f')
{
	char *at = buffer;
	*at++ = 'w';
	*at++ = static_cast<char>('0' + worker);
	*at++ = '-';
	*at++ = kind;
	*at++ = static_cast<char>('0' + index);
	*at = 0;
}

static void *anonymous(long size)
{
	long p = mmap_(0, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if (p < 0 && p > -4096) {
		say(append(line, "darwinfs-stress: FAIL out of memory"));
		exit_(2);
	}
	return reinterpret_cast<void *>(p);
}

/* Reads a whole file into `buffer` (at most `capacity` bytes); its size or
 * a negative errno. */
static long read_file(const char *path, u8 *buffer, long capacity)
{
	int fd = openat_(path, O_RDONLY, 0);
	long total = 0;
	if (fd < 0)
		return fd;
	for (;;) {
		long want = capacity - total < CHUNK ? capacity - total : CHUNK;
		long n = want > 0 ? read_(fd, buffer + total, want) : 0;
		if (n < 0) {
			close_(fd);
			return n;
		}
		if (n == 0)
			break;
		total += n;
	}
	close_(fd);
	return total;
}

static int write_all(int fd, const u8 *data, long size)
{
	while (size > 0) {
		long n = write_(fd, data, size);
		if (n <= 0)
			return -1;
		data += n;
		size -= n;
	}
	return 0;
}

/* One worker's files and their model. */
struct worker {
	int id;
	struct prng random;
	u8 *model[FILES];
	long size[FILES];
	bool exists[FILES];
	u8 *scratch;
	long failures;
	long operations;
};

static void fail(struct worker *w, const char *what, int index, long detail)
{
	char *at = append(line, "darwinfs-stress: FAIL w");
	at = append_number(at, w->id);
	at = append(at, " f");
	at = append_number(at, index);
	at = append(at, " ");
	at = append(at, what);
	at = append(at, " (");
	at = append_number(at, detail);
	say(append(at, ")"));
	w->failures++;
}

/* The file as the filesystem has it, against the model. */
static void check(struct worker *w, int index, const char *what)
{
	char name[16];
	char path[512];
	struct kstat st;
	long got;
	file_name(name, w->id, index);
	path_of(path, name);
	if (!w->exists[index]) {
		if (stat_(path, &st) != -ENOENT)
			fail(w, what, index, -1);
		return;
	}
	if (stat_(path, &st) != 0 || st.size != w->size[index]) {
		fail(w, "size", index, st.size);
		return;
	}
	got = read_file(path, w->scratch, MAX_SIZE + 1);
	if (got != w->size[index] || memcmp(w->scratch, w->model[index], got) != 0)
		fail(w, what, index, got);
}

static void operate(struct worker *w)
{
	struct prng &r = w->random;
	int index = static_cast<int>(r.below(FILES));
	char name[16];
	char path[512];
	file_name(name, w->id, index);
	path_of(path, name);
	u8 *model = w->model[index];
	long &size = w->size[index];
	long op = r.below(10);

	if (!w->exists[index] && op != 0)
		op = 0;
	switch (op) {
	case 0: { /* replace through a written, synced temporary */
		char temporary[512];
		char temporary_name[16];
		long length = r.below(512 * 1024);
		file_name(temporary_name, w->id, 0, 't');
		path_of(temporary, temporary_name);
		int fd = openat_(temporary, O_WRONLY | O_CREAT | O_TRUNC, 0600);
		r.fill(model, length);
		for (long at = 0; at < length;) {
			long piece = 1 + r.below(70000);
			if (piece > length - at)
				piece = length - at;
			if (write_all(fd, model + at, piece))
				fail(w, "write", index, at);
			at += piece;
		}
		if (r.below(2))
			fsync_(fd);
		close_(fd);
		if (rename2_(temporary, path, 0) != 0)
			fail(w, "rename", index, 0);
		size = length;
		w->exists[index] = true;
		break;
	}
	case 1: { /* a positioned write, past the end too */
		long length = 1 + r.below(65536);
		long offset = r.below(MAX_SIZE - length);
		int fd = openat_(path, O_RDWR, 0);
		r.fill(w->scratch, length);
		if (pwrite_(fd, w->scratch, length, offset) != length)
			fail(w, "pwrite", index, offset);
		close_(fd);
		if (offset > size)
			memset(model + size, 0, offset - size);
		memcpy(model + offset, w->scratch, length);
		if (offset + length > size)
			size = offset + length;
		break;
	}
	case 2: { /* small writes that end in unaligned places */
		int fd = openat_(path, O_RDWR, 0);
		for (int n = 0; n < 8; n++) {
			long length = 1 + r.below(300);
			long offset = size ? r.below(size) : 0;
			if (offset + length > MAX_SIZE)
				continue;
			r.fill(w->scratch, length);
			if (pwrite_(fd, w->scratch, length, offset) != length)
				fail(w, "small pwrite", index, offset);
			memcpy(model + offset, w->scratch, length);
			if (offset + length > size)
				size = offset + length;
		}
		close_(fd);
		break;
	}
	case 3: { /* append */
		long length = 1 + r.below(16384);
		if (size + length > MAX_SIZE)
			break;
		int fd = openat_(path, O_WRONLY | O_APPEND, 0);
		r.fill(model + size, length);
		if (write_all(fd, model + size, length))
			fail(w, "append", index, size);
		close_(fd);
		size += length;
		break;
	}
	case 4: { /* a shared mapping */
		if (size == 0)
			break;
		int fd = openat_(path, O_RDWR, 0);
		long p = mmap_(0, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
		if (p < 0 && p > -4096) {
			fail(w, "mmap", index, p);
			close_(fd);
			break;
		}
		u8 *map = reinterpret_cast<u8 *>(p);
		long length = 1 + r.below(size < 65536 ? size : 65536);
		long offset = r.below(size - length + 1);
		r.fill(model + offset, length);
		memcpy(map + offset, model + offset, length);
		if (memcmp(map, model, size) != 0)
			fail(w, "mapping", index, offset);
		if (r.below(2) && msync_(map, size, MS_SYNC) != 0)
			fail(w, "msync", index, 0);
		munmap_(map, size);
		close_(fd);
		break;
	}
	case 5: { /* truncate */
		long length = r.below(MAX_SIZE);
		int fd = openat_(path, O_RDWR, 0);
		if (ftruncate_(fd, length) != 0)
			fail(w, "ftruncate", index, length);
		close_(fd);
		if (length > size)
			memset(model + size, 0, length - size);
		size = length;
		break;
	}
	case 6: { /* exchange two files */
		int other = static_cast<int>(r.below(FILES));
		char other_name[16];
		char other_path[512];
		if (other == index || !w->exists[other])
			break;
		file_name(other_name, w->id, other);
		path_of(other_path, other_name);
		if (rename2_(path, other_path, RENAME_EXCHANGE) != 0) {
			fail(w, "exchange", index, other);
			break;
		}
		u8 *swap = w->model[index];
		w->model[index] = w->model[other];
		w->model[other] = swap;
		long swap_size = w->size[index];
		w->size[index] = w->size[other];
		w->size[other] = swap_size;
		break;
	}
	case 7: { /* move under a hard link, where the policy allows one */
		char link_name[16];
		char link_path[512];
		struct kstat st;
		file_name(link_name, w->id, 0, 'h');
		path_of(link_path, link_name);
		unlink_(link_path);
		long error = link_(path, link_path);
		if (error == -EACCES || error == -EPERM)
			break;
		if (error != 0) {
			fail(w, "link", index, error);
			break;
		}
		if (stat_(path, &st) != 0 || st.nlink != 2)
			fail(w, "nlink", index, st.nlink);
		if (unlink_(path) != 0 || rename2_(link_path, path, 0) != 0)
			fail(w, "relink", index, 0);
		break;
	}
	default:
		check(w, index, "content");
		break;
	}
	w->operations++;
}

static void reader(int id)
{
	struct prng r = {0x9e3779b97f4a7c15UL * (id + 1)};
	u8 *buffer = static_cast<u8 *>(anonymous(CHUNK));
	for (;;) {
		char name[16];
		char path[512];
		struct kstat st;
		file_name(name, static_cast<int>(r.below(8)), static_cast<int>(r.below(FILES)));
		path_of(path, name);
		int fd = openat_(path, O_RDONLY, 0);
		if (fd < 0)
			continue;
		fstat_(fd, &st);
		long offset = st.size > 0 ? r.below(st.size) : 0;
		pread_(fd, buffer, 1 + r.below(CHUNK), offset);
		close_(fd);
	}
}

static long run_worker(int id, u64 seed, long round, long operations)
{
	struct worker w = {};
	w.id = id;
	w.random.state = (seed ^ (static_cast<u64>(round) << 40) ^ (static_cast<u64>(id + 1) << 20)) | 1;
	w.scratch = static_cast<u8 *>(anonymous(MAX_SIZE + 1));
	for (int i = 0; i < FILES; i++) {
		char name[16];
		char path[512];
		w.model[i] = static_cast<u8 *>(anonymous(MAX_SIZE));
		file_name(name, id, i);
		path_of(path, name);
		long got = read_file(path, w.model[i], MAX_SIZE);
		w.exists[i] = got >= 0;
		w.size[i] = got > 0 ? got : 0;
	}
	for (long n = 0; n < operations; n++)
		operate(&w);
	for (int i = 0; i < FILES; i++)
		check(&w, i, "final content");
	/* The model's sizes and hashes, for the manifest. */
	char manifest[512];
	char manifest_name[16];
	file_name(manifest_name, id, 0, 'm');
	path_of(manifest, manifest_name);
	int fd = openat_(manifest, O_WRONLY | O_CREAT | O_TRUNC, 0600);
	for (int i = 0; i < FILES; i++) {
		char name[16];
		if (!w.exists[i])
			continue;
		file_name(name, id, i);
		char *at = append(line, name);
		at = append(at, " ");
		at = append_number(at, w.size[i]);
		at = append(at, " ");
		at = append_hex(at, fnv(w.model[i], w.size[i]));
		*at++ = '\n';
		write_all(fd, reinterpret_cast<u8 *>(line), at - line);
	}
	fsync_(fd);
	close_(fd);
	char *at = append(line, "darwinfs-stress: worker ");
	at = append_number(at, id);
	at = append(at, " operations=");
	at = append_number(at, w.operations);
	at = append(at, " failures=");
	say(append_number(at, w.failures));
	return w.failures;
}

/* Checks the files the last round's manifest names; the count of files that
 * differ, or -1 without a manifest. */
static long verify(long *files)
{
	char path[512];
	static u8 text[65536];
	long length = read_file(path_of(path, "manifest"), text, sizeof(text) - 1);
	long bad = 0;
	*files = 0;
	if (length < 0)
		return -1;
	u8 *buffer = static_cast<u8 *>(anonymous(MAX_SIZE + 1));
	for (long at = 0; at < length;) {
		char name[64];
		long n = 0;
		while (at < length && text[at] != ' ' && n < 63)
			name[n++] = static_cast<char>(text[at++]);
		name[n] = 0;
		at++;
		long size = 0;
		while (at < length && text[at] != ' ')
			size = size * 10 + (text[at++] - '0');
		at++;
		u64 hash = 0;
		while (at < length && text[at] != '\n') {
			u8 c = text[at++];
			hash = hash << 4 | static_cast<u64>(c <= '9' ? c - '0' : c - 'a' + 10);
		}
		at++;
		long got = read_file(path_of(path, name), buffer, MAX_SIZE + 1);
		(*files)++;
		if (got != size || fnv(buffer, got) != hash) {
			char *p = append(line, "darwinfs-stress: FAIL verify ");
			p = append(p, name);
			p = append(p, " size ");
			p = append_number(p, got);
			p = append(p, " expected ");
			say(append_number(p, size));
			bad++;
		}
	}
	return bad;
}

static int run(int argc, char **argv)
{
	if (argc < 4) {
		say(append(line, "usage: darwinfs_stress DIR SEED ROUND [WORKERS [OPERATIONS]]"));
		return 2;
	}
	directory = argv[1];
	u64 seed = static_cast<u64>(parse(argv[2]));
	long round = parse(argv[3]);
	long workers = argc > 4 ? parse(argv[4]) : 4;
	long operations = argc > 5 ? parse(argv[5]) : 300;
	long failures = 0;
	long files = 0;
	long pids[10];
	long readers[2];

	if (workers < 1 || workers > 8)
		workers = 4;
	mkdir_(directory, 0700);
	long bad = verify(&files);
	if (bad >= 0) {
		char *at = append(line, "darwinfs-stress: verify files=");
		at = append_number(at, files);
		at = append(at, " bad=");
		say(append_number(at, bad));
		failures += bad;
	}
	for (int i = 0; i < 2; i++) {
		readers[i] = fork_();
		if (readers[i] == 0) {
			reader(i);
			exit_(0);
		}
	}
	for (long i = 0; i < workers; i++) {
		pids[i] = fork_();
		if (pids[i] == 0)
			exit_(run_worker(static_cast<int>(i), seed, round, operations) ? 1 : 0);
	}
	for (long i = 0; i < workers; i++) {
		int status = 0;
		wait4_(pids[i], &status);
		if (status != 0)
			failures++;
	}
	for (int i = 0; i < 2; i++) {
		int status = 0;
		kill_(readers[i], SIGKILL);
		wait4_(readers[i], &status);
	}
	/* The round's manifest: the workers' ones, joined. */
	static u8 text[65536];
	long length = 0;
	for (long i = 0; i < workers; i++) {
		char name[16];
		char path[512];
		file_name(name, static_cast<int>(i), 0, 'm');
		long got = read_file(path_of(path, name), text + length,
				     static_cast<long>(sizeof(text)) - length);
		if (got > 0)
			length += got;
		unlink_(path);
	}
	char next[512];
	char manifest[512];
	path_of(next, "manifest.next");
	path_of(manifest, "manifest");
	int fd = openat_(next, O_WRONLY | O_CREAT | O_TRUNC, 0600);
	write_all(fd, text, length);
	fsync_(fd);
	close_(fd);
	rename2_(next, manifest, 0);
	sync_();
	char *at = append(line, "darwinfs-stress: RESULT round=");
	at = append_number(at, round);
	at = append(at, " verified=");
	at = append_number(at, files);
	at = append(at, " failures=");
	say(append_number(at, failures));
	return failures ? 1 : 0;
}

extern "C" [[noreturn]] void start_c(long *stack)
{
	int argc = static_cast<int>(stack[0]);
	char **argv = reinterpret_cast<char **>(stack + 1);
	exit_(run(argc, argv));
	for (;;)
		;
}

__asm__(".globl _start\n"
	"_start:\n"
	"	mov x0, sp\n"
	"	bl start_c\n");
