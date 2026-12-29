// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * A freestanding arm64 Linux /init (C++20, no library) that checks darwinfs and powers off: it
 * mounts the share tagged "fstest", exercises it, mounts it again to check
 * that everything persisted, and logs "fstest: PASS|FAIL ..." lines and a
 * final "fstest: RESULT pass=N fail=M" to the kernel log.
 */
typedef unsigned long u64;
typedef long s64;
typedef unsigned int u32;
typedef int s32;
typedef unsigned short u16;
typedef unsigned char u8;

#define AT_FDCWD (-100)
#define O_RDONLY 0
#define O_WRONLY 1
#define O_RDWR 2
#define O_CREAT 0100
#define O_EXCL 0200
#define O_TRUNC 01000
#define O_APPEND 02000
#define O_DIRECTORY 040000
#define AT_SYMLINK_NOFOLLOW 0x100
#define AT_REMOVEDIR 0x200
#define S_IFMT 0170000
#define S_IFDIR 0040000
#define S_IFREG 0100000
#define S_IFLNK 0120000
#define S_IFIFO 0010000
#define S_IFCHR 0020000
#define ENOENT 2
#define EEXIST 17
#define ENOTEMPTY 39
#define ELOOP 40
#define ENODATA 61
#define EILSEQ 84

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

struct kstatfs {
	s64 type, bsize;
	u64 blocks, bfree, bavail, files, ffree;
	s32 fsid[2];
	s64 namelen, frsize, flags, spare[4];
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
#define truncate_(p, n) S2(45, p, n)
#define fallocate_(fd, m, o, l) S4(47, fd, m, o, l)
#define mkdir_(p, m) S3(34, AT_FDCWD, p, m)
#define unlink_(p) S3(35, AT_FDCWD, p, 0)
#define rmdir_(p) S3(35, AT_FDCWD, p, AT_REMOVEDIR)
#define symlink_(t, p) S3(36, t, AT_FDCWD, p)
#define link_(a, b) S5(37, AT_FDCWD, a, AT_FDCWD, b, 0)
#define rename2_(a, b, f) S5(276, AT_FDCWD, a, AT_FDCWD, b, f)
#define mknod_(p, m, d) S4(33, AT_FDCWD, p, m, d)
#define chmod_(p, m) S4(53, AT_FDCWD, p, m, 0)
#define chown_(p, u, g) S5(54, AT_FDCWD, p, u, g, 0)
#define stat_(p, s) S4(79, AT_FDCWD, p, s, 0)
#define lstat_(p, s) S4(79, AT_FDCWD, p, s, AT_SYMLINK_NOFOLLOW)
#define readlink_(p, b, n) S4(78, AT_FDCWD, p, b, n)
#define getdents_(fd, b, n) S3(61, fd, b, n)
#define setxattr_(p, n, v, s, f) S5(5, p, n, v, s, f)
#define getxattr_(p, n, v, s) S4(8, p, n, v, s)
#define lgetxattr_(p, n, v, s) S4(9, p, n, v, s)
#define listxattr_(p, b, s) S3(11, p, b, s)
#define removexattr_(p, n) S2(14, p, n)
#define mmap_(a, l, p, f, fd, o) S6(222, a, l, p, f, fd, o)
#define munmap_(a, l) S2(215, a, l)
#define msync_(a, l, f) S3(227, a, l, f)
#define statfs_(p, b) S2(43, p, b)
#define mount_(s, t, f, fl, d) S5(40, s, t, f, fl, d)
#define umount_(t) S2(39, t, 0)
#define sync_() S0(81)
#define ioctl_(fd, c, a) S3(29, fd, c, a)
#define nanosleep_(t) S2(101, t, 0)
#define utimensat_(p, t) S4(88, AT_FDCWD, p, t, 0)
#define fchmod_(fd, m) S2(52, fd, m)
#define fchown_(fd, u, g) S3(55, fd, u, g)
#define futimens_(fd, t) S4(88, fd, 0, t, 0)
#define fstat_(fd, s) S2(80, fd, s)
#define fsetxattr_(fd, n, v, s, f) S5(7, fd, n, v, s, f)
#define clock_gettime_(c, t) S2(113, c, t)

#define FS_IOC_GETFLAGS 0x80086601L
#define FS_IOC_SETFLAGS 0x40086602L
#define FS_IOC_FSGETXATTR 0x801c581fL
#define FS_IOC_FSSETXATTR 0x401c5820L
#define FS_PROJINHERIT_FL 0x20000000

struct fsxattr {
	u32 xflags, extsize, nextents, projid, cowextsize;
	u8 pad[8];
};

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

static int log_fd = -1;
static int passed, failed;
static char line[512];

static void put(const char *s)
{
	write_(log_fd, s, strlen(s));
}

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

static void report(int ok, const char *name, long detail)
{
	char *at = append(line, "<5>fstest: ");
	at = append(at, ok ? "PASS " : "FAIL ");
	at = append(at, name);
	if (!ok) {
		at = append(at, " (");
		at = append_number(at, detail);
		at = append(at, ")");
	}
	*at = 0;
	put(line);
	if (ok)
		passed++;
	else
		failed++;
}

#define CHECK(cond, name, detail) report(!!(cond), name, (long)(detail))

static int contains(const char *list, long size, const char *name)
{
	long at = 0;
	while (at < size) {
		if (strlen(list + at) == strlen(name) &&
		    !memcmp(list + at, name, strlen(name)))
			return 1;
		at += strlen(list + at) + 1;
	}
	return 0;
}

static u8 big[65536];
static u8 huge[1 << 20];
static u8 back[1 << 20];
/* /mnt/d/f as phase one last saw it. */
static struct kstat seen;

/* An access ACL: user::rw- user:2000:r-- group::r-- mask::r-- other::--- */
static const u8 acl[] = {
	2, 0, 0, 0,
	1, 0, 6, 0, 0xff, 0xff, 0xff, 0xff,
	2, 0, 4, 0, 0xd0, 0x07, 0, 0,
	4, 0, 4, 0, 0xff, 0xff, 0xff, 0xff,
	0x10, 0, 4, 0, 0xff, 0xff, 0xff, 0xff,
	0x20, 0, 0, 0, 0xff, 0xff, 0xff, 0xff,
};

static void phase_one(void)
{
	struct kstat st;
	struct kstatfs sf;
	char buffer[256];
	long r;
	int fd;

	r = statfs_("/mnt", &sf);
	CHECK(r == 0 && sf.type == 0x64617277, "statfs reports darwinfs", r);

	r = stat_("/mnt/hostfile.txt", &st);
	CHECK(r == 0 && st.mode == (S_IFREG | 0644) && st.uid == 0,
	      "a host file takes the mount's defaults", st.mode);
	fd = openat_("/mnt/hostfile.txt", O_RDONLY, 0);
	r = read_(fd, buffer, sizeof(buffer));
	CHECK(r == 10 && !memcmp(buffer, "from-host\n", 10), "read a host file", r);
	close_(fd);

	r = mkdir_("/mnt/d", 0750);
	CHECK(r == 0, "mkdir", r);
	r = stat_("/mnt/d", &st);
	CHECK(r == 0 && st.mode == (S_IFDIR | 0750), "the directory's mode", st.mode);

	fd = openat_("/mnt/d/f", O_RDWR | O_CREAT | O_EXCL, 0640);
	CHECK(fd >= 0, "create", fd);
	r = write_(fd, "hello world", 11);
	CHECK(r == 11, "write", r);
	r = pwrite_(fd, "X", 1, 100);
	CHECK(r == 1, "pwrite past the end", r);
	r = pread_(fd, buffer, 16, 0);
	CHECK(r == 16 && !memcmp(buffer, "hello world\0\0\0\0\0", 16),
	      "pread sees the bytes and the hole", r);
	CHECK(fsync_(fd) == 0, "fsync", 0);
	close_(fd);
	r = stat_("/mnt/d/f", &st);
	CHECK(r == 0 && st.size == 101 && st.mode == (S_IFREG | 0640),
	      "size and mode", st.size);

	CHECK(chmod_("/mnt/d/f", 0600) == 0, "chmod", 0);
	CHECK(chown_("/mnt/d/f", 1000, 1001) == 0, "chown", 0);
	r = stat_("/mnt/d/f", &st);
	CHECK(r == 0 && st.mode == (S_IFREG | 0600) && st.uid == 1000 &&
	      st.gid == 1001, "chmod and chown take", st.uid);

	CHECK(symlink_("f", "/mnt/d/link") == 0, "symlink", 0);
	r = readlink_("/mnt/d/link", buffer, sizeof(buffer));
	CHECK(r == 1 && buffer[0] == 'f', "readlink", r);
	r = lstat_("/mnt/d/link", &st);
	CHECK(r == 0 && (st.mode & S_IFMT) == S_IFLNK, "lstat sees a link",
	      st.mode);
	r = stat_("/mnt/d/link", &st);
	CHECK(r == 0 && (st.mode & S_IFMT) == S_IFREG && st.size == 101,
	      "stat follows the link inside the guest", st.size);

	CHECK(link_("/mnt/d/f", "/mnt/d/hard") == 0, "link", 0);
	{
		struct kstat a, b;
		stat_("/mnt/d/f", &a);
		stat_("/mnt/d/hard", &b);
		CHECK(a.ino == b.ino && b.nlink == 2, "one inode, two names",
		      b.nlink);
	}

	CHECK(mknod_("/mnt/d/fifo", S_IFIFO | 0600, 0) == 0, "mkfifo", 0);
	r = lstat_("/mnt/d/fifo", &st);
	CHECK(r == 0 && (st.mode & S_IFMT) == S_IFIFO, "a FIFO", st.mode);
	CHECK(mknod_("/mnt/d/null", S_IFCHR | 0666, 0x103) == 0, "mknod c 1 3", 0);
	r = stat_("/mnt/d/null", &st);
	CHECK(r == 0 && (st.mode & S_IFMT) == S_IFCHR && st.rdev == 0x103,
	      "a device keeps its number", st.rdev);
	fd = openat_("/mnt/d/null", O_WRONLY, 0);
	r = write_(fd, "gone!", 5);
	CHECK(fd >= 0 && r == 5, "the device node opens the guest's null", r);
	close_(fd);

	fd = openat_("/mnt/d/a", O_RDWR | O_CREAT, 0644);
	write_(fd, "A", 1);
	close_(fd);
	fd = openat_("/mnt/d/b", O_RDWR | O_CREAT, 0644);
	write_(fd, "BB", 2);
	close_(fd);
	r = rename2_("/mnt/d/a", "/mnt/d/b", 1);
	CHECK(r == -EEXIST, "RENAME_NOREPLACE", r);
	r = rename2_("/mnt/d/a", "/mnt/d/b", 2);
	CHECK(r == 0, "RENAME_EXCHANGE", r);
	stat_("/mnt/d/a", &st);
	CHECK(st.size == 2, "the names were exchanged", st.size);
	r = rename2_("/mnt/d/a", "/mnt/d/c", 0);
	CHECK(r == 0 && stat_("/mnt/d/a", &st) == -ENOENT, "rename", r);

	r = setxattr_("/mnt/d/f", "user.k", "v", 1, 0);
	CHECK(r == 0, "setxattr user.", r);
	r = setxattr_("/mnt/d/f", "security.selinux", "u:object_r:test:s0", 19, 0);
	CHECK(r == 0, "setxattr security.selinux", r);
	r = getxattr_("/mnt/d/f", "security.selinux", buffer, sizeof(buffer));
	CHECK(r == 19 && !memcmp(buffer, "u:object_r:test:s0", 19),
	      "getxattr security.selinux", r);
	r = listxattr_("/mnt/d/f", buffer, sizeof(buffer));
	CHECK(r > 0 && contains(buffer, r, "user.k") &&
	      contains(buffer, r, "security.selinux"), "listxattr", r);
	CHECK(removexattr_("/mnt/d/f", "user.k") == 0, "removexattr", 0);
	r = getxattr_("/mnt/d/f", "user.k", buffer, sizeof(buffer));
	CHECK(r == -ENODATA, "a removed attribute is gone", r);
	r = lgetxattr_("/mnt/d/link", "security.selinux", buffer, sizeof(buffer));
	CHECK(r == -ENODATA || r > 0, "lgetxattr on a link", r);

	r = setxattr_("/mnt/d/f", "system.posix_acl_access", acl, sizeof(acl), 0);
	CHECK(r == 0, "set an access ACL", r);
	r = getxattr_("/mnt/d/f", "system.posix_acl_access", buffer, sizeof(buffer));
	CHECK(r == (long)sizeof(acl), "read the ACL back", r);
	r = stat_("/mnt/d/f", &st);
	CHECK(r == 0 && (st.mode & 0777) == 0640, "the ACL's mask is the group mode",
	      st.mode & 0777);

	fd = openat_("/mnt/d/map", O_RDWR | O_CREAT, 0644);
	CHECK(ftruncate_(fd, 8192) == 0, "ftruncate", 0);
	{
		char *p = (char *)mmap_(0, 8192, 3, 1, fd, 0);
		CHECK((long)p > 0, "mmap MAP_SHARED", (long)p);
		if ((long)p > 0) {
			for (int i = 0; i < 8192; i++)
				p[i] = (char)('a' + i % 26);
			CHECK(msync_(p, 8192, 4) == 0, "msync", 0);
			munmap_(p, 8192);
		}
	}
	close_(fd);
	fd = openat_("/mnt/d/map", O_RDONLY, 0);
	r = pread_(fd, buffer, 26, 26 * 100);
	CHECK(r == 26 && !memcmp(buffer, "abcdefghijklmnopqrstuvwxyz", 26),
	      "mapped writes reach the file", r);
	close_(fd);

	fd = openat_("/mnt/d/tmp", O_RDWR | O_CREAT, 0600);
	write_(fd, "abc", 3);
	CHECK(unlink_("/mnt/d/tmp") == 0, "unlink an open file", 0);
	r = pread_(fd, buffer, 3, 0);
	CHECK(r == 3 && !memcmp(buffer, "abc", 3), "it stays readable", r);
	close_(fd);

	fd = openat_("/mnt/d", O_RDONLY | O_DIRECTORY, 0);
	{
		static u8 dents[8192];
		int found = 0;
		long n;
		while ((n = getdents_(fd, dents, sizeof(dents))) > 0) {
			for (long at = 0; at < n;) {
				u16 reclen = *(u16 *)(dents + at + 16);
				const char *name = (const char *)(dents + at + 19);
				const char *want[] = {"f", "link", "hard", "fifo",
						      "null", "b", "c", "map"};
				for (int i = 0; i < 8; i++)
					if (strlen(name) == strlen(want[i]) &&
					    !memcmp(name, want[i], strlen(want[i])))
						found++;
				at += reclen;
			}
		}
		CHECK(found == 8, "getdents lists every entry", found);
	}
	close_(fd);

	fd = openat_("/mnt/d/big", O_RDWR | O_CREAT, 0644);
	for (int i = 0; i < (int)sizeof(big); i++)
		big[i] = (u8)(i * 7 + 3);
	r = 0;
	for (int i = 0; i < 16; i++)
		r += write_(fd, big, sizeof(big));
	CHECK(r == 16 * (long)sizeof(big), "write a megabyte", r);
	{
		int same = 1;
		for (int i = 0; i < 16 && same; i++) {
			static u8 back[65536];
			if (pread_(fd, back, sizeof(back), (long)i * sizeof(big)) !=
			    (long)sizeof(back) || memcmp(back, big, sizeof(big)))
				same = 0;
		}
		CHECK(same, "read the megabyte back", 0);
	}
	CHECK(fallocate_(fd, 0, 1 << 20, 4096) == 0, "fallocate extends", 0);
	CHECK(fallocate_(fd, 3, 0, 4096) == 0, "punch a hole", 0);
	r = pread_(fd, buffer, 16, 100);
	CHECK(r == 16 && !memcmp(buffer, "\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0", 16),
	      "the hole reads as zeros", r);
	stat_("/mnt/d/big", &st);
	CHECK(st.size == (1 << 20) + 4096, "the allocated size", st.size);
	close_(fd);

	/* One write of a megabyte reaches the host in several calls, and the
	 * blocks the host gave it show at once. */
	fd = openat_("/mnt/d/huge", O_RDWR | O_CREAT, 0644);
	for (int i = 0; i < (int)sizeof(huge); i++)
		huge[i] = (u8)(i * 13 + 5);
	r = write_(fd, huge, sizeof(huge));
	CHECK(r == (long)sizeof(huge), "one write of a megabyte", r);
	r = S2(80, fd, &st);
	CHECK(r == 0 && st.size == (long)sizeof(huge) && st.blocks >= 2048,
	      "fstat after a write has the host's blocks", st.blocks);
	close_(fd);
	fd = openat_("/mnt/d/mapbig", O_RDWR | O_CREAT, 0644);
	ftruncate_(fd, 262144);
	{
		char *p = (char *)mmap_(0, 262144, 3, 1, fd, 0);
		CHECK((long)p > 0, "mmap 64 pages", (long)p);
		if ((long)p > 0) {
			for (int i = 0; i < 262144; i++)
				p[i] = (char)(i * 3 + 1);
			CHECK(msync_(p, 262144, 4) == 0, "msync 64 pages", 0);
			munmap_(p, 262144);
		}
	}
	close_(fd);

	CHECK(truncate_("/mnt/d/c", 1) == 0, "truncate", 0);
	stat_("/mnt/d/c", &st);
	CHECK(st.size == 1, "the truncated size", st.size);

	fd = openat_("/mnt/\xe6\xb8\xac\xe8\xa9\xa6.txt", O_RDWR | O_CREAT, 0644);
	CHECK(fd >= 0, "a UTF-8 name", fd);
	close_(fd);
	fd = openat_("/mnt/\xff\xfe", O_RDWR | O_CREAT, 0644);
	report(1, fd >= 0 ? "a non-UTF-8 name was accepted" :
			    "a non-UTF-8 name was refused", fd);
	if (fd >= 0)
		close_(fd);

	r = stat_("/mnt/escape/passwd", &st);
	CHECK(r < 0, "a host symbolic link out of the share is not followed", r);

	/* vold's emulated storage: a project ID, and its inheritance. */
	CHECK(mkdir_("/mnt/q", 0770) == 0, "mkdir a project directory", 0);
	fd = openat_("/mnt/q", O_RDONLY | O_DIRECTORY, 0);
	{
		struct fsxattr fsx;
		unsigned int flags = 0;
		r = ioctl_(fd, FS_IOC_FSGETXATTR, &fsx);
		CHECK(r == 0 && fsx.projid == 0, "FS_IOC_FSGETXATTR", r);
		fsx.projid = 1055;
		r = ioctl_(fd, FS_IOC_FSSETXATTR, &fsx);
		CHECK(r == 0, "FS_IOC_FSSETXATTR sets a project", r);
		r = ioctl_(fd, FS_IOC_GETFLAGS, &flags);
		flags |= FS_PROJINHERIT_FL;
		CHECK(r == 0 && ioctl_(fd, FS_IOC_SETFLAGS, &flags) == 0,
		      "FS_IOC_SETFLAGS sets FS_PROJINHERIT_FL", r);
	}
	close_(fd);
	CHECK(mkdir_("/mnt/q/child", 0770) == 0, "mkdir in the project", 0);
	fd = openat_("/mnt/q/child", O_RDONLY | O_DIRECTORY, 0);
	{
		struct fsxattr fsx;
		unsigned int flags = 0;
		ioctl_(fd, FS_IOC_FSGETXATTR, &fsx);
		ioctl_(fd, FS_IOC_GETFLAGS, &flags);
		CHECK(fsx.projid == 1055 && (flags & FS_PROJINHERIT_FL),
		      "a child directory inherits the project", fsx.projid);
	}
	close_(fd);
	fd = openat_("/mnt/q/child/file", O_RDWR | O_CREAT, 0660);
	{
		struct fsxattr fsx;
		ioctl_(fd, FS_IOC_FSGETXATTR, &fsx);
		CHECK(fsx.projid == 1055, "a file inherits the project", fsx.projid);
	}
	close_(fd);
	r = listxattr_("/mnt/q", buffer, sizeof(buffer));
	CHECK(r >= 0 && !contains(buffer, r, "system.darwinfs.fileattr"),
	      "the stored attributes stay hidden", r);

	CHECK(mkdir_("/mnt/d/sub", 0755) == 0, "mkdir sub", 0);
	fd = openat_("/mnt/d/sub/x", O_RDWR | O_CREAT, 0644);
	close_(fd);
	r = rmdir_("/mnt/d/sub");
	CHECK(r == -ENOTEMPTY, "rmdir a full directory", r);
	unlink_("/mnt/d/sub/x");
	CHECK(rmdir_("/mnt/d/sub") == 0, "rmdir", 0);
	CHECK(stat_("/mnt/d/f", &seen) == 0, "stat after the changes", 0);
}

/* Whether a file holds `expected` from `offset` on. */
static int holds(const char *path, long offset, const u8 *expected, long length)
{
	int fd = openat_(path, O_RDONLY, 0);
	long got = 0;
	if (fd < 0)
		return 0;
	while (got < length) {
		long n = pread_(fd, back + got, length - got, offset + got);
		if (n <= 0)
			break;
		got += n;
	}
	close_(fd);
	return got == length && !memcmp(back, expected, length);
}

/* The times futimens() gives a removed file, long before any the test has. */
static const s64 old_times[4] = {978307200, 0, 978307200, 0};

/* The files that took a removed file's name, as they were made. */
static struct kstat heir, successor, namesake;

/* An open file outlives its name, and what is done to it then reaches neither
 * the host's file that took the name nor nothing: it is still a file. */
static void removed_files(void)
{
	struct kstat st;
	char buffer[16];
	long r;
	int fd, other;

	fd = openat_("/mnt/d/gone", O_RDWR | O_CREAT, 0600);
	write_(fd, "abc", 3);
	unlink_("/mnt/d/gone");
	r = ftruncate_(fd, 8192);
	fstat_(fd, &st);
	CHECK(r == 0 && st.size == 8192 && st.nlink == 0,
	      "ftruncate extends a removed file", r);
	r = pread_(fd, buffer, 8, 0);
	CHECK(r == 8 && !memcmp(buffer, "abc\0\0\0\0\0", 8),
	      "its bytes stand, and zeros follow", r);
	r = ftruncate_(fd, 2);
	fstat_(fd, &st);
	CHECK(r == 0 && st.size == 2 && pread_(fd, buffer, 8, 0) == 2,
	      "ftruncate cuts a removed file", r);
	r = write_(fd, "de", 2);
	fstat_(fd, &st);
	CHECK(r == 2 && st.size == 5, "a removed file is written", st.size);
	r = fchmod_(fd, 0640);
	fstat_(fd, &st);
	CHECK(r == 0 && st.mode == (S_IFREG | 0640), "fchmod of a removed file", r);
	r = fchown_(fd, 1000, 1001);
	fstat_(fd, &st);
	CHECK(r == 0 && st.uid == 1000 && st.gid == 1001,
	      "fchown of a removed file", r);
	r = futimens_(fd, old_times);
	fstat_(fd, &st);
	CHECK(r == 0 && st.mtime == old_times[2], "futimens of a removed file", r);

	/* The name goes to a new file. */
	other = openat_("/mnt/d/gone", O_RDWR | O_CREAT | O_EXCL, 0604);
	write_(other, "heir", 4);
	fstat_(other, &heir);
	close_(other);
	r = fchmod_(fd, 0777);
	CHECK(r == 0 && futimens_(fd, old_times) == 0 && ftruncate_(fd, 9) == 0,
	      "a removed file whose name another has", r);
	fsetxattr_(fd, "user.removed", "x", 1, 0);
	close_(fd);

	/* A rename puts another file in its place. */
	fd = openat_("/mnt/d/over", O_RDWR | O_CREAT, 0600);
	other = openat_("/mnt/d/over.new", O_RDWR | O_CREAT, 0604);
	write_(other, "successor", 9);
	fstat_(other, &successor);
	close_(other);
	rename2_("/mnt/d/over.new", "/mnt/d/over", 0);
	r = ftruncate_(fd, 4096);
	fstat_(fd, &st);
	CHECK(r == 0 && st.size == 4096 && fchmod_(fd, 0777) == 0 &&
	      futimens_(fd, old_times) == 0, "a file a rename replaced", r);
	close_(fd);

	/* Another link is left, and another file takes the first name. */
	fd = openat_("/mnt/d/first", O_RDWR | O_CREAT, 0600);
	link_("/mnt/d/first", "/mnt/d/second");
	unlink_("/mnt/d/first");
	other = openat_("/mnt/d/first", O_RDWR | O_CREAT | O_EXCL, 0604);
	fstat_(other, &namesake);
	close_(other);
	r = fchmod_(fd, 0640);
	CHECK(r == 0 && ftruncate_(fd, 5) == 0 && futimens_(fd, old_times) == 0,
	      "a file with another link left", r);
	close_(fd);
	r = stat_("/mnt/d/second", &st);
	CHECK(r == 0 && st.mode == (S_IFREG | 0640) && st.size == 5 &&
	      st.mtime == old_times[2], "its other link shows the changes", st.mode);
}

/* Whether the file at `path` is as `made`, but for what its link count and
 * the host's clock make of it. */
static int unchanged(const char *path, const struct kstat *made)
{
	struct kstat st;
	return stat_(path, &st) == 0 && st.ino == made->ino &&
	       st.mode == made->mode && st.uid == made->uid &&
	       st.size == made->size && st.mtime != old_times[2];
}

static void phase_two(void)
{
	struct kstat st;
	char buffer[256];
	long r;
	int fd;

	r = stat_("/mnt/d/f", &st);
	CHECK(r == 0 && st.mode == (S_IFREG | 0640) && st.uid == 1000 &&
	      st.gid == 1001 && st.nlink == 2, "metadata survives a remount",
	      st.mode);
	r = readlink_("/mnt/d/link", buffer, sizeof(buffer));
	CHECK(r == 1 && buffer[0] == 'f', "the link survives", r);
	r = lstat_("/mnt/d/fifo", &st);
	CHECK(r == 0 && (st.mode & S_IFMT) == S_IFIFO, "the FIFO survives", st.mode);
	r = getxattr_("/mnt/d/f", "security.selinux", buffer, sizeof(buffer));
	CHECK(r == 19, "the label survives", r);
	r = getxattr_("/mnt/d/f", "system.posix_acl_access", buffer, sizeof(buffer));
	CHECK(r == (long)sizeof(acl), "the ACL survives", r);
	fd = openat_("/mnt/d/map", O_RDONLY, 0);
	r = pread_(fd, buffer, 4, 8188);
	CHECK(r == 4 && !memcmp(buffer, "yzab", 4), "mapped data survives", r);
	close_(fd);

	/* The attributes the guest held after its changes were the host's. */
	r = stat_("/mnt/d/f", &st);
	CHECK(r == 0 && st.mtime == seen.mtime && st.mtime_ns == seen.mtime_ns &&
	      st.ctime == seen.ctime && st.ctime_ns == seen.ctime_ns &&
	      st.size == seen.size && st.blocks == seen.blocks,
	      "the attributes held were the host's", st.mtime_ns - seen.mtime_ns);
	/* Cold reads go through readahead. */
	memset(huge, 0, 4096);
	for (int i = 4096; i < (1 << 20); i++)
		huge[i] = big[i % sizeof(big)];
	CHECK(holds("/mnt/d/big", 0, huge, 1 << 20) &&
	      holds("/mnt/d/big", 1 << 20, huge, 4096),
	      "the megabyte with its hole survives", 0);
	for (int i = 0; i < (int)sizeof(huge); i++)
		huge[i] = (u8)(i * 13 + 5);
	CHECK(holds("/mnt/d/huge", 0, huge, sizeof(huge)),
	      "one write's megabyte survives", 0);
	for (int i = 0; i < 262144; i++)
		huge[i] = (u8)(i * 3 + 1);
	CHECK(holds("/mnt/d/mapbig", 0, huge, 262144),
	      "64 mapped pages survive", 0);
	/* A few bytes into a page the cache does not hold. */
	fd = openat_("/mnt/d/huge", O_RDWR, 0);
	r = pwrite_(fd, "XYZ", 3, 300001);
	close_(fd);
	for (int i = 0; i < (int)sizeof(huge); i++)
		huge[i] = (u8)(i * 13 + 5);
	memcpy(huge + 300001, "XYZ", 3);
	CHECK(r == 3 && holds("/mnt/d/huge", 0, huge, sizeof(huge)),
	      "a write into an uncached page", r);
	/* What was done to removed files, read from the host afresh. */
	CHECK(unchanged("/mnt/d/gone", &heir) &&
	      getxattr_("/mnt/d/gone", "user.removed", buffer, sizeof(buffer)) < 0,
	      "the file with a removed one's name kept its own attributes", 0);
	CHECK(unchanged("/mnt/d/over", &successor),
	      "so did the one a rename put in its place", 0);
	CHECK(unchanged("/mnt/d/first", &namesake),
	      "and the one with a removed link's name", 0);
	r = stat_("/mnt/d/second", &st);
	CHECK(r == 0 && st.mode == (S_IFREG | 0640) && st.size == 5 &&
	      st.mtime == old_times[2], "the other link's changes survive", st.mode);
	fd = openat_("/mnt/done", O_RDWR | O_CREAT | O_TRUNC, 0644);
	write_(fd, "ok\n", 3);
	close_(fd);
}

static void sleep_ms(long ms)
{
	s64 interval[2] = {ms / 1000, (ms % 1000) * 1000000};
	nanosleep_(interval);
}

static long now_ms(void)
{
	s64 now[2];
	clock_gettime_(1, now);
	return now[0] * 1000 + now[1] / 1000000;
}

/* Writes `length` bytes of `fill` from `offset`, a page at a time. */
static long fill_file(int fd, long offset, char fill, long length)
{
	static char page[4096];
	long done = 0;
	memset(page, fill, sizeof(page));
	while (done < length) {
		long n = pwrite_(fd, page, length - done > 4096 ? 4096 : length - done,
				 offset + done);
		if (n <= 0)
			return done;
		done += n;
	}
	return done;
}

/* Whether `length` bytes at `at` are all `fill`. */
static int all_of(const char *at, char fill, long length)
{
	for (long i = 0; i < length; i++)
		if (at[i] != fill)
			return 0;
	return 1;
}

/* Whether a file starts with `length` bytes of `expected`, and with
 * `whole`, holds nothing more. */
static int file_holds(const char *path, const char *expected, long length,
		      int whole)
{
	char buffer[64];
	int fd = openat_(path, O_RDONLY, 0);
	long r = fd >= 0 ? pread_(fd, buffer, sizeof(buffer), 0) : fd;
	if (fd >= 0)
		close_(fd);
	return (whole ? r == length : r >= length) &&
	       !memcmp(buffer, expected, length);
}

static int whole_file(const char *path, const char *expected, long length)
{
	return file_holds(path, expected, length, 1);
}

#define ACTIMEO 300
#define PAGES 4
#define MAPPED (PAGES * 4096)

/*
 * Two coherent mounts of one share, /mnt (A) and /mnt2 (B), each with its
 * own caches: what B writes reaches A only through close-to-open and
 * attributes older than actimeo, since the host reports no change the guest
 * itself made.
 */
static void phase_three(void)
{
	struct kstat st, before;
	char buffer[64];
	long r;
	int fd, a, b;

	/* A same-size rewrite that puts the modification time back is told by
	 * its change time. */
	fd = openat_("/mnt2/x", O_RDWR | O_CREAT | O_TRUNC, 0644);
	write_(fd, "aaaa", 4);
	close_(fd);
	CHECK(whole_file("/mnt/x", "aaaa", 4), "A reads x", 0);
	stat_("/mnt2/x", &before);
	fd = openat_("/mnt2/x", O_RDWR, 0);
	pwrite_(fd, "bbbb", 4, 0);
	close_(fd);
	{
		s64 times[4] = {before.atime, before.atime_ns, before.mtime,
				before.mtime_ns};
		r = utimensat_("/mnt2/x", times);
	}
	stat_("/mnt2/x", &st);
	CHECK(r == 0 && st.mtime == before.mtime && st.mtime_ns == before.mtime_ns &&
	      st.size == before.size, "B rewrote x and put its mtime back", r);
	CHECK(whole_file("/mnt/x", "bbbb", 4),
	      "opening x again reads the rewrite (close-to-open)", 0);

	/* A reader that keeps the file open reads the rewrite once its
	 * attributes are older than actimeo. */
	a = openat_("/mnt/x", O_RDONLY, 0);
	r = pread_(a, buffer, 4, 0);
	CHECK(r == 4 && !memcmp(buffer, "bbbb", 4), "A keeps x open", r);
	stat_("/mnt2/x", &before);
	fd = openat_("/mnt2/x", O_RDWR, 0);
	pwrite_(fd, "cccc", 4, 0);
	close_(fd);
	{
		s64 times[4] = {before.atime, before.atime_ns, before.mtime,
				before.mtime_ns};
		utimensat_("/mnt2/x", times);
	}
	sleep_ms(ACTIMEO + 100);
	r = pread_(a, buffer, 4, 0);
	CHECK(r == 4 && !memcmp(buffer, "cccc", 4), "the open reader reads the rewrite",
	      buffer[0]);
	close_(a);

	/* A clean shared mapping holds no page of the old file next to pages
	 * of the new one once the change is seen. */
	fd = openat_("/mnt2/clean", O_RDWR | O_CREAT | O_TRUNC, 0644);
	fill_file(fd, 0, 'o', MAPPED);
	close_(fd);
	a = openat_("/mnt/clean", O_RDONLY, 0);
	{
		char *p = (char *)mmap_(0, MAPPED, 1, 1, a, 0);
		CHECK((long)p > 0, "A maps clean", (long)p);
		if ((long)p > 0) {
			volatile char seen0 = p[0], seen2 = p[2 * 4096];
			CHECK(seen0 == 'o' && seen2 == 'o', "A has two of its pages", 0);
			fd = openat_("/mnt2/clean", O_RDWR, 0);
			fill_file(fd, 0, 'n', MAPPED);
			close_(fd);
			sleep_ms(ACTIMEO + 100);
			pread_(a, buffer, 1, 4096);
			CHECK(all_of(p, 'n', MAPPED),
			      "the clean mapping is the new file throughout", p[0]);
			munmap_(p, MAPPED);
		}
	}
	close_(a);

	/* A dirty shared mapping reaches the host before the change is taken:
	 * the guest's page wins, the host's others, and neither tears. */
	fd = openat_("/mnt/dirty", O_RDWR | O_CREAT | O_TRUNC, 0644);
	fill_file(fd, 0, 'o', MAPPED);
	{
		char *p = (char *)mmap_(0, MAPPED, 3, 1, fd, 0);
		CHECK((long)p > 0, "A maps dirty", (long)p);
		if ((long)p > 0) {
			memset(p + 4096, 'G', 4096);
			b = openat_("/mnt2/dirty", O_RDWR, 0);
			fill_file(b, 0, 'H', MAPPED);
			close_(b);
			sleep_ms(ACTIMEO + 100);
			pread_(fd, buffer, 1, 0);
			CHECK(all_of(p, 'H', 4096) && all_of(p + 4096, 'G', 4096) &&
			      all_of(p + 2 * 4096, 'H', 2 * 4096),
			      "A's mapping: its own page and the host's others", p[0]);
			munmap_(p, MAPPED);
		}
	}
	close_(fd);
	sleep_ms(ACTIMEO + 100);
	b = openat_("/mnt2/dirty", O_RDONLY, 0);
	{
		static char back[MAPPED];
		r = pread_(b, back, MAPPED, 0);
		CHECK(r == MAPPED && all_of(back, 'H', 4096) &&
		      all_of(back + 4096, 'G', 4096) &&
		      all_of(back + 2 * 4096, 'H', 2 * 4096),
		      "B reads the same file", r);
	}
	close_(b);

	/* Closing a file writes its mapped pages back. */
	fd = openat_("/mnt/closed", O_RDWR | O_CREAT | O_TRUNC, 0644);
	fill_file(fd, 0, 'o', 4096);
	{
		char *p = (char *)mmap_(0, 4096, 3, 1, fd, 0);
		if ((long)p > 0) {
			p[0] = 'Z';
			munmap_(p, 4096);
		}
	}
	close_(fd);
	CHECK(file_holds("/mnt2/closed", "Zooo", 4, 0), "close wrote the mapped page", 0);

	/* A name another writer replaced within actimeo opens as the new file,
	 * whether A opened the old one or only looked it up. */
	fd = openat_("/mnt2/z", O_RDWR | O_CREAT | O_TRUNC, 0644);
	write_(fd, "old!", 4);
	close_(fd);
	fd = openat_("/mnt2/w", O_RDWR | O_CREAT | O_TRUNC, 0644);
	write_(fd, "old!", 4);
	close_(fd);
	CHECK(whole_file("/mnt/z", "old!", 4) && stat_("/mnt/w", &st) == 0,
	      "A holds z and w", 0);
	for (int i = 0; i < 2; i++) {
		fd = openat_("/mnt2/new", O_RDWR | O_CREAT | O_TRUNC, 0644);
		write_(fd, "new!", 4);
		close_(fd);
		rename2_("/mnt2/new", i ? "/mnt2/w" : "/mnt2/z", 0);
	}
	CHECK(whole_file("/mnt/z", "new!", 4),
	      "a replaced file A had open opens as the new one at once", 0);
	CHECK(whole_file("/mnt/w", "new!", 4),
	      "a replaced file A had looked up opens as the new one at once", 0);

	/* A name another writer made shows once its absence is older than
	 * actimeo, and at once once a listing has it. */
	CHECK(stat_("/mnt/born", &st) == -ENOENT, "A finds no born", 0);
	fd = openat_("/mnt2/born", O_RDWR | O_CREAT, 0644);
	close_(fd);
	sleep_ms(ACTIMEO + 100);
	CHECK(stat_("/mnt/born", &st) == 0, "an absence older than actimeo is asked again",
	      0);
	CHECK(stat_("/mnt/listed", &st) == -ENOENT, "A finds no listed", 0);
	fd = openat_("/mnt2/listed", O_RDWR | O_CREAT, 0644);
	close_(fd);
	fd = openat_("/mnt", O_RDONLY | O_DIRECTORY, 0);
	{
		static u8 dents[8192];
		int found = 0;
		long n;
		while ((n = getdents_(fd, dents, sizeof(dents))) > 0)
			for (long at = 0; at < n; at += *(u16 *)(dents + at + 16))
				if (!memcmp(dents + at + 19, "listed", 7))
					found = 1;
		CHECK(found, "A's listing has listed", 0);
	}
	close_(fd);
	CHECK(stat_("/mnt/listed", &st) == 0, "a name a listing has is found at once", 0);

	/* An append goes at the end of the file as the host now has it. */
	fd = openat_("/mnt2/log", O_RDWR | O_CREAT | O_TRUNC, 0644);
	write_(fd, "1", 1);
	close_(fd);
	a = openat_("/mnt/log", O_WRONLY | O_APPEND, 0);
	b = openat_("/mnt2/log", O_WRONLY | O_APPEND, 0);
	write_(b, "2", 1);
	close_(b);
	sleep_ms(ACTIMEO + 100);
	write_(a, "3", 1);
	close_(a);
	sleep_ms(ACTIMEO + 100);
	CHECK(whole_file("/mnt2/log", "123", 3), "appends from both mounts", 0);

	/* The host moves a file's birth time back to an earlier modification
	 * time it is given, as a guest whose clock is behind the host's gives
	 * with the first truncation of a file it has just made: the file stays
	 * the open inode's, so a second open of its name shares the first's
	 * pages. */
	fd = openat_("/mnt/early", O_RDWR | O_CREAT | O_TRUNC, 0644);
	write_(fd, "keep", 4);
	pread_(fd, buffer, 4, 0);
	{
		s64 times[4] = {1000000000, 0, 1000000000, 0};
		r = utimensat_("/mnt/early", times);
	}
	b = openat_("/mnt/early", O_RDWR, 0);
	pwrite_(b, "new!", 4, 0);
	close_(b);
	memset(buffer, 0, 4);
	r = r ? r : pread_(fd, buffer, 4, 0);
	CHECK(r == 4 && !memcmp(buffer, "new!", 4),
	      "an mtime before the birth time keeps the file's inode", r);
	close_(fd);
}

/*
 * The host changes the share under a coherent mount whose names and
 * attributes would last ten minutes: only the host's reports of its changes
 * show them.  The runner waits for "ready", then rewrites hostfile.txt and
 * hostmap.bin, removes gone.txt, adds later.txt and pushed.txt, and writes
 * host-done.
 */
static void phase_push(void)
{
	struct kstat st;
	char buffer[64];
	long r = 0, started;
	int fd, held, mapped;
	char *p;

	CHECK(stat_("/mnt/later.txt", &st) == -ENOENT, "a name the host has not made yet", 0);
	CHECK(stat_("/mnt/pushed.txt", &st) == -ENOENT, "nor this one", 0);
	CHECK(whole_file("/mnt/hostfile.txt", "from-host\n", 10), "the host file is cached",
	      0);
	held = openat_("/mnt/hostfile.txt", O_RDONLY, 0);
	fd = openat_("/mnt/gone.txt", O_WRONLY | O_CREAT, 0644);
	close_(fd);
	CHECK(stat_("/mnt/gone.txt", &st) == 0, "a file the host will remove", 0);
	mapped = openat_("/mnt/hostmap.bin", O_RDONLY, 0);
	p = (char *)mmap_(0, MAPPED, 1, 1, mapped, 0);
	CHECK((long)p > 0 && p[0] == 'o' && p[2 * 4096] == 'o', "a mapped host file",
	      (long)p);
	fd = openat_("/mnt/ready", O_WRONLY | O_CREAT, 0644);
	close_(fd);
	started = now_ms();
	for (int tries = 0; tries < 200; ++tries) {
		r = stat_("/mnt/pushed.txt", &st);
		if (r == 0)
			break;
		sleep_ms(25);
	}
	CHECK(r == 0, "the host's new name shows at once", now_ms() - started);
	for (int tries = 0; tries < 200; ++tries) {
		r = stat_("/mnt/host-done", &st);
		if (r == 0)
			break;
		sleep_ms(25);
	}
	CHECK(r == 0, "the host's change shows up", r);
	r = pread_(held, buffer, sizeof(buffer), 0);
	CHECK(r == 16 && !memcmp(buffer, "changed by host\n", 16),
	      "a reader that kept it open reads the host's rewrite", r);
	close_(held);
	if ((long)p > 0) {
		CHECK(all_of(p, 'n', MAPPED), "the mapping is the host's new file throughout",
		      p[0]);
		munmap_(p, MAPPED);
	}
	close_(mapped);
	CHECK(whole_file("/mnt/later.txt", "late\n", 5), "a file the host added", 0);
	CHECK(whole_file("/mnt/hostfile.txt", "changed by host\n", 16),
	      "a file the host rewrote", 0);
	CHECK(stat_("/mnt/gone.txt", &st) == -ENOENT, "a file the host removed", 0);
	/* Big5 for a two-character name: not UTF-8. A mount without
	 * escape_names shows the host's names as they are, so it is refused. */
	r = openat_("/mnt/\xa4\xa4\xa4\xe5", O_WRONLY | O_CREAT, 0644);
	CHECK(r == -EILSEQ, "a plain mount refuses a name that is not UTF-8", r);
	if (r >= 0)
		close_(r);
}

/* A mount with escape_names keeps such a name. */
static void phase_four(void)
{
	struct kstat st;
	long r;

	r = openat_("/mnt/\xa4\xa4\xa4\xe5", O_WRONLY | O_CREAT, 0644);
	CHECK(r >= 0, "an escaping mount keeps a name that is not UTF-8", r);
	if (r >= 0)
		close_(r);
	CHECK(stat_("/mnt/\xa4\xa4\xa4\xe5", &st) == 0, "and finds it again", 0);
	CHECK(unlink_("/mnt/\xa4\xa4\xa4\xe5") == 0, "and removes it", 0);
}

static int run_tests()
{
	long r;

	mount_("devtmpfs", "/dev", "devtmpfs", 0, 0);
	log_fd = openat_("/dev/kmsg", O_WRONLY, 0);
	put("<5>fstest: start");
	r = mount_("fstest", "/mnt", "darwinfs", 0, "uid=0,gid=0");
	CHECK(r == 0, "mount", r);
	if (r == 0) {
		phase_one();
		removed_files();
		CHECK(umount_("/mnt") == 0, "umount", 0);
		r = mount_("fstest", "/mnt", "darwinfs", 0, 0);
		CHECK(r == 0, "mount again", r);
		if (r == 0) {
			phase_two();
			sync_();
			CHECK(umount_("/mnt") == 0, "umount again", 0);
		}
		CHECK(mount_("fstest", "/mnt", "darwinfs", 0, "actimeo=100") == -22,
		      "actimeo needs coherent", 0);
		mkdir_("/mnt2", 0755);
		r = mount_("fstest", "/mnt", "darwinfs", 0, "coherent,actimeo=300");
		CHECK(r == 0, "mount coherent", r);
		r = r ? r : mount_("fstest", "/mnt2", "darwinfs", 0,
				   "coherent,actimeo=300");
		CHECK(r == 0, "mount coherent twice", r);
		if (r == 0) {
			phase_three();
			CHECK(umount_("/mnt2") == 0 && umount_("/mnt") == 0,
			      "umount both", 0);
		}
		r = mount_("fstest", "/mnt", "darwinfs", 0,
			   "coherent,actimeo=600000");
		CHECK(r == 0, "mount coherent for ten minutes", r);
		if (r == 0) {
			phase_push();
			CHECK(umount_("/mnt") == 0, "umount a third time", 0);
		}
		r = mount_("fstest", "/mnt", "darwinfs", 0, "escape_names");
		CHECK(r == 0, "mount with escape_names", r);
		if (r == 0) {
			phase_four();
			CHECK(umount_("/mnt") == 0, "umount a fourth time", 0);
		}
	}
	{
		char *at = append(line, "<5>fstest: RESULT pass=");
		at = append_number(at, passed);
		at = append(at, " fail=");
		at = append_number(at, failed);
		*at = 0;
		put(line);
	}
	sync_();
	S4(142, 0xfee1dead, 672274793, 0x4321fedc, 0);
	return 0;
}

extern "C" [[noreturn]] void _start()
{
	run_tests();
	for (;;)
		S1(93, 0);
}
