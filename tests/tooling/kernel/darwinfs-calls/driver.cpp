// SPDX-License-Identifier: GPL-2.0-or-later
// Plays the bridge for darwinfs's host calls (test_darwin_darwinfs_calls.py
// builds os-Darwin/darwinfs.c from the series): records each
// darwin_uml_hfs_* call, serves reads and writes from a file in memory whose
// failures the test scripts, and checks what the calls return.
#include <algorithm>
#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include <os.h>
#include "darwin_uml_files.h"

namespace {

int failures = 0;

void check(bool condition, const char *what, int line)
{
	if (!condition) {
		std::fprintf(stderr, "FAIL line %d: %s\n", line, what);
		failures++;
	}
}
#define CHECK(condition) check((condition), #condition, __LINE__)

// The last bridge call: its entry and arguments.
struct Seen {
	std::string entry;
	long handle = 0;
	std::string path;
	std::string other;
	const void *buffer = nullptr;
	unsigned long length = 0;
	std::uint64_t offset = 0;
	const void *record = nullptr;
	unsigned int flags = 0;
	unsigned int mode = 0, uid = 0, gid = 0, rdev = 0;
} seen;

void saw(const char *entry, long handle, const char *path = nullptr,
	 const char *other = nullptr)
{
	seen = Seen{};
	seen.entry = entry;
	seen.handle = handle;
	seen.path = path ? path : "";
	seen.other = other ? other : "";
}

// The file reads and writes reach, and what it does to them: at most `limit`
// bytes a call, and the call that reaches `fail_at` fails with `error`.
std::vector<std::uint8_t> file;
unsigned long limit = ~0UL;
std::uint64_t fail_at = ~0ULL;
long error = 0;
bool writes_nothing = false;
int transfers = 0;

constexpr long kResult = 7;

} // namespace

extern "C" {

int darwin_uml_hfs_mount(const char *tag, uint32_t *flags)
{
	saw("mount", 0, tag);
	seen.flags = *flags;
	*flags = DARWIN_UML_HFS_SHARE_READ_ONLY;
	return kResult;
}

int darwin_uml_hfs_unmount(int share) { saw("unmount", share); return 0; }

int darwin_uml_hfs_statfs(int share, struct darwin_uml_hfs_volume *volume)
{
	saw("statfs", share);
	seen.record = volume;
	return 0;
}

// What getattr answers, and the entries a call reached in order.
int getattr_result = 0;
std::string entries;

int darwin_uml_hfs_getattr(int share, const char *path,
			   struct darwin_uml_hfs_attributes *attributes)
{
	saw("getattr", share, path);
	seen.record = attributes;
	entries += "getattr ";
	return getattr_result;
}

int darwin_uml_hfs_create(int share, const char *path, uint32_t mode,
			  uint32_t uid, uint32_t gid, uint32_t rdev,
			  const void *target, unsigned long target_length,
			  struct darwin_uml_hfs_attributes *attributes)
{
	saw("create", share, path);
	seen.mode = mode;
	seen.uid = uid;
	seen.gid = gid;
	seen.rdev = rdev;
	seen.buffer = target;
	seen.length = target_length;
	seen.record = attributes;
	return 0;
}

int darwin_uml_hfs_setattr(int share, const char *path,
			   const struct darwin_uml_hfs_change *change)
{
	saw("setattr", share, path);
	seen.record = change;
	return 0;
}

int darwin_uml_hfs_unlink(int share, const char *path, int directory)
{
	saw("unlink", share, path);
	seen.flags = static_cast<unsigned int>(directory);
	return 0;
}

int darwin_uml_hfs_link(int share, const char *existing, const char *path)
{
	saw("link", share, existing, path);
	return 0;
}

int darwin_uml_hfs_rename(int share, const char *from, const char *to,
			  unsigned int flags)
{
	saw("rename", share, from, to);
	seen.flags = flags;
	return 0;
}

int darwin_uml_hfs_open(int share, const char *path)
{
	saw("open", share, path);
	return kResult;
}

int darwin_uml_hfs_close(int handle) { saw("close", handle); return 0; }

long darwin_uml_hfs_read(int handle, void *buffer, unsigned long length,
			 uint64_t offset)
{
	transfers++;
	if (offset >= fail_at)
		return error;
	if (offset >= file.size())
		return 0;
	const unsigned long count = std::min({length, limit,
		static_cast<unsigned long>(file.size() - offset)});
	std::memcpy(buffer, file.data() + offset, count);
	(void)handle;
	return static_cast<long>(count);
}

long darwin_uml_hfs_write(int handle, const void *buffer, unsigned long length,
			  uint64_t offset)
{
	transfers++;
	(void)handle;
	if (offset >= fail_at)
		return error;
	if (writes_nothing)
		return 0;
	const unsigned long count = std::min(length, limit);
	if (file.size() < offset + count)
		file.resize(offset + count);
	std::memcpy(file.data() + offset, buffer, count);
	return static_cast<long>(count);
}

int darwin_uml_hfs_truncate(int handle, uint64_t size)
{
	saw("truncate", handle);
	seen.offset = size;
	return 0;
}

int darwin_uml_hfs_sync(int handle) { saw("sync", handle); return 0; }

int darwin_uml_hfs_allocate(int handle, unsigned int mode, uint64_t offset,
			    uint64_t length)
{
	saw("allocate", handle);
	seen.flags = mode;
	seen.offset = offset;
	seen.length = length;
	return 0;
}

int darwin_uml_hfs_map(int handle, void *address, unsigned long length,
		       uint64_t offset, unsigned int flags)
{
	saw("map", handle);
	seen.buffer = address;
	seen.length = length;
	seen.offset = offset;
	seen.flags = flags;
	return 0;
}

int darwin_uml_hfs_resident(int handle, const void *address, unsigned long length,
			    uint64_t offset)
{
	saw("resident", handle);
	seen.buffer = address;
	seen.length = length;
	seen.offset = offset;
	return 1;
}

long darwin_uml_hfs_load(int handle, unsigned long length, uint64_t offset)
{
	saw("load", handle);
	seen.length = length;
	seen.offset = offset;
	return static_cast<long>(length);
}

int darwin_uml_hfs_advise(int handle, unsigned long length, uint64_t offset)
{
	saw("advise", handle);
	seen.length = length;
	seen.offset = offset;
	return 0;
}

int darwin_uml_hfs_fgetattr(int handle,
			    struct darwin_uml_hfs_attributes *attributes)
{
	saw("fgetattr", handle);
	seen.record = attributes;
	return 0;
}

int darwin_uml_hfs_opendir(int share, const char *path)
{
	saw("opendir", share, path);
	return kResult;
}

long darwin_uml_hfs_readdir(int, uint64_t, void *, unsigned long) { return -ENOSYS; }
int darwin_uml_hfs_closedir(int) { return -ENOSYS; }

long darwin_uml_hfs_getxattr(int share, const char *path, const char *name,
			     void *value, unsigned long size)
{
	saw("getxattr", share, path, name);
	seen.buffer = value;
	seen.length = size;
	entries += "getxattr ";
	return kResult;
}

int darwin_uml_hfs_setxattr(int share, const char *path, const char *name,
			    const void *value, unsigned long size,
			    unsigned int flags)
{
	saw("setxattr", share, path, name);
	seen.buffer = value;
	seen.length = size;
	seen.flags = flags;
	return 0;
}

long darwin_uml_hfs_listxattr(int share, const char *path, char *list,
			      unsigned long size)
{
	saw("listxattr", share, path);
	seen.buffer = list;
	seen.length = size;
	return kResult;
}

int darwin_uml_hfs_removexattr(int share, const char *path, const char *name)
{
	saw("removexattr", share, path, name);
	return 0;
}

} // extern "C"

namespace {

long make(struct os_darwinfs_call call)
{
	return os_darwinfs_call_run(&call.call);
}

void dispatch()
{
	char buffer[16];
	unsigned char record[96];
	struct os_darwinfs_call call{};

	call.op = OS_DARWINFS_MOUNT;
	call.path = "data";
	call.flags = DARWIN_UML_HFS_MOUNT_ESCAPE_NAMES;
	CHECK(os_darwinfs_call_run(&call.call) == kResult);
	CHECK(seen.entry == "mount" && seen.path == "data" &&
	      seen.flags == DARWIN_UML_HFS_MOUNT_ESCAPE_NAMES);
	CHECK(call.flags == DARWIN_UML_HFS_SHARE_READ_ONLY);

	CHECK(make({.op = OS_DARWINFS_UNMOUNT, .handle = 3}) == 0);
	CHECK(seen.entry == "unmount" && seen.handle == 3);
	CHECK(make({.op = OS_DARWINFS_STATFS, .handle = 3, .record = record}) == 0);
	CHECK(seen.entry == "statfs" && seen.record == record);
	CHECK(make({.op = OS_DARWINFS_GETATTR, .handle = 3, .path = "a/b",
		    .record = record}) == 0);
	CHECK(seen.entry == "getattr" && seen.path == "a/b" && seen.record == record);
	// A lookup reads the attribute it names only of a file that is there.
	entries.clear();
	call = {};
	call.op = OS_DARWINFS_LOOKUP;
	call.handle = 3;
	call.path = "a/b";
	call.other = "security.selinux";
	call.buffer = buffer;
	call.length = sizeof(buffer);
	call.record = record;
	CHECK(os_darwinfs_call_run(&call.call) == 0 && call.error == kResult);
	CHECK(entries == "getattr getxattr " && seen.path == "a/b" &&
	      seen.other == "security.selinux" && seen.buffer == buffer &&
	      seen.length == sizeof(buffer));
	entries.clear();
	call.buffer = nullptr;
	call.length = 0;
	CHECK(os_darwinfs_call_run(&call.call) == 0 && call.error == 0);
	CHECK(entries == "getattr ");
	entries.clear();
	getattr_result = -ENOENT;
	call.buffer = buffer;
	call.length = sizeof(buffer);
	CHECK(os_darwinfs_call_run(&call.call) == -ENOENT && call.error == 0);
	CHECK(entries == "getattr ");
	getattr_result = 0;

	CHECK(make({.op = OS_DARWINFS_CREATE, .handle = 3, .path = "l",
		    .buffer = buffer, .length = 5, .record = record,
		    .mode = 0120777, .uid = 1, .gid = 2, .rdev = 9}) == 0);
	CHECK(seen.entry == "create" && seen.path == "l" && seen.mode == 0120777 &&
	      seen.uid == 1 && seen.gid == 2 && seen.rdev == 9 &&
	      seen.buffer == buffer && seen.length == 5 && seen.record == record);
	CHECK(make({.op = OS_DARWINFS_SETATTR, .handle = 3, .path = "f",
		    .record = record}) == 0);
	CHECK(seen.entry == "setattr" && seen.path == "f" && seen.record == record);
	CHECK(make({.op = OS_DARWINFS_UNLINK, .handle = 3, .path = "d",
		    .flags = 1}) == 0);
	CHECK(seen.entry == "unlink" && seen.path == "d" && seen.flags == 1);
	CHECK(make({.op = OS_DARWINFS_LINK, .handle = 3, .path = "f",
		    .other = "g"}) == 0);
	CHECK(seen.entry == "link" && seen.path == "f" && seen.other == "g");
	CHECK(make({.op = OS_DARWINFS_RENAME, .handle = 3, .path = "f",
		    .other = "g", .flags = DARWIN_UML_HFS_RENAME_EXCHANGE}) == 0);
	CHECK(seen.entry == "rename" && seen.path == "f" && seen.other == "g" &&
	      seen.flags == DARWIN_UML_HFS_RENAME_EXCHANGE);
	CHECK(make({.op = OS_DARWINFS_OPEN, .handle = 3, .path = "f"}) == kResult);
	CHECK(seen.entry == "open" && seen.path == "f");
	CHECK(make({.op = OS_DARWINFS_CLOSE, .handle = 11}) == 0);
	CHECK(seen.entry == "close" && seen.handle == 11);
	CHECK(make({.op = OS_DARWINFS_TRUNCATE, .handle = 11,
		    .offset = 1ULL << 40}) == 0);
	CHECK(seen.entry == "truncate" && seen.offset == 1ULL << 40);
	CHECK(make({.op = OS_DARWINFS_FGETATTR, .handle = 11,
		    .record = record}) == 0);
	CHECK(seen.entry == "fgetattr" && seen.handle == 11 &&
	      seen.record == record);
	CHECK(make({.op = OS_DARWINFS_SYNC, .handle = 11}) == 0);
	CHECK(seen.entry == "sync" && seen.handle == 11);
	CHECK(make({.op = OS_DARWINFS_ALLOCATE, .handle = 11, .length = 4096,
		    .offset = 8192,
		    .flags = DARWIN_UML_HFS_ALLOCATE_KEEP_SIZE}) == 0);
	CHECK(seen.entry == "allocate" && seen.offset == 8192 &&
	      seen.length == 4096 && seen.flags == DARWIN_UML_HFS_ALLOCATE_KEEP_SIZE);
	CHECK(make({.op = OS_DARWINFS_LOAD, .handle = 11, .length = 65536,
		    .offset = 131072}) == 65536);
	CHECK(seen.entry == "load" && seen.handle == 11 && seen.offset == 131072);
	CHECK(make({.op = OS_DARWINFS_ADVISE, .handle = 11, .length = 65536,
		    .offset = 1ULL << 33}) == 0);
	CHECK(seen.entry == "advise" && seen.offset == 1ULL << 33 &&
	      seen.length == 65536);
	CHECK(os_darwinfs_map(11, buffer, 16384, 1 << 20, false) == 0);
	CHECK(seen.entry == "map" && seen.handle == 11 && seen.buffer == buffer &&
	      seen.length == 16384 && seen.offset == 1 << 20 && seen.flags == 0);
	CHECK(os_darwinfs_map(-1, buffer, 16384, 0, true) == 0);
	CHECK(seen.handle == -1 && seen.flags == DARWIN_UML_HFS_MAP_KEEP);
	CHECK(os_darwinfs_resident(11, buffer, 65536, 1 << 16) == 1);
	CHECK(seen.entry == "resident" && seen.length == 65536);
	CHECK(make({.op = OS_DARWINFS_OPENDIR, .handle = 3, .path = ""}) == kResult);
	CHECK(seen.entry == "opendir" && seen.path.empty());
	CHECK(make({.op = OS_DARWINFS_GETXATTR, .handle = 3, .path = "f",
		    .other = "security.selinux", .buffer = buffer,
		    .length = sizeof(buffer)}) == kResult);
	CHECK(seen.entry == "getxattr" && seen.other == "security.selinux" &&
	      seen.buffer == buffer && seen.length == sizeof(buffer));
	CHECK(make({.op = OS_DARWINFS_SETXATTR, .handle = 3, .path = "f",
		    .other = "user.k", .buffer = buffer, .length = 1,
		    .flags = DARWIN_UML_HFS_XATTR_CREATE}) == 0);
	CHECK(seen.entry == "setxattr" && seen.other == "user.k" &&
	      seen.buffer == buffer && seen.length == 1 &&
	      seen.flags == DARWIN_UML_HFS_XATTR_CREATE);
	CHECK(make({.op = OS_DARWINFS_LISTXATTR, .handle = 3, .path = "f",
		    .buffer = buffer, .length = 0}) == kResult);
	CHECK(seen.entry == "listxattr" && seen.length == 0);
	CHECK(make({.op = OS_DARWINFS_REMOVEXATTR, .handle = 3, .path = "f",
		    .other = "user.k"}) == 0);
	CHECK(seen.entry == "removexattr" && seen.other == "user.k");
	CHECK(make({.op = static_cast<enum os_darwinfs_op>(1000)}) == -EINVAL);
}

void reset_file(std::size_t size)
{
	file.assign(size, 0);
	for (std::size_t i = 0; i < size; i++)
		file[i] = static_cast<std::uint8_t>(i * 7 + 3);
	limit = ~0UL;
	fail_at = ~0ULL;
	error = 0;
	writes_nothing = false;
	transfers = 0;
}

long transfer(enum os_darwinfs_op op, std::vector<std::vector<std::uint8_t>> &buffers,
	      std::uint64_t offset, long &stopped)
{
	std::vector<struct os_iovec> vector;
	for (auto &buffer : buffers)
		vector.push_back({buffer.data(), buffer.size()});
	struct os_darwinfs_call call{};
	call.op = op;
	call.handle = 5;
	call.buffer = vector.data();
	call.length = vector.size();
	call.offset = offset;
	call.error = 12345;
	const long result = os_darwinfs_call_run(&call.call);
	stopped = call.error;
	return result;
}

void reads()
{
	long stopped = 0;
	std::vector<std::vector<std::uint8_t>> buffers(3, std::vector<std::uint8_t>(4096));

	// The vector's buffers follow one another in the file.
	reset_file(20000);
	CHECK(transfer(OS_DARWINFS_READ, buffers, 100, stopped) == 12288 && stopped == 0);
	CHECK(std::memcmp(buffers[1].data(), file.data() + 4196, 4096) == 0);
	CHECK(transfers == 3);

	// A short read is the end of the file: nothing more is read.
	reset_file(10000);
	CHECK(transfer(OS_DARWINFS_READ, buffers, 0, stopped) == 10000 && stopped == 0);
	CHECK(std::memcmp(buffers[2].data(), file.data() + 8192, 1808) == 0);
	CHECK(transfers == 3);
	CHECK(transfer(OS_DARWINFS_READ, buffers, 20000, stopped) == 0 && stopped == 0);

	// An error stops the read and is reported beside the bytes before it.
	reset_file(20000);
	fail_at = 4096;
	error = -EIO;
	CHECK(transfer(OS_DARWINFS_READ, buffers, 0, stopped) == 4096 && stopped == -EIO);
	CHECK(transfer(OS_DARWINFS_READ, buffers, 8192, stopped) == 0 && stopped == -EIO);
}

void writes()
{
	long stopped = 0;
	std::vector<std::vector<std::uint8_t>> buffers(2, std::vector<std::uint8_t>(5000));
	for (std::size_t i = 0; i < 5000; i++) {
		buffers[0][i] = static_cast<std::uint8_t>(i);
		buffers[1][i] = static_cast<std::uint8_t>(i * 3);
	}

	// A short write goes on from where it stopped.
	reset_file(0);
	limit = 1500;
	CHECK(transfer(OS_DARWINFS_WRITE, buffers, 10, stopped) == 10000 && stopped == 0);
	CHECK(file.size() == 10010 &&
	      std::memcmp(file.data() + 10, buffers[0].data(), 5000) == 0 &&
	      std::memcmp(file.data() + 5010, buffers[1].data(), 5000) == 0);

	// Then the error that stopped it is reported beside the bytes before it.
	reset_file(0);
	limit = 3000;
	fail_at = 6000;
	error = -ENOSPC;
	CHECK(transfer(OS_DARWINFS_WRITE, buffers, 0, stopped) == 8000 &&
	      stopped == -ENOSPC);
	CHECK(file.size() == 8000);

	// A write the host takes none of is an I/O error.
	reset_file(0);
	writes_nothing = true;
	CHECK(transfer(OS_DARWINFS_WRITE, buffers, 0, stopped) == 0 && stopped == -EIO);
}

} // namespace

int main()
{
	dispatch();
	reads();
	writes();
	if (failures)
		std::fprintf(stderr, "%d failures\n", failures);
	return failures ? 1 : 0;
}
