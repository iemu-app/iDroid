// SPDX-License-Identifier: GPL-2.0-or-later
//
// The host side of guest host directories, driven over a scratch directory
// the way the guest kernel drives it: guest metadata in extended attributes,
// special files as plain host files, and paths that cannot leave the share.

#include "host_directories.hpp"
#include "require.hpp"

#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

#include <array>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <string>
#include <string_view>
#include <vector>

namespace {

using uml::files::HostDirectories;
using uml::testing::require;

constexpr int enoent = 2;
constexpr int eexist = 17;
constexpr int erofs = 30;
constexpr int eloop = 40;
constexpr int enodata = 61;
constexpr int eilseq = 84;

struct Scratch final {
	std::filesystem::path path;
	Scratch()
	{
		std::string pattern = (std::filesystem::temp_directory_path() /
				       "uml-host-directories-XXXXXX").string();
		require(::mkdtemp(pattern.data()) != nullptr, "mkdtemp");
		path = pattern;
	}
	~Scratch()
	{
		std::error_code ignored;
		std::filesystem::remove_all(path, ignored);
	}
};

void pathsStayInsideTheShare()
{
	using uml::files::valid_guest_path;
	require(valid_guest_path("") && valid_guest_path("a") &&
			valid_guest_path("a/b.c/d"), "ordinary paths");
	for (const std::string_view bad : {"/a", "a/", "a//b", "..", "a/../b",
					   "./a", "a/."})
		require(!valid_guest_path(bad), "a path that could leave the share");
}

void metadataRoundTrips()
{
	const uml::files::GuestMetadata metadata{
		.mode = S_IFCHR | 0620, .uid = 1000, .gid = 1023, .rdev = 0x0103};
	const auto bytes = uml::files::encode_metadata(metadata);
	uml::files::GuestMetadata back;
	require(uml::files::decode_metadata(bytes.data(), bytes.size(), back) &&
			back.mode == metadata.mode && back.uid == 1000 &&
			back.gid == 1023 && back.rdev == 0x0103, "round trip");
	auto wrong = bytes;
	wrong[0] = 9;
	require(!uml::files::decode_metadata(wrong.data(), wrong.size(), back),
		"an unknown version is refused");
}

void filesKeepGuestMetadata()
{
	Scratch scratch;
	HostDirectories directories;
	std::string reason;
	require(directories.add_share("data", scratch.path, false, reason, true) == 0,
		"share");
	std::uint32_t flags = 1;
	const int share = directories.mount("data", flags);
	require(share > 0 && flags == 0, "mount by tag");
	require(directories.mount("other", flags) == -enoent, "an unknown tag");

	darwin_uml_hfs_attributes root{};
	require(directories.getattr(share, "", root) == 0 && S_ISDIR(root.mode) &&
			(root.flags & DARWIN_UML_HFS_GUEST_METADATA) == 0,
		"the root has no guest metadata yet");

	darwin_uml_hfs_attributes file{};
	require(directories.create(share, "file", S_IFREG | 0640, 1000, 1001, 0,
				   nullptr, 0, file) == 0, "create");
	require(file.mode == (S_IFREG | 0640) && file.uid == 1000 &&
			file.gid == 1001 && (file.flags & DARWIN_UML_HFS_GUEST_METADATA),
		"the guest's metadata");
	struct stat host {};
	require(::stat((scratch.path / "file").c_str(), &host) == 0 &&
			(host.st_mode & 0777) == 0600, "a private host file");
	require(directories.create(share, "file", S_IFREG | 0640, 0, 0, 0, nullptr,
				   0, file) == -eexist, "create refuses an existing file");

	const int handle = directories.open(share, "file");
	require(handle > 0, "open");
	constexpr std::string_view text{"hello, host"};
	require(directories.write(handle, text.data(), text.size(), 4) ==
			static_cast<long>(text.size()), "write");
	std::array<char, 32> buffer{};
	require(directories.read(handle, buffer.data(), buffer.size(), 0) ==
			static_cast<long>(text.size() + 4), "read to the end");
	require(std::memcmp(buffer.data() + 4, text.data(), text.size()) == 0,
		"the bytes");
	require(directories.truncate(handle, 2) == 0 && directories.sync(handle) == 0,
		"truncate and sync");

	darwin_uml_hfs_change change{};
	change.valid = DARWIN_UML_HFS_CHANGE_MODE | DARWIN_UML_HFS_CHANGE_UID |
		DARWIN_UML_HFS_CHANGE_MTIME;
	change.mode = 0600;
	change.uid = 2000;
	change.mtime_sec = 1000000000;
	require(directories.change(share, "file", change) == 0, "change");
	require(directories.getattr(share, "file", file) == 0 &&
			file.mode == (S_IFREG | 0600) && file.uid == 2000 &&
			file.gid == 1001 && file.size == 2 &&
			file.mtime_sec == 1000000000, "the change is kept");

	constexpr std::string_view target{"../elsewhere/target"};
	darwin_uml_hfs_attributes link{};
	require(directories.create(share, "link", S_IFLNK | 0777, 0, 0, 0,
				   target.data(), target.size(), link) == 0 &&
			S_ISLNK(link.mode) && link.size == target.size(),
		"a symbolic link is a file holding its target");
	struct stat host_link {};
	require(::lstat((scratch.path / "link").c_str(), &host_link) == 0 &&
			S_ISREG(host_link.st_mode), "never a host symbolic link");

	darwin_uml_hfs_attributes device{};
	require(directories.create(share, "null", S_IFCHR | 0666, 0, 0, 0x0103,
				   nullptr, 0, device) == 0 &&
			S_ISCHR(device.mode) && device.rdev == 0x0103,
		"a device keeps its number");
	darwin_uml_hfs_attributes directory{};
	require(directories.create(share, "dir", S_IFDIR | 0771, 1000, 1000, 0,
				   nullptr, 0, directory) == 0 &&
			S_ISDIR(directory.mode) && directory.nlink == 1, "mkdir");
	require(directories.create(share, "dir/inner", S_IFREG | 0644, 0, 0, 0,
				   nullptr, 0, file) == 0, "create inside");

	require(directories.link(share, "dir/inner", "hard") == 0, "hard link");
	darwin_uml_hfs_attributes inner{};
	darwin_uml_hfs_attributes hard{};
	require(directories.getattr(share, "dir/inner", inner) == 0 &&
			directories.getattr(share, "hard", hard) == 0 &&
			inner.inode == hard.inode && hard.nlink == 2,
		"one file, two names");
	require(directories.rename(share, "hard", "file",
				   DARWIN_UML_HFS_RENAME_NOREPLACE) == -eexist,
		"RENAME_NOREPLACE");
	require(directories.rename(share, "hard", "link",
				   DARWIN_UML_HFS_RENAME_EXCHANGE) == 0, "RENAME_EXCHANGE");
	require(directories.getattr(share, "hard", link) == 0 && S_ISLNK(link.mode),
		"the names were exchanged");

	const int listing = directories.opendir(share, "");
	require(listing > 0, "opendir");
	std::vector<std::uint8_t> records(4096);
	const long packed = directories.readdir(listing, 0, records.data(),
						records.size());
	require(packed > 0, "readdir");
	std::vector<std::string> names;
	bool directory_typed = false;
	for (long at = 0; at < packed;) {
		darwin_uml_hfs_dirent entry{};
		std::memcpy(&entry, records.data() + at, sizeof(entry));
		const std::string name{reinterpret_cast<const char *>(
			records.data() + at + sizeof(entry)), entry.name_length};
		if (name == "dir")
			directory_typed = entry.type == 4;
		names.push_back(name);
		at += entry.length;
	}
	require(names.size() == 5 && directory_typed, "the entries");
	require(directories.readdir(listing, 5, records.data(), records.size()) == 0,
		"the end of the directory");
	require(directories.closedir(listing) == 0, "closedir");

	constexpr std::string_view label{"u:object_r:app_data_file:s0"};
	require(directories.setxattr(share, "file", "security.selinux", label.data(),
				     label.size(), DARWIN_UML_HFS_XATTR_CREATE) == 0,
		"setxattr");
	require(directories.getxattr(share, "file", "security.selinux", nullptr, 0) ==
			static_cast<long>(label.size()), "the size");
	std::array<char, 64> value{};
	require(directories.getxattr(share, "file", "security.selinux", value.data(),
				     value.size()) == static_cast<long>(label.size()) &&
			std::string_view(value.data(), label.size()) == label, "getxattr");
	std::array<char, 256> list{};
	const long listed = directories.listxattr(share, "file", list.data(), list.size());
	require(listed == static_cast<long>(std::strlen("security.selinux") + 1) &&
			std::string_view(list.data()) == "security.selinux",
		"listxattr shows only the guest's attributes");
	require(directories.removexattr(share, "file", "security.selinux") == 0 &&
			directories.getxattr(share, "file", "security.selinux",
					     nullptr, 0) == -enodata, "removexattr");

	require(::symlink("/etc", (scratch.path / "escape").c_str()) == 0,
		"a host symbolic link");
	require(directories.getattr(share, "escape/passwd", file) == -eloop,
		"a host symbolic link is never followed");
	require(directories.getattr(share, "../x", file) == -enoent,
		"a path out of the share");

	require(directories.close(handle) == 0, "close");
	require(directories.unlink(share, "dir", true) < 0, "a full directory stays");
	require(directories.unlink(share, "dir/inner", false) == 0 &&
			directories.unlink(share, "dir", true) == 0, "unlink and rmdir");
	require(directories.open_handles() == 0, "every handle closed");
}

void pathsLongerThanTheHostTakesStillResolve()
{
	Scratch scratch;
	HostDirectories directories;
	std::string reason;
	require(directories.add_share("data", scratch.path, false, reason, true) == 0,
		"share");
	std::uint32_t flags = 0;
	const int share = directories.mount("data", flags);
	require(share > 0, "mount");
	/* 25 levels of 100-byte names: a guest path of about 2.5 KiB, past
	 * Darwin's 1024-byte path argument and within Linux's 4096. */
	std::string path;
	darwin_uml_hfs_attributes attributes{};
	for (int level = 0; level < 25; ++level) {
		path += (path.empty() ? "" : "/") + std::string(99, 'd') +
			static_cast<char>('a' + level % 26);
		require(directories.create(share, path, S_IFDIR | 0755, 0, 0, 0,
					   nullptr, 0, attributes) == 0, "a deep directory");
	}
	const std::string file = path + "/file";
	require(file.size() > 2000, "the path is long");
	require(directories.create(share, file, S_IFREG | 0600, 0, 0, 0, nullptr,
				   0, attributes) == 0, "a file at the bottom");
	require(directories.getattr(share, file, attributes) == 0 &&
			S_ISREG(attributes.mode), "its attributes");
	const int handle = directories.open(share, file);
	require(handle > 0 && directories.write(handle, "x", 1, 0) == 1 &&
			directories.close(handle) == 0, "open and write");
	require(directories.rename(share, file, path + "/moved", 0) == 0 &&
			directories.unlink(share, path + "/moved", false) == 0,
		"rename and unlink");
	require(directories.getattr(share, file, attributes) == -enoent, "gone");
}

void namesThatAreNotUtf8KeepTheirBytes()
{
	using uml::files::guest_form;
	using uml::files::host_form;
	/* UTF-8 and ASCII names are the host's names. */
	for (const std::string_view same : {"plain", "相片/DCIM", "é-e\xcc\x81"})
		require(host_form(same) == same, "a UTF-8 name is kept");
	/* Big5 for "中文": not UTF-8, escaped byte by byte. */
	const std::string big5{"\xa4\xa4\xa4\xe5.txt"};
	const std::string escaped = host_form(big5);
	require(escaped == "\xef\x9e\xa4\xef\x9e\xa4\xef\x9e\xa4\xef\x9f\xa5.txt",
		"each stray byte is U+F700 plus the byte");
	require(guest_form(escaped) == big5, "and comes back");
	/* A character already in the escape range is escaped too, so the two
	 * never meet on the host. */
	const std::string inside{"a\xef\x9e\xa0z"};
	require(host_form(inside) != inside && guest_form(host_form(inside)) == inside,
		"the escape range round-trips");
	require(host_form("\xe4\xb8") == "\xef\x9f\xa4\xef\x9e\xb8",
		"a cut sequence is stray bytes");

	Scratch scratch;
	HostDirectories directories;
	std::string reason;
	require(directories.add_share("data", scratch.path, false, reason, true) == 0,
		"share");
	/* A mount that does not ask for escaping shows the host's names as
	 * they are, and APFS refuses one that is not UTF-8. */
	std::uint32_t flags = 0;
	const int plain = directories.mount("data", flags);
	darwin_uml_hfs_attributes attributes{};
	require(directories.create(plain, big5, S_IFREG | 0600, 0, 0, 0, nullptr, 0,
				   attributes) == -eilseq, "a plain mount refuses it");
	flags = DARWIN_UML_HFS_MOUNT_ESCAPE_NAMES;
	const int share = directories.mount("data", flags);
	require(share > 0 && share != plain && flags == 0,
		"each mount has its own identifier");
	require(directories.create(share, big5, S_IFREG | 0600, 0, 0, 0, nullptr, 0,
				   attributes) == 0, "a Big5 name is created");
	require(std::filesystem::exists(scratch.path / escaped),
		"under its UTF-8 host form");
	require(directories.getattr(share, big5, attributes) == 0, "and found");
	const int listing = directories.opendir(share, "");
	require(listing > 0, "opendir");
	std::array<std::uint8_t, 512> buffer{};
	const long used = directories.readdir(listing, 0, buffer.data(), buffer.size());
	require(used > 0, "readdir");
	darwin_uml_hfs_dirent entry{};
	std::memcpy(&entry, buffer.data(), sizeof(entry));
	const std::string listed{reinterpret_cast<const char *>(buffer.data()) +
				 sizeof(entry), entry.name_length};
	require(listed == big5, "the guest reads its own bytes back");
	require(directories.closedir(listing) == 0, "closedir");
	require(directories.getattr(plain, escaped, attributes) == 0,
		"the plain mount sees the escaped name as it is");
	require(directories.unmount(share) == 0 && directories.unmount(share) == -22,
		"unmount once");
}

void readOnlySharesRefuseChanges()
{
	Scratch scratch;
	HostDirectories directories;
	std::string reason;
	require(directories.add_share("media", scratch.path, true, reason, true) == 0,
		"share");
	std::uint32_t flags = 0;
	const int share = directories.mount("media", flags);
	require(flags == DARWIN_UML_HFS_SHARE_READ_ONLY, "a read-only share");
	darwin_uml_hfs_attributes attributes{};
	require(directories.create(share, "file", S_IFREG | 0644, 0, 0, 0, nullptr,
				   0, attributes) == -erofs, "EROFS");
}

/* Each file the guest opens on a share holds a host descriptor, so mounting
 * one raises the process's ceiling past an application's small default. */
void mountingRaisesTheDescriptorCeiling()
{
	rlimit saved{};
	require(::getrlimit(RLIMIT_NOFILE, &saved) == 0, "getrlimit");
	const rlim_t low = 64;
	if (saved.rlim_max <= low)
		return;
	rlimit lowered = saved;
	lowered.rlim_cur = low;
	require(::setrlimit(RLIMIT_NOFILE, &lowered) == 0, "lower the ceiling");
	Scratch scratch;
	HostDirectories directories;
	std::string reason;
	require(directories.add_share("data", scratch.path, false, reason, true) == 0,
		"share");
	std::uint32_t flags = 0;
	require(directories.mount("data", flags) > 0, "mount");
	rlimit raised{};
	require(::getrlimit(RLIMIT_NOFILE, &raised) == 0, "getrlimit");
	(void)::setrlimit(RLIMIT_NOFILE, &saved);
	require(raised.rlim_cur > low, "the mount raised the ceiling");
}

} // namespace

int main()
{
	pathsStayInsideTheShare();
	metadataRoundTrips();
	filesKeepGuestMetadata();
	pathsLongerThanTheHostTakesStillResolve();
	namesThatAreNotUtf8KeepTheirBytes();
	readOnlySharesRefuseChanges();
	mountingRaisesTheDescriptorCeiling();
	return 0;
}
