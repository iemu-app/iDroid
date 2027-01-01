// SPDX-License-Identifier: GPL-2.0-or-later
//
// The host side of guest host directories, driven over a scratch directory
// the way the guest kernel drives it: guest metadata in extended attributes,
// special files as plain host files, guest names kept apart on either kind
// of volume, and paths that cannot leave the share.

#include "host_directories.hpp"
#include "require.hpp"
#include "scratch_directory.hpp"

#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif
#include <mach/mach.h>
#include <poll.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <optional>
#include <set>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

namespace {

using uml::files::guest_form;
using uml::files::host_form;
using uml::files::HostDirectories;
using uml::files::NameForm;
using uml::testing::require;

constexpr int enoent = 2;
constexpr int eexist = 17;
constexpr int erofs = 30;
constexpr int eloop = 40;
constexpr int enodata = 61;
constexpr int eilseq = 84;

struct Scratch final {
	uml::testing::ScratchSubdirectory directory;
	const std::filesystem::path &path;
	explicit Scratch(const std::filesystem::path &parent =
				 uml::testing::scratch_directory())
		: directory{"host-directories-XXXXXX", parent},
		  path{directory.path()}
	{
	}
};

/* Whether `directory`'s volume tells names apart by case: 1, 0, or -1 when
 * it does not say. */
[[nodiscard]] long caseSensitivity(const std::filesystem::path &directory)
{
	return ::pathconf(directory.c_str(), _PC_CASE_SENSITIVE);
}

/* A parent for scratch shares on a volume that does (or does not) tell
 * names apart by case: the build tree's scratch directory or the host's
 * temporary directory, whichever is that kind. A macOS startup volume is
 * case-insensitive, and a build tree may be on either kind. */
[[nodiscard]] std::optional<std::filesystem::path> scratchParent(
	bool case_sensitive)
{
	std::error_code error;
	for (const auto &candidate : {uml::testing::scratch_directory(),
				      std::filesystem::temp_directory_path(error)}) {
		if (candidate.empty())
			continue;
		if (caseSensitivity(candidate) == (case_sensitive ? 1 : 0))
			return candidate;
	}
	std::fprintf(stderr, "skipped: no %s volume for scratch shares\n",
		     case_sensitive ? "case-sensitive" : "case-insensitive");
	return std::nullopt;
}

/* Every name a directory lists, read the way the guest kernel reads it, a
 * buffer at a time, in order. */
[[nodiscard]] std::vector<std::string> listing(HostDirectories &directories,
					       int share, std::string_view path)
{
	const int handle = directories.opendir(share, path);
	require(handle > 0, "opendir");
	std::vector<std::string> names;
	std::vector<std::uint8_t> records(1024);
	std::uint64_t position = 0;
	for (;;) {
		const long packed = directories.readdir(handle, position,
							records.data(),
							records.size());
		require(packed >= 0, "readdir");
		if (packed == 0)
			break;
		for (long at = 0; at < packed;) {
			darwin_uml_hfs_dirent entry{};
			std::memcpy(&entry, records.data() + at, sizeof(entry));
			names.emplace_back(reinterpret_cast<const char *>(
				records.data() + at + sizeof(entry)),
				entry.name_length);
			position = entry.next;
			at += entry.length;
		}
	}
	require(directories.closedir(handle) == 0, "closedir");
	std::sort(names.begin(), names.end());
	return names;
}

[[nodiscard]] int mountShare(HostDirectories &directories,
			     std::string_view tag, bool escape)
{
	std::uint32_t flags = escape ? DARWIN_UML_HFS_MOUNT_ESCAPE_NAMES : 0;
	const int share = directories.mount(tag, flags);
	require(share > 0, "mount");
	return share;
}

[[nodiscard]] bool create(HostDirectories &directories, int share,
			  std::string_view path, darwin_uml_hfs_attributes &out,
			  std::uint32_t mode = S_IFREG | 0600)
{
	return directories.create(share, path, mode, 0, 0, 0, nullptr, 0, out) == 0;
}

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
	require(directories.add_share("data", scratch.path, false, reason) == 0,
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
	require(directories.add_share("data", scratch.path, false, reason) == 0,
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

/* A guest name at Linux's limit of 255 bytes, every byte escaped: its host
 * name is 765 bytes, and 255 UTF-16 code units, which APFS takes. */
const std::string longest(255, '\xff');
const std::string longest_other(255, '\xfe');

/* Creating, finding, listing, renaming, linking and removing a name at the
 * limit, on an escaping mount. */
void longestNamesWork(HostDirectories &directories, int share,
		      const std::filesystem::path &root, NameForm form)
{
	darwin_uml_hfs_attributes attributes{};
	require(host_form(longest, form).size() == 765, "every byte escaped");
	require(create(directories, share, longest, attributes), "create");
	require(std::filesystem::exists(root / host_form(longest, form)),
		"under its host form");
	require(directories.getattr(share, longest, attributes) == 0, "getattr");
	const auto names = listing(directories, share, "");
	require(std::count(names.begin(), names.end(), longest) == 1,
		"readdir gives the guest's bytes back");
	require(directories.rename(share, longest, longest_other, 0) == 0 &&
			directories.getattr(share, longest, attributes) == -enoent &&
			directories.getattr(share, longest_other, attributes) == 0,
		"rename");
	require(directories.link(share, longest_other, longest) == 0 &&
			directories.getattr(share, longest, attributes) == 0 &&
			attributes.nlink == 2, "link");
	require(directories.unlink(share, longest, false) == 0 &&
			directories.unlink(share, longest_other, false) == 0,
		"unlink");
}

void namesThatAreNotUtf8KeepTheirBytes()
{
	/* UTF-8 and ASCII names are the host's names. */
	for (const std::string_view same : {"plain", "Makefile", "相片/DCIM",
					    "é-e\xcc\x81", "\xef\x9d\x8d"})
		require(host_form(same, NameForm::utf8) == same &&
				guest_form(same, NameForm::utf8) == same,
			"a UTF-8 name is kept");
	/* Big5 for "中文": not UTF-8, escaped byte by byte. */
	const std::string big5{"\xa4\xa4\xa4\xe5.txt"};
	const std::string escaped = host_form(big5, NameForm::utf8);
	require(escaped == "\xef\x9e\xa4\xef\x9e\xa4\xef\x9e\xa4\xef\x9f\xa5.txt",
		"each stray byte is U+F700 plus the byte");
	require(guest_form(escaped, NameForm::utf8) == big5, "and comes back");
	/* A character already in the escape range is escaped too, so the two
	 * never meet on the host. */
	const std::string inside{"a\xef\x9e\xa0z"};
	require(host_form(inside, NameForm::utf8) != inside &&
			guest_form(host_form(inside, NameForm::utf8),
				   NameForm::utf8) == inside,
		"the escape range round-trips");
	require(host_form("\xe4\xb8", NameForm::utf8) == "\xef\x9f\xa4\xef\x9e\xb8",
		"a cut sequence is stray bytes");
	require(host_form(big5, NameForm::as_is) == big5 &&
			guest_form(escaped, NameForm::as_is) == escaped,
		"a plain mount changes nothing");

	/* On a case-sensitive volume an escaping mount uses this form. */
	const auto parent = scratchParent(true);
	if (!parent)
		return;
	Scratch scratch{*parent};
	HostDirectories directories;
	std::string reason;
	require(directories.add_share("data", scratch.path, false, reason) == 0,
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
	require(create(directories, share, "Makefile", attributes) &&
			create(directories, share, "makefile", attributes),
		"names that differ only in case");
	require(std::filesystem::exists(scratch.path / "Makefile") &&
			!std::filesystem::exists(scratch.path /
				host_form("Makefile", NameForm::caseless)),
		"a capital letter stays itself");
	require(listing(directories, share, "") ==
			std::vector<std::string>{"Makefile", "makefile", big5},
		"the guest reads its own bytes back");
	require(directories.getattr(plain, escaped, attributes) == 0,
		"the plain mount sees the escaped name as it is");
	longestNamesWork(directories, share, scratch.path, NameForm::utf8);
	require(directories.unmount(share) == 0 && directories.unmount(share) == -22,
		"unmount once");
}

void caselessNamesMapOneToOne()
{
	constexpr auto form = NameForm::caseless;
	for (const std::string_view same : {"plain", "lower-case_0.9+~", "a/b"})
		require(host_form(same, form) == same, "ASCII without capitals is kept");
	/* U+F74D for 'M', U+F744 and U+F746 for 'D' and 'F'. */
	require(host_form("Makefile", form) == "\xef\x9d\x8d" "akefile",
		"a capital letter is U+F700 plus the letter");
	require(host_form("Dir/File", form) ==
			"\xef\x9d\x84" "ir/" "\xef\x9d\x86" "ile",
		"slashes pass through");
	/* é, then its own escape of 'M' (U+F74D): each byte escaped. */
	require(host_form("\xc3\xa9", form) == "\xef\x9f\x83\xef\x9e\xa9",
		"each byte of a character past ASCII is escaped");
	require(host_form("\xef\x9d\x8d", form) ==
			"\xef\x9f\xaf\xef\x9e\x9d\xef\x9e\x8d",
		"so is a character of the escape range itself");
	require(guest_form("README", form) == "README",
		"a host name that is not an escape stays itself");
	std::set<std::string> hosts;
	for (int byte = 1; byte < 256; ++byte) {
		const std::string guest(1, static_cast<char>(byte));
		const std::string host = host_form(guest, form);
		require(guest_form(host, form) == guest, "every byte round-trips");
		require(hosts.insert(host).second, "every byte has its own host name");
		const bool kept = host.size() == 1 && (byte < 'A' || byte > 'Z');
		require(kept || (host.size() == 3 && host[0] == '\xef'),
			"the host name is the byte or one escape");
	}
	for (const std::string_view guest : {"Big5 \xa4\xa4\xa4\xe5", "e\xcc\x81",
					     "\xef\x9e\xa0\xa0", "\xf0\x9f\x98\x80X"})
		require(guest_form(host_form(guest, form), form) == guest,
			"a name round-trips");
}

/* The names an escaping mount on a case-insensitive volume must keep apart:
 * the same name in other cases, in other normalizations, under case-folding
 * look-alikes, and against the escapes themselves. */
const std::vector<std::string> &caselessNames()
{
	static const std::vector<std::string> names = [] {
		std::vector<std::string> list{
			"makefile", "Makefile", "MAKEFILE", "m", "M",
			"\xc3\xa9", "e\xcc\x81", "\xc3\x89", "E\xcc\x81",
			"\xef\x9d\x8d", "\xef\x9e\xa0", "\xa0",
			"\xa4\xa4\xa4\xe5", "\xef\xac\x81", "fi", "FI",
			"\xe2\x84\xaa", "k", "K", "\xc3\x9f", "ss", "SS",
			std::string(255, 'A'), std::string(255, 'a')};
		std::sort(list.begin(), list.end());
		return list;
	}();
	return names;
}

void caseInsensitiveVolumesKeepLinuxNames()
{
	const auto parent = scratchParent(false);
	if (!parent)
		return;
	Scratch scratch{*parent};
	HostDirectories directories;
	std::string reason;
	require(directories.add_share("data", scratch.path, false, reason) == 0,
		"a case-insensitive volume is shared");
	const int share = mountShare(directories, "data", true);
	constexpr auto form = NameForm::caseless;

	std::set<std::uint64_t> inodes;
	darwin_uml_hfs_attributes attributes{};
	for (const auto &name : caselessNames()) {
		require(create(directories, share, name, attributes),
			"each name is its own file");
		inodes.insert(attributes.inode);
		require(std::filesystem::exists(scratch.path / host_form(name, form)),
			"under its caseless host form");
		const int handle = directories.open(share, name);
		require(handle > 0 && directories.write(handle, name.data(),
				name.size(), 0) == static_cast<long>(name.size()) &&
				directories.close(handle) == 0, "write its name in it");
	}
	require(inodes.size() == caselessNames().size(), "no two are one file");
	for (const auto &name : caselessNames()) {
		std::string content(name.size() + 1, '\0');
		const int handle = directories.open(share, name);
		require(handle > 0 && directories.read(handle, content.data(),
				content.size(), 0) == static_cast<long>(name.size()) &&
				directories.close(handle) == 0, "read it back");
		content.resize(name.size());
		require(content == name, "each file holds its own name");
	}
	require(listing(directories, share, "") == caselessNames(),
		"readdir gives the guest's bytes back");

	/* Every one-byte name the guest can make, in one directory. */
	require(create(directories, share, "bytes", attributes, S_IFDIR | 0755),
		"mkdir");
	std::vector<std::string> bytes;
	for (int byte = 1; byte < 256; ++byte) {
		if (byte == '/' || byte == '.')
			continue;
		bytes.emplace_back(1, static_cast<char>(byte));
		require(create(directories, share, "bytes/" + bytes.back(), attributes),
			"a one-byte name");
	}
	std::sort(bytes.begin(), bytes.end());
	require(listing(directories, share, "bytes") == bytes,
		"every one-byte name is its own entry");

	/* Renaming to another case is renaming to another name. */
	darwin_uml_hfs_attributes lower{};
	darwin_uml_hfs_attributes upper{};
	require(directories.rename(share, "MAKEFILE", "MakeFile", 0) == 0 &&
			directories.getattr(share, "MAKEFILE", attributes) == -enoent &&
			directories.getattr(share, "MakeFile", upper) == 0 &&
			directories.getattr(share, "makefile", lower) == 0 &&
			lower.inode != upper.inode, "rename to another case");
	require(directories.rename(share, "MakeFile", "makefile",
				   DARWIN_UML_HFS_RENAME_NOREPLACE) == -eexist,
		"the lower-case name is another file");
	darwin_uml_hfs_attributes capital{};
	require(directories.getattr(share, "Makefile", capital) == 0 &&
			directories.rename(share, "Makefile", "makefile",
					   DARWIN_UML_HFS_RENAME_EXCHANGE) == 0 &&
			directories.getattr(share, "makefile", attributes) == 0 &&
			attributes.inode == capital.inode &&
			directories.getattr(share, "Makefile", attributes) == 0 &&
			attributes.inode == lower.inode,
		"exchange two names that differ in case");
	require(directories.link(share, "makefile", "MAKEFILE") == 0 &&
			directories.getattr(share, "MAKEFILE", attributes) == 0 &&
			directories.getattr(share, "makefile", lower) == 0 &&
			attributes.inode == lower.inode && attributes.nlink == 2 &&
			directories.getattr(share, "Makefile", upper) == 0 &&
			upper.inode != lower.inode, "link to another case");
	require(directories.unlink(share, "MAKEFILE", false) == 0 &&
			directories.getattr(share, "makefile", lower) == 0 &&
			lower.nlink == 1, "unlink one case leaves the other");
	require(directories.rename(share, "\xc3\xa9", "e\xcc\x81", 0) == 0 &&
			directories.getattr(share, "\xc3\xa9", attributes) == -enoent &&
			directories.getattr(share, "e\xcc\x81", attributes) == 0 &&
			attributes.size == 2, "rename over the other normalization");
	require(create(directories, share, "\xc3\xa9", attributes),
		"which is free again");
	longestNamesWork(directories, share, scratch.path, form);
	std::string deep;
	for (int level = 0; level < 6; ++level) {
		deep += (deep.empty() ? "" : "/") + std::string(255, 'D');
		require(create(directories, share, deep, attributes, S_IFDIR | 0755),
			"a deep path of names at the limit");
	}
	require(create(directories, share, deep + "/F", attributes) &&
			directories.getattr(share, deep + "/F", attributes) == 0,
		"resolves a run at a time");

	/* A plain mount on the same share shows the host's names as they
	 * are, which the volume compares without case. */
	const int plain = mountShare(directories, "data", false);
	darwin_uml_hfs_attributes host{};
	require(directories.getattr(plain, host_form("Makefile", form), host) == 0 &&
			directories.getattr(share, "Makefile", upper) == 0 &&
			host.inode == upper.inode,
		"the plain mount sees the caseless host name as it is");
	require(create(directories, plain, "Readme", attributes) &&
			directories.getattr(plain, "README", host) == 0 &&
			host.inode == attributes.inode,
		"and looks names up as the volume does");
	require(directories.create(plain, "\xa4\xa4", S_IFREG | 0600, 0, 0, 0,
				   nullptr, 0, attributes) == -eilseq,
		"and refuses a name that is not UTF-8");
}

void readOnlySharesRefuseChanges()
{
	Scratch scratch;
	HostDirectories directories;
	std::string reason;
	require(directories.add_share("media", scratch.path, true, reason) == 0,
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
	require(directories.add_share("data", scratch.path, false, reason) == 0,
		"share");
	std::uint32_t flags = 0;
	require(directories.mount("data", flags) > 0, "mount");
	rlimit raised{};
	require(::getrlimit(RLIMIT_NOFILE, &raised) == 0, "getrlimit");
	(void)::setrlimit(RLIMIT_NOFILE, &saved);
	require(raised.rlim_cur > low, "the mount raised the ceiling");
}

} // namespace

/* One event as the guest kernel reads it. */
struct Event final {
	int share{};
	std::uint32_t flags{};
	std::string path;
};

[[nodiscard]] std::vector<Event> moveEvents(HostDirectories &directories,
					    std::size_t capacity = 8192)
{
	std::vector<Event> events;
	std::vector<std::uint8_t> buffer(capacity);
	for (;;) {
		const long packed = directories.events(buffer.data(), buffer.size());
		require(packed >= 0, "events");
		if (packed == 0)
			break;
		for (long at = 0; at < packed;) {
			darwin_uml_hfs_event header{};
			std::memcpy(&header, buffer.data() + at, sizeof(header));
			require(header.length % 8 == 0 &&
					header.length >= sizeof(header) +
						header.path_length,
				"an event's record");
			events.push_back({header.share, header.flags,
				std::string{reinterpret_cast<const char *>(
					buffer.data() + at + sizeof(header)),
					header.path_length}});
			at += header.length;
		}
	}
	return events;
}

[[nodiscard]] bool readable(int descriptor, int milliseconds = 0)
{
	pollfd waiting{.fd = descriptor, .events = POLLIN, .revents = 0};
	return ::poll(&waiting, 1, milliseconds) == 1;
}

void openFilesReportTheirAttributes()
{
	Scratch scratch;
	HostDirectories directories;
	std::string reason;
	require(directories.add_share("data", scratch.path, false, reason) == 0,
		"share");
	const int share = mountShare(directories, "data", false);
	darwin_uml_hfs_attributes created{};
	require(create(directories, share, "f", created), "create");
	const int file = directories.open(share, "f");
	require(file > 0, "open");
	require(directories.write(file, "abc", 3, 0) == 3, "write");
	/* The handle keeps to its file once the host renames it. */
	std::filesystem::rename(scratch.path / "f", scratch.path / "g");
	darwin_uml_hfs_attributes now{};
	require(directories.fgetattr(file, now) == 0 && now.inode == created.inode &&
			now.size == 3 && now.mode == created.mode,
		"fgetattr follows the file");
	require(directories.fgetattr(file + 1000, now) == -9, "an unknown handle");
	require(directories.close(file) == 0, "close");
}

/* A file's pages in the place of guest RAM: the file as it is, whoever writes
 * it, or a copy that stays; and no access once the file is gone from there. */
void filesShowTheirPagesInGuestMemory()
{
	Scratch scratch;
	HostDirectories directories;
	std::string reason;
	require(directories.add_share("data", scratch.path, false, reason) == 0,
		"share");
	const int share = mountShare(directories, "data", false);
	const auto page = static_cast<std::size_t>(getpagesize());
	const std::string text(page + 100, 'a');
	darwin_uml_hfs_attributes attributes{};
	require(create(directories, share, "code", attributes), "create");
	const int file = directories.open(share, "code");
	require(file >= 0 && directories.write(file, text.data(), text.size(), 0) ==
			static_cast<long>(text.size()), "write");

	const std::size_t length = 2 * page;
	auto *const ram = static_cast<char *>(mmap(nullptr, length,
		PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0));
	require(ram != MAP_FAILED, "mmap");
	std::memset(ram, 'r', length);
	require(directories.map(file, ram + 1, page, 0, 0) == -22 &&
			directories.map(file, ram, page - 1, 0, 0) == -22 &&
			directories.map(file, ram, page, 1, 0) == -22 &&
			directories.map(file + 1, ram, page, 0, 0) == -9 && ram[0] == 'r',
		"a mapping that cannot be was made");
	require(directories.map(file, ram, length, 0, 0) == 0 && ram[0] == 'a' &&
			ram[page + 99] == 'a' && ram[page + 100] == 0 &&
			ram[length - 1] == 0, "the pages are not the file's");
	require(directories.load(file, length, 0) == static_cast<long>(text.size()) &&
			directories.resident(file, ram, length, 0) == 1,
		"the host does not have what it read");
	require(directories.advise(file, length, 0) == 0 &&
			directories.advise(file + 1, length, 0) == -9, "advice");
	require(directories.write(file, "b", 1, 5) == 1 && ram[5] == 'b',
		"a write is not in the pages");

	require(directories.map(file, ram, length, 0, DARWIN_UML_HFS_MAP_KEEP) == 0 &&
			ram[5] == 'b' && ram[page + 99] == 'a', "the copy differs");
	require(directories.write(file, "c", 1, 5) == 1 &&
			directories.truncate(file, 3) == 0 && ram[5] == 'b' &&
			ram[page + 99] == 'a', "the copy follows the file");

	require(directories.map(-1, ram, length, 0, 0) == 0, "the end of a mapping");
	char seen = 0;
	vm_size_t copied = 0;
	require(vm_read_overwrite(mach_task_self(), reinterpret_cast<vm_address_t>(ram),
			1, reinterpret_cast<vm_address_t>(&seen), &copied) !=
			KERN_SUCCESS, "something is left there");
	munmap(ram, length);
}

void coherentMountsHearTheHostsChanges()
{
	Scratch scratch;
	HostDirectories directories;
	std::string reason;
	require(directories.add_share("media", scratch.path, false, reason) == 0,
		"share");
	const int plain = mountShare(directories, "media", false);
	std::uint32_t flags = DARWIN_UML_HFS_MOUNT_COHERENT;
	const int coherent = directories.mount("media", flags);
	require(coherent > 0 && coherent != plain, "a coherent mount");
	const std::array<std::string_view, 1> nothing{"x"};
	require(directories.note_changes("other", nothing) == -enoent,
		"a tag nothing is shared as");

	const std::array<std::string_view, 5> paths{
		"DCIM/a.jpg", "/Download//b.txt/", "DCIM/a.jpg", "./c", ""};
	require(directories.note_changes("media", paths) == 1,
		"only the coherent mount hears it");
	/* Events queued before the descriptor exists signal it once it does. */
	const int descriptor = directories.irq_fd();
	require(descriptor >= 0 && readable(descriptor), "the descriptor says so");
	require(directories.events(nullptr, 0) == 0 && !readable(descriptor),
		"moving nothing quiets it");
	auto events = moveEvents(directories);
	std::set<std::string> named;
	for (const auto &event : events) {
		require(event.share == coherent && event.flags == 0,
			"events of the coherent mount");
		named.insert(event.path);
	}
	require(events.size() == 4 &&
			named == std::set<std::string>{"", "DCIM/a.jpg",
						       "Download/b.txt", "c"},
		"paths are normalized and merged");
	require(moveEvents(directories).empty() && !readable(descriptor),
		"nothing is left");

	/* An event that does not fit waits for a buffer it fits in. */
	const std::string long_name(300, 'n');
	const std::array<std::string_view, 1> long_path{long_name};
	require(directories.note_changes("media", long_path) == 1 &&
			readable(descriptor), "a long path");
	std::array<std::uint8_t, 64> small{};
	require(directories.events(small.data(), small.size()) == -22,
		"too small a buffer");
	require(moveEvents(directories).size() == 1, "a larger one takes it");

	/* A path that could leave the share, and too many paths, are the whole
	 * share. */
	const std::array<std::string_view, 2> escaping{"a", "../b"};
	require(directories.note_changes("media", escaping) == 1, "escaping");
	events = moveEvents(directories);
	require(events.size() == 1 && events[0].path.empty() &&
			events[0].flags == DARWIN_UML_HFS_EVENT_ALL,
		"one event of the whole share");
	std::vector<std::string> many;
	for (std::size_t index = 0;
	     index <= HostDirectories::max_pending_events; ++index)
		many.push_back("f" + std::to_string(index));
	const std::vector<std::string_view> many_views(many.begin(), many.end());
	require(directories.note_changes("media", many_views) == 1, "many");
	events = moveEvents(directories);
	require(events.size() == 1 && events[0].flags == DARWIN_UML_HFS_EVENT_ALL,
		"too many paths are the whole share");

	/* An unmounted mount's events go with it. */
	require(directories.note_changes("media", nothing) == 1, "before unmount");
	require(directories.unmount(coherent) == 0 &&
			moveEvents(directories).empty() && !readable(descriptor),
		"unmounting drops them");
	require(directories.note_changes("media", nothing) == 0,
		"no coherent mount hears it");
}

void coherentMountsWatchTheDirectory()
{
#if defined(__APPLE__) && TARGET_OS_OSX
	Scratch scratch;
	HostDirectories directories;
	std::string reason;
	require(directories.add_share("media", scratch.path, false, reason) == 0,
		"share");
	std::uint32_t flags = DARWIN_UML_HFS_MOUNT_COHERENT;
	const int coherent = directories.mount("media", flags);
	require(coherent > 0, "a coherent mount");
	const int descriptor = directories.irq_fd();
	/* The process's own changes are not reported, so another process
	 * makes this one. */
	const std::string command = "/usr/bin/touch '" +
		(scratch.path / "from-elsewhere").string() + "'";
	bool heard = false;
	for (int attempt = 0; attempt < 50 && !heard; ++attempt) {
		if (attempt % 10 == 0)
			require(std::system(command.c_str()) == 0, "touch");
		if (!readable(descriptor, 200))
			continue;
		for (const auto &event : moveEvents(directories))
			heard = heard || event.path == "from-elsewhere" ||
				(event.flags & DARWIN_UML_HFS_EVENT_ALL) != 0;
	}
	require(heard, "a file another process made is reported");
	darwin_uml_hfs_attributes created{};
	require(create(directories, coherent, "own", created), "create");
	std::this_thread::sleep_for(std::chrono::milliseconds(500));
	for (const auto &event : moveEvents(directories))
		require(event.path != "own", "the process's own change is not");
#endif
}

int main()
{
	pathsStayInsideTheShare();
	metadataRoundTrips();
	filesKeepGuestMetadata();
	pathsLongerThanTheHostTakesStillResolve();
	namesThatAreNotUtf8KeepTheirBytes();
	caselessNamesMapOneToOne();
	caseInsensitiveVolumesKeepLinuxNames();
	readOnlySharesRefuseChanges();
	mountingRaisesTheDescriptorCeiling();
	openFilesReportTheirAttributes();
	filesShowTheirPagesInGuestMemory();
	coherentMountsHearTheHostsChanges();
	coherentMountsWatchTheDirectory();
	return 0;
}
