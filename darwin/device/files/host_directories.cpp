// SPDX-License-Identifier: GPL-2.0-or-later
#include "host_directories.hpp"

#include "descriptor_ceiling.hpp"
#include "host_sockets/translation.hpp"
#include "platform/host_wait.hpp"

#include <dirent.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/attr.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstring>

namespace uml::files {
namespace {

static_assert(sizeof(darwin_uml_hfs_attributes) == 96);
static_assert(sizeof(darwin_uml_hfs_change) == 48);
static_assert(sizeof(darwin_uml_hfs_volume) == 56);
static_assert(sizeof(darwin_uml_hfs_dirent) == 24);

namespace l = uml::network::host_sockets::linux_errno;

/* A call that reaches the host's file system marks its thread as waiting
 * on it: a lookup or read as a disk read, a change as a disk write. */
using uml::platform::HostWait;
using uml::platform::ScopedHostWait;

constexpr std::uint8_t metadata_version = 1;
/* Host permissions of what the guest creates: the guest's own live in its
 * metadata, and the host only needs to reach its files. */
constexpr mode_t host_file_mode = 0600;
constexpr mode_t host_directory_mode = 0700;
constexpr std::size_t zero_chunk = 64 * 1024;

[[nodiscard]] int failure() noexcept
{
	return -uml::network::host_sockets::linux_errno_from_darwin(errno);
}

void put32(std::uint8_t *bytes, std::uint32_t value) noexcept
{
	for (int index = 0; index < 4; ++index)
		bytes[index] = static_cast<std::uint8_t>(value >> (8 * index));
}

[[nodiscard]] std::uint32_t get32(const std::uint8_t *bytes) noexcept
{
	std::uint32_t value = 0;
	for (int index = 3; index >= 0; --index)
		value = value << 8 | bytes[index];
	return value;
}

/* The length of the well-formed UTF-8 character at `at`, or 0. */
[[nodiscard]] std::size_t utf8_length(std::string_view text, std::size_t at,
				      std::uint32_t &code) noexcept
{
	const auto byte = [&](std::size_t index) {
		return static_cast<std::uint8_t>(text[index]);
	};
	const std::uint8_t lead = byte(at);
	std::size_t length;
	std::uint32_t minimum;
	if (lead >= 0xc2 && lead <= 0xdf) {
		length = 2;
		minimum = 0x80;
		code = lead & 0x1f;
	} else if (lead >= 0xe0 && lead <= 0xef) {
		length = 3;
		minimum = 0x800;
		code = lead & 0x0f;
	} else if (lead >= 0xf0 && lead <= 0xf4) {
		length = 4;
		minimum = 0x10000;
		code = lead & 0x07;
	} else {
		return 0;
	}
	if (at + length > text.size())
		return 0;
	for (std::size_t index = 1; index < length; ++index) {
		const std::uint8_t next = byte(at + index);
		if ((next & 0xc0) != 0x80)
			return 0;
		code = code << 6 | (next & 0x3f);
	}
	if (code < minimum || code > 0x10ffff ||
	    (code >= 0xd800 && code <= 0xdfff))
		return 0;
	return length;
}

constexpr std::uint32_t escape_base = 0xf700;

/* Whether `code` is an escaped byte in `form`: one from 0x80 up in either
 * escaping form, and an ASCII capital letter in NameForm::caseless. */
[[nodiscard]] bool escaped(std::uint32_t code, NameForm form) noexcept
{
	if (code >= escape_base + 0x80 && code <= escape_base + 0xff)
		return true;
	return form == NameForm::caseless && code >= escape_base + 'A' &&
		code <= escape_base + 'Z';
}

[[nodiscard]] bool caseless_escapes(std::uint8_t byte) noexcept
{
	return (byte >= 'A' && byte <= 'Z') || byte >= 0x80;
}

void append_escape(std::string &out, std::uint8_t byte)
{
	const std::uint32_t code = escape_base + byte;
	out += static_cast<char>(0xe0 | code >> 12);
	out += static_cast<char>(0x80 | (code >> 6 & 0x3f));
	out += static_cast<char>(0x80 | (code & 0x3f));
}

/* Darwin takes a path argument of at most PATH_MAX (1024) bytes and a guest
 * path may be four times that, so a longer path is opened a run of whole
 * components at a time, each run through the directory the last one opened. */
constexpr std::size_t host_path_run = 1000;

/* Opens the guest's `path` beneath `root`, refusing a host symbolic link
 * anywhere in it. */
[[nodiscard]] int open_beneath(int root, std::string_view guest_path, int flags,
				NameForm names) noexcept
{
	try {
		const std::string host_path = host_form(guest_path, names);
		std::string_view path{host_path};
		uml::platform::UniqueDescriptor directory;
		int base = root;
		while (path.size() >= host_path_run) {
			/* A component is at most 255 UTF-16 code units, each at
			 * most three bytes, so a run ends at a slash inside the
			 * limit. */
			const auto cut = path.rfind('/', host_path_run - 1);
			if (cut == std::string_view::npos || cut == 0)
				return -l::enametoolong;
			const std::string run{path.substr(0, cut)};
			const int next = ::openat(base, run.c_str(), O_RDONLY |
				O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
			if (next < 0)
				return failure();
			directory.reset(next);
			base = next;
			path.remove_prefix(cut + 1);
		}
		const std::string name = path.empty() ? std::string{"."} :
							std::string{path};
		const int descriptor = ::openat(base, name.c_str(),
			flags | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK);
		return descriptor < 0 ? failure() : descriptor;
	} catch (...) {
		return -l::enomem;
	}
}

/* A guest path's parent, as the guest names it (open_beneath takes that),
 * and its last component's host name, for the calls relative to the parent. */
struct Split final {
	std::string parent;
	std::string name;
};

[[nodiscard]] bool split(std::string_view path, Split &split,
			 NameForm names) noexcept
{
	if (path.empty() || !valid_guest_path(path))
		return false;
	try {
		const auto slash = path.rfind('/');
		if (slash == std::string_view::npos) {
			split.parent.clear();
			split.name = host_form(path, names);
		} else {
			split.parent = std::string{path.substr(0, slash)};
			split.name = host_form(path.substr(slash + 1), names);
		}
	} catch (...) {
		return false;
	}
	return true;
}

[[nodiscard]] bool read_metadata(int descriptor, GuestMetadata &metadata) noexcept
{
	std::array<std::uint8_t, guest_metadata_size> bytes{};
	const ssize_t size = ::fgetxattr(descriptor,
		guest_metadata_attribute.data(), bytes.data(), bytes.size(), 0, 0);
	return size > 0 &&
		decode_metadata(bytes.data(), static_cast<std::size_t>(size), metadata);
}

[[nodiscard]] int write_metadata(int descriptor, const GuestMetadata &metadata) noexcept
{
	const auto bytes = encode_metadata(metadata);
	return ::fsetxattr(descriptor, guest_metadata_attribute.data(),
			   bytes.data(), bytes.size(), 0, 0) == 0 ? 0 : failure();
}

[[nodiscard]] int fill(int descriptor, darwin_uml_hfs_attributes &out) noexcept
{
	struct stat details {};
	if (::fstat(descriptor, &details) != 0)
		return failure();
	out = {};
	out.inode = details.st_ino;
	out.size = static_cast<std::uint64_t>(details.st_size);
	out.blocks = static_cast<std::uint64_t>(details.st_blocks);
	out.atime_sec = details.st_atimespec.tv_sec;
	out.atime_nsec = static_cast<std::uint32_t>(details.st_atimespec.tv_nsec);
	out.mtime_sec = details.st_mtimespec.tv_sec;
	out.mtime_nsec = static_cast<std::uint32_t>(details.st_mtimespec.tv_nsec);
	out.ctime_sec = details.st_ctimespec.tv_sec;
	out.ctime_nsec = static_cast<std::uint32_t>(details.st_ctimespec.tv_nsec);
	out.btime_sec = details.st_birthtimespec.tv_sec;
	out.btime_nsec = static_cast<std::uint32_t>(details.st_birthtimespec.tv_nsec);
	const bool directory = S_ISDIR(details.st_mode);
	/* Linux's "unknown" link count: APFS counts a directory's entries. */
	out.nlink = directory ? 1U : details.st_nlink;
	out.mode = static_cast<std::uint32_t>(directory ? S_IFDIR : S_IFREG) |
		(details.st_mode & 07777);
	GuestMetadata metadata;
	if ((S_ISREG(details.st_mode) || directory) &&
	    read_metadata(descriptor, metadata) &&
	    S_ISDIR(metadata.mode) == directory) {
		out.mode = metadata.mode;
		out.uid = metadata.uid;
		out.gid = metadata.gid;
		out.rdev = metadata.rdev;
		out.flags = DARWIN_UML_HFS_GUEST_METADATA;
	}
	return 0;
}

[[nodiscard]] std::string host_attribute(std::string_view name)
{
	std::string host{guest_attribute_prefix};
	host.append(name);
	return host;
}

} // namespace

std::array<std::uint8_t, guest_metadata_size> encode_metadata(
	const GuestMetadata &metadata) noexcept
{
	std::array<std::uint8_t, guest_metadata_size> bytes{};
	bytes[0] = metadata_version;
	put32(bytes.data() + 4, metadata.mode);
	put32(bytes.data() + 8, metadata.uid);
	put32(bytes.data() + 12, metadata.gid);
	put32(bytes.data() + 16, metadata.rdev);
	return bytes;
}

bool decode_metadata(const std::uint8_t *bytes, std::size_t size,
		     GuestMetadata &metadata) noexcept
{
	if (bytes == nullptr || size < guest_metadata_size ||
	    bytes[0] != metadata_version)
		return false;
	metadata.mode = get32(bytes + 4);
	metadata.uid = get32(bytes + 8);
	metadata.gid = get32(bytes + 12);
	metadata.rdev = get32(bytes + 16);
	switch (metadata.mode & S_IFMT) {
	case S_IFREG: case S_IFDIR: case S_IFLNK: case S_IFCHR:
	case S_IFBLK: case S_IFIFO: case S_IFSOCK:
		return true;
	default:
		return false;
	}
}

std::string host_form(std::string_view guest, NameForm form)
{
	if (form == NameForm::as_is)
		return std::string{guest};
	if (form == NameForm::caseless) {
		const auto first = std::find_if(guest.begin(), guest.end(),
			[](char byte) {
				return caseless_escapes(static_cast<std::uint8_t>(byte));
			});
		std::string out{guest.begin(), first};
		if (first == guest.end())
			return out;
		out.reserve(guest.size() * 3);
		for (auto at = first; at != guest.end(); ++at) {
			const auto byte = static_cast<std::uint8_t>(*at);
			if (caseless_escapes(byte))
				append_escape(out, byte);
			else
				out += *at;
		}
		return out;
	}
	std::size_t at = 0;
	while (at < guest.size()) {
		if (static_cast<std::uint8_t>(guest[at]) < 0x80) {
			++at;
			continue;
		}
		std::uint32_t code = 0;
		const std::size_t length = utf8_length(guest, at, code);
		if (length == 0 || escaped(code, form))
			break;
		at += length;
	}
	if (at == guest.size())
		return std::string{guest};
	std::string out{guest.substr(0, at)};
	while (at < guest.size()) {
		const auto byte = static_cast<std::uint8_t>(guest[at]);
		if (byte < 0x80) {
			out += static_cast<char>(byte);
			++at;
			continue;
		}
		std::uint32_t code = 0;
		const std::size_t length = utf8_length(guest, at, code);
		if (length != 0 && !escaped(code, form)) {
			out.append(guest.substr(at, length));
			at += length;
			continue;
		}
		const std::size_t count = length == 0 ? 1 : length;
		for (std::size_t index = 0; index < count; ++index)
			append_escape(out, static_cast<std::uint8_t>(guest[at + index]));
		at += count;
	}
	return out;
}

std::string guest_form(std::string_view host, NameForm form)
{
	if (form == NameForm::as_is ||
	    host.find('\xef') == std::string_view::npos)
		return std::string{host};
	std::string out;
	out.reserve(host.size());
	std::size_t at = 0;
	while (at < host.size()) {
		std::uint32_t code = 0;
		if (static_cast<std::uint8_t>(host[at]) == 0xef &&
		    utf8_length(host, at, code) == 3 && escaped(code, form)) {
			out += static_cast<char>(code - escape_base);
			at += 3;
			continue;
		}
		out += host[at++];
	}
	return out;
}

bool valid_guest_path(std::string_view path) noexcept
{
	if (path.empty())
		return true;
	if (path.size() >= DARWIN_UML_HFS_PATH_MAX || path.front() == '/' ||
	    path.back() == '/')
		return false;
	std::size_t start = 0;
	while (start <= path.size()) {
		const auto end = std::min(path.find('/', start), path.size());
		const auto component = path.substr(start, end - start);
		if (component.empty() || component == "." || component == ".." ||
		    component.find('\0') != std::string_view::npos)
			return false;
		start = end + 1;
	}
	return true;
}

int HostDirectories::add_share(std::string tag,
			       const std::filesystem::path &directory,
			       bool read_only, std::string &reason)
{
	if (tag.empty() || tag.size() > 64 ||
	    tag.find_first_of("/,= \t") != std::string::npos) {
		reason = "a share's tag must be a short word";
		return -l::einval;
	}
	uml::platform::UniqueDescriptor root{::open(directory.c_str(),
		O_RDONLY | O_DIRECTORY | O_CLOEXEC)};
	if (root.get() < 0) {
		reason = "cannot open the shared directory: " +
			std::string{std::strerror(errno)};
		return failure();
	}
	/* A volume that does not say whether it tells case apart gets the
	 * caseless form, which keeps names apart on either kind. */
	const NameForm form =
		::fpathconf(root.get(), _PC_CASE_SENSITIVE) == 1 ?
			NameForm::utf8 : NameForm::caseless;
	const std::lock_guard lock{mutex_};
	for (const auto &existing : shares_)
		if (existing->tag == tag) {
			reason = "the tag is already shared";
			return -l::eexist;
		}
	auto share = std::make_shared<Share>();
	share->tag = std::move(tag);
	share->root = std::move(root);
	share->read_only = read_only;
	share->escaped = form;
	shares_.push_back(std::move(share));
	return 0;
}

std::shared_ptr<HostDirectories::Share> HostDirectories::share(int identifier) const noexcept
{
	const std::lock_guard lock{mutex_};
	const auto found = mounts_.find(identifier);
	return found == mounts_.end() ? nullptr : found->second;
}

std::shared_ptr<HostDirectories::File> HostDirectories::file(int identifier) const noexcept
{
	const std::lock_guard lock{mutex_};
	const auto found = files_.find(identifier);
	return found == files_.end() ? nullptr : found->second;
}

std::shared_ptr<HostDirectories::Directory> HostDirectories::directory(
	int identifier) const noexcept
{
	const std::lock_guard lock{mutex_};
	const auto found = directories_.find(identifier);
	return found == directories_.end() ? nullptr : found->second;
}

int HostDirectories::next_identifier() noexcept
{
	/* The caller holds mutex_. Identifiers are not reused soon. */
	for (;;) {
		const int identifier = next_;
		next_ = next_ == INT32_MAX ? 1 : next_ + 1;
		if (!files_.contains(identifier) &&
		    !directories_.contains(identifier) &&
		    !mounts_.contains(identifier))
			return identifier;
	}
}

std::size_t HostDirectories::open_handles() const noexcept
{
	const std::lock_guard lock{mutex_};
	return files_.size() + directories_.size();
}

int HostDirectories::mount(std::string_view tag, std::uint32_t &flags) noexcept
{
	/* Every file the guest opens on a share holds a host descriptor until
	 * the guest lets the inode go, many more than the small ceiling an iOS
	 * application starts with. */
	(void)uml::platform::raiseDescriptorCeiling();
	const std::lock_guard lock{mutex_};
	for (const auto &shared : shares_) {
		if (shared->tag != tag)
			continue;
		try {
			auto mounted = std::make_shared<Share>();
			mounted->tag = shared->tag;
			mounted->root.reset(::fcntl(shared->root.get(),
						    F_DUPFD_CLOEXEC, 0));
			if (mounted->root.get() < 0)
				return failure();
			mounted->read_only = shared->read_only;
			mounted->escaped = shared->escaped;
			mounted->names =
				(flags & DARWIN_UML_HFS_MOUNT_ESCAPE_NAMES) != 0 ?
					shared->escaped : NameForm::as_is;
			const int identifier = next_identifier();
			mounts_.emplace(identifier, std::move(mounted));
			flags = shared->read_only ? DARWIN_UML_HFS_SHARE_READ_ONLY : 0;
			return identifier;
		} catch (...) {
			return -l::enomem;
		}
	}
	return -l::enoent;
}

int HostDirectories::unmount(int identifier) noexcept
{
	const std::lock_guard lock{mutex_};
	return mounts_.erase(identifier) == 1 ? 0 : -l::einval;
}

int HostDirectories::statfs(int identifier, struct darwin_uml_hfs_volume &out) noexcept
{
	const ScopedHostWait wait{HostWait::disk_read};
	const auto found = share(identifier);
	if (!found)
		return -l::einval;
	struct statfs details {};
	if (::fstatfs(found->root.get(), &details) != 0)
		return failure();
	out = {};
	out.block_size = details.f_bsize;
	out.blocks = details.f_blocks;
	out.free = details.f_bfree;
	out.available = details.f_bavail;
	out.files = details.f_files;
	out.free_files = details.f_ffree;
	out.name_max = 255;
	return 0;
}

int HostDirectories::getattr(int identifier, std::string_view path,
			     darwin_uml_hfs_attributes &attributes) noexcept
{
	const ScopedHostWait wait{HostWait::disk_read};
	const auto found = share(identifier);
	if (!found)
		return -l::einval;
	if (!valid_guest_path(path))
		return -l::enoent;
	uml::platform::UniqueDescriptor descriptor{
		open_beneath(found->root.get(), path, O_RDONLY,
				found->names)};
	if (descriptor.get() < 0)
		return descriptor.release();
	return fill(descriptor.get(), attributes);
}

int HostDirectories::create(int identifier, std::string_view path,
			    std::uint32_t mode, std::uint32_t uid,
			    std::uint32_t gid, std::uint32_t rdev,
			    const void *target, std::size_t target_length,
			    darwin_uml_hfs_attributes &attributes) noexcept
{
	const ScopedHostWait wait{HostWait::disk_write};
	const auto found = share(identifier);
	if (!found)
		return -l::einval;
	if (found->read_only)
		return -l::erofs;
	Split parts;
	if (!split(path, parts, found->names))
		return -l::einval;
	GuestMetadata metadata{.mode = mode, .uid = uid, .gid = gid, .rdev = rdev};
	{
		const auto bytes = encode_metadata(metadata);
		if (!decode_metadata(bytes.data(), bytes.size(), metadata))
			return -l::einval;
	}
	uml::platform::UniqueDescriptor parent{
		open_beneath(found->root.get(), parts.parent, O_RDONLY | O_DIRECTORY,
				found->names)};
	if (parent.get() < 0)
		return parent.release();
	const bool directory = S_ISDIR(mode);
	uml::platform::UniqueDescriptor created;
	if (directory) {
		if (::mkdirat(parent.get(), parts.name.c_str(), host_directory_mode) != 0)
			return failure();
		created.reset(::openat(parent.get(), parts.name.c_str(),
			O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC));
	} else {
		created.reset(::openat(parent.get(), parts.name.c_str(),
			O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
			host_file_mode));
		if (created.get() < 0)
			return failure();
	}
	int result = created.get() < 0 ? failure() : 0;
	if (result == 0 && S_ISLNK(mode)) {
		const auto *bytes = static_cast<const char *>(target);
		std::size_t written = 0;
		while (result == 0 && written < target_length) {
			const ssize_t count = ::write(created.get(), bytes + written,
						      target_length - written);
			if (count < 0 && errno != EINTR)
				result = failure();
			else if (count > 0)
				written += static_cast<std::size_t>(count);
		}
	}
	if (result == 0)
		result = write_metadata(created.get(), metadata);
	if (result == 0)
		result = fill(created.get(), attributes);
	if (result != 0)
		(void)::unlinkat(parent.get(), parts.name.c_str(),
				 directory ? AT_REMOVEDIR : 0);
	return result;
}

int HostDirectories::change(int identifier, std::string_view path,
			    const struct darwin_uml_hfs_change &change) noexcept
{
	const ScopedHostWait wait{HostWait::disk_write};
	const auto found = share(identifier);
	if (!found)
		return -l::einval;
	if (found->read_only)
		return -l::erofs;
	if (!valid_guest_path(path))
		return -l::enoent;
	const bool resize = (change.valid & DARWIN_UML_HFS_CHANGE_SIZE) != 0;
	uml::platform::UniqueDescriptor descriptor{open_beneath(found->root.get(), path, resize ? O_RDWR : O_RDONLY,
			found->names)};
	if (descriptor.get() < 0)
		return descriptor.release();
	if (resize && ::ftruncate(descriptor.get(),
				  static_cast<off_t>(change.size)) != 0)
		return failure();
	constexpr std::uint32_t ownership = DARWIN_UML_HFS_CHANGE_MODE |
		DARWIN_UML_HFS_CHANGE_UID | DARWIN_UML_HFS_CHANGE_GID;
	if ((change.valid & ownership) != 0) {
		struct stat details {};
		if (::fstat(descriptor.get(), &details) != 0)
			return failure();
		GuestMetadata metadata;
		if (!read_metadata(descriptor.get(), metadata))
			metadata.mode = S_ISDIR(details.st_mode) ? S_IFDIR : S_IFREG;
		if ((change.valid & DARWIN_UML_HFS_CHANGE_MODE) != 0)
			metadata.mode = (metadata.mode & S_IFMT) | (change.mode & 07777);
		if ((change.valid & DARWIN_UML_HFS_CHANGE_UID) != 0)
			metadata.uid = change.uid;
		if ((change.valid & DARWIN_UML_HFS_CHANGE_GID) != 0)
			metadata.gid = change.gid;
		if (const int result = write_metadata(descriptor.get(), metadata);
		    result != 0)
			return result;
	}
	if ((change.valid & (DARWIN_UML_HFS_CHANGE_ATIME |
			     DARWIN_UML_HFS_CHANGE_MTIME)) != 0) {
		std::array<timespec, 2> times{{{0, UTIME_OMIT}, {0, UTIME_OMIT}}};
		if ((change.valid & DARWIN_UML_HFS_CHANGE_ATIME) != 0)
			times[0] = {change.atime_sec, change.atime_nsec};
		if ((change.valid & DARWIN_UML_HFS_CHANGE_MTIME) != 0)
			times[1] = {change.mtime_sec, change.mtime_nsec};
		if (::futimens(descriptor.get(), times.data()) != 0)
			return failure();
	}
	return 0;
}

int HostDirectories::unlink(int identifier, std::string_view path,
			    bool directory) noexcept
{
	const ScopedHostWait wait{HostWait::disk_write};
	const auto found = share(identifier);
	if (!found)
		return -l::einval;
	if (found->read_only)
		return -l::erofs;
	Split parts;
	if (!split(path, parts, found->names))
		return -l::einval;
	uml::platform::UniqueDescriptor parent{
		open_beneath(found->root.get(), parts.parent, O_RDONLY | O_DIRECTORY,
				found->names)};
	if (parent.get() < 0)
		return parent.release();
	return ::unlinkat(parent.get(), parts.name.c_str(),
			  directory ? AT_REMOVEDIR : 0) == 0 ? 0 : failure();
}

int HostDirectories::link(int identifier, std::string_view existing,
			  std::string_view path) noexcept
{
	const ScopedHostWait wait{HostWait::disk_write};
	const auto found = share(identifier);
	if (!found)
		return -l::einval;
	if (found->read_only)
		return -l::erofs;
	Split from;
	Split to;
	if (!split(existing, from, found->names) ||
	    !split(path, to, found->names))
		return -l::einval;
	uml::platform::UniqueDescriptor from_parent{
		open_beneath(found->root.get(), from.parent, O_RDONLY | O_DIRECTORY,
				found->names)};
	if (from_parent.get() < 0)
		return from_parent.release();
	uml::platform::UniqueDescriptor to_parent{
		open_beneath(found->root.get(), to.parent, O_RDONLY | O_DIRECTORY,
				found->names)};
	if (to_parent.get() < 0)
		return to_parent.release();
	return ::linkat(from_parent.get(), from.name.c_str(), to_parent.get(),
			to.name.c_str(), 0) == 0 ? 0 : failure();
}

int HostDirectories::rename(int identifier, std::string_view from_path,
			    std::string_view to_path, unsigned int flags) noexcept
{
	const ScopedHostWait wait{HostWait::disk_write};
	const auto found = share(identifier);
	if (!found)
		return -l::einval;
	if (found->read_only)
		return -l::erofs;
	if ((flags & ~(DARWIN_UML_HFS_RENAME_NOREPLACE |
		       DARWIN_UML_HFS_RENAME_EXCHANGE)) != 0 ||
	    flags == (DARWIN_UML_HFS_RENAME_NOREPLACE |
		      DARWIN_UML_HFS_RENAME_EXCHANGE))
		return -l::einval;
	Split from;
	Split to;
	if (!split(from_path, from, found->names) ||
	    !split(to_path, to, found->names))
		return -l::einval;
	uml::platform::UniqueDescriptor from_parent{
		open_beneath(found->root.get(), from.parent, O_RDONLY | O_DIRECTORY,
				found->names)};
	if (from_parent.get() < 0)
		return from_parent.release();
	uml::platform::UniqueDescriptor to_parent{
		open_beneath(found->root.get(), to.parent, O_RDONLY | O_DIRECTORY,
				found->names)};
	if (to_parent.get() < 0)
		return to_parent.release();
	unsigned int darwin = 0;
	if ((flags & DARWIN_UML_HFS_RENAME_NOREPLACE) != 0)
		darwin |= RENAME_EXCL;
	if ((flags & DARWIN_UML_HFS_RENAME_EXCHANGE) != 0)
		darwin |= RENAME_SWAP;
	return ::renameatx_np(from_parent.get(), from.name.c_str(),
			      to_parent.get(), to.name.c_str(), darwin) == 0 ?
		0 : failure();
}

int HostDirectories::open(int identifier, std::string_view path) noexcept
{
	const ScopedHostWait wait{HostWait::disk_read};
	const auto found = share(identifier);
	if (!found)
		return -l::einval;
	if (!valid_guest_path(path))
		return -l::enoent;
	int descriptor = -l::erofs;
	bool writable = false;
	if (!found->read_only) {
		descriptor = open_beneath(found->root.get(), path, O_RDWR,
				found->names);
		writable = descriptor >= 0;
	}
	if (descriptor == -l::erofs || descriptor == -l::eacces ||
	    descriptor == -l::eisdir)
		descriptor = open_beneath(found->root.get(), path, O_RDONLY,
				found->names);
	if (descriptor < 0)
		return descriptor;
	std::shared_ptr<File> opened;
	try {
		opened = std::make_shared<File>();
	} catch (...) {
		(void)::close(descriptor);
		return -l::enomem;
	}
	opened->descriptor.reset(descriptor);
	opened->writable = writable;
	const std::lock_guard lock{mutex_};
	try {
		const int handle = next_identifier();
		files_.emplace(handle, std::move(opened));
		return handle;
	} catch (...) {
		return -l::enomem;
	}
}

int HostDirectories::close(int identifier) noexcept
{
	std::shared_ptr<File> closing;
	{
		const std::lock_guard lock{mutex_};
		const auto found = files_.find(identifier);
		if (found == files_.end())
			return -l::ebadf;
		closing = std::move(found->second);
		files_.erase(found);
	}
	return 0;
}

long HostDirectories::read(int identifier, void *buffer, std::size_t length,
			   std::uint64_t offset) noexcept
{
	const ScopedHostWait wait{HostWait::disk_read};
	const auto found = file(identifier);
	if (!found)
		return -l::ebadf;
	auto *bytes = static_cast<char *>(buffer);
	std::size_t done = 0;
	while (done < length) {
		const ssize_t count = ::pread(found->descriptor.get(), bytes + done,
			length - done, static_cast<off_t>(offset + done));
		if (count < 0) {
			if (errno == EINTR)
				continue;
			return done > 0 ? static_cast<long>(done) : failure();
		}
		if (count == 0)
			break;
		done += static_cast<std::size_t>(count);
	}
	return static_cast<long>(done);
}

long HostDirectories::write(int identifier, const void *buffer,
			    std::size_t length, std::uint64_t offset) noexcept
{
	const ScopedHostWait wait{HostWait::disk_write};
	const auto found = file(identifier);
	if (!found)
		return -l::ebadf;
	if (!found->writable)
		return -l::ebadf;
	const auto *bytes = static_cast<const char *>(buffer);
	std::size_t done = 0;
	while (done < length) {
		const ssize_t count = ::pwrite(found->descriptor.get(), bytes + done,
			length - done, static_cast<off_t>(offset + done));
		if (count < 0) {
			if (errno == EINTR)
				continue;
			return done > 0 ? static_cast<long>(done) : failure();
		}
		done += static_cast<std::size_t>(count);
	}
	return static_cast<long>(done);
}

int HostDirectories::truncate(int identifier, std::uint64_t size) noexcept
{
	const ScopedHostWait wait{HostWait::disk_write};
	const auto found = file(identifier);
	if (!found || !found->writable)
		return -l::ebadf;
	return ::ftruncate(found->descriptor.get(), static_cast<off_t>(size)) == 0 ?
		0 : failure();
}

int HostDirectories::sync(int identifier) noexcept
{
	const ScopedHostWait wait{HostWait::flush};
	const auto found = file(identifier);
	if (!found)
		return -l::ebadf;
	return ::fsync(found->descriptor.get()) == 0 ? 0 : failure();
}

int HostDirectories::allocate(int identifier, unsigned int mode,
			      std::uint64_t offset, std::uint64_t length) noexcept
{
	const ScopedHostWait wait{HostWait::disk_write};
	const auto found = file(identifier);
	if (!found || !found->writable)
		return -l::ebadf;
	const int descriptor = found->descriptor.get();
	struct stat details {};
	if (::fstat(descriptor, &details) != 0)
		return failure();
	const auto size = static_cast<std::uint64_t>(details.st_size);
	if ((mode & DARWIN_UML_HFS_ALLOCATE_PUNCH_HOLE) != 0) {
		/* The hole reads as zeros, as Linux's does; the host keeps the
		 * blocks. Nothing past the end of the file changes. */
		const std::uint64_t end = std::min(size, offset + length);
		std::vector<char> zeros;
		try {
			zeros.assign(zero_chunk, 0);
		} catch (...) {
			return -l::enomem;
		}
		for (std::uint64_t at = offset; at < end;) {
			const auto count = static_cast<std::size_t>(
				std::min<std::uint64_t>(zeros.size(), end - at));
			const long written = write(identifier, zeros.data(), count, at);
			if (written < 0)
				return static_cast<int>(written);
			at += static_cast<std::uint64_t>(written);
		}
		return 0;
	}
	const std::uint64_t end = offset + length;
	if (end > size) {
		fstore_t store{F_ALLOCATEALL, F_PEOFPOSMODE, 0,
			       static_cast<off_t>(end - size), 0};
		(void)::fcntl(descriptor, F_PREALLOCATE, &store);
		if ((mode & DARWIN_UML_HFS_ALLOCATE_KEEP_SIZE) == 0 &&
		    ::ftruncate(descriptor, static_cast<off_t>(end)) != 0)
			return failure();
	}
	return 0;
}

int HostDirectories::opendir(int identifier, std::string_view path) noexcept
{
	const ScopedHostWait wait{HostWait::disk_read};
	const auto found = share(identifier);
	if (!found)
		return -l::einval;
	if (!valid_guest_path(path))
		return -l::enoent;
	const int descriptor =
		open_beneath(found->root.get(), path, O_RDONLY | O_DIRECTORY,
				found->names);
	if (descriptor < 0)
		return descriptor;
	DIR *stream = ::fdopendir(descriptor);
	if (stream == nullptr) {
		const int error = failure();
		(void)::close(descriptor);
		return error;
	}
	auto snapshot = std::make_shared<Directory>();
	try {
		while (const dirent *entry = ::readdir(stream)) {
			const std::string_view name{entry->d_name, entry->d_namlen};
			if (name == "." || name == "..")
				continue;
			/* A guest file of any type is a host file, so only a
			 * directory's type is known without its metadata. */
			snapshot->entries.push_back({
				.name = guest_form(name, found->names),
				.inode = entry->d_ino,
				.type = static_cast<std::uint8_t>(
					entry->d_type == DT_DIR ? DT_DIR : DT_UNKNOWN)});
		}
	} catch (...) {
		(void)::closedir(stream);
		return -l::enomem;
	}
	(void)::closedir(stream);
	const std::lock_guard lock{mutex_};
	try {
		const int handle = next_identifier();
		directories_.emplace(handle, std::move(snapshot));
		return handle;
	} catch (...) {
		return -l::enomem;
	}
}

long HostDirectories::readdir(int identifier, std::uint64_t position,
			      void *buffer, std::size_t capacity) noexcept
{
	const auto found = directory(identifier);
	if (!found)
		return -l::ebadf;
	auto *bytes = static_cast<std::uint8_t *>(buffer);
	std::size_t used = 0;
	for (auto index = position; index < found->entries.size(); ++index) {
		const auto &entry = found->entries[static_cast<std::size_t>(index)];
		const std::size_t length =
			(sizeof(darwin_uml_hfs_dirent) + entry.name.size() + 7) & ~std::size_t{7};
		if (used + length > capacity) {
			if (used == 0)
				return -l::einval;
			break;
		}
		darwin_uml_hfs_dirent header{};
		header.inode = entry.inode;
		header.next = index + 1;
		header.length = static_cast<std::uint16_t>(length);
		header.type = entry.type;
		header.name_length = static_cast<std::uint8_t>(entry.name.size());
		std::memcpy(bytes + used, &header, sizeof(header));
		std::memcpy(bytes + used + sizeof(header), entry.name.data(),
			    entry.name.size());
		std::memset(bytes + used + sizeof(header) + entry.name.size(), 0,
			    length - sizeof(header) - entry.name.size());
		used += length;
	}
	return static_cast<long>(used);
}

int HostDirectories::closedir(int identifier) noexcept
{
	const std::lock_guard lock{mutex_};
	return directories_.erase(identifier) == 1 ? 0 : -l::ebadf;
}

long HostDirectories::getxattr(int identifier, std::string_view path,
			       std::string_view name, void *value,
			       std::size_t size) noexcept
{
	const ScopedHostWait wait{HostWait::disk_read};
	const auto found = share(identifier);
	if (!found)
		return -l::einval;
	if (!valid_guest_path(path))
		return -l::enoent;
	uml::platform::UniqueDescriptor descriptor{
		open_beneath(found->root.get(), path, O_RDONLY,
				found->names)};
	if (descriptor.get() < 0)
		return descriptor.release();
	try {
		const auto host = host_attribute(name);
		const ssize_t result = ::fgetxattr(descriptor.get(), host.c_str(),
			size == 0 ? nullptr : value, size, 0, 0);
		return result < 0 ? failure() : static_cast<long>(result);
	} catch (...) {
		return -l::enomem;
	}
}

int HostDirectories::setxattr(int identifier, std::string_view path,
			      std::string_view name, const void *value,
			      std::size_t size, unsigned int flags) noexcept
{
	const ScopedHostWait wait{HostWait::disk_write};
	const auto found = share(identifier);
	if (!found)
		return -l::einval;
	if (found->read_only)
		return -l::erofs;
	if (!valid_guest_path(path))
		return -l::enoent;
	uml::platform::UniqueDescriptor descriptor{
		open_beneath(found->root.get(), path, O_RDONLY,
				found->names)};
	if (descriptor.get() < 0)
		return descriptor.release();
	int options = 0;
	if ((flags & DARWIN_UML_HFS_XATTR_CREATE) != 0)
		options |= XATTR_CREATE;
	if ((flags & DARWIN_UML_HFS_XATTR_REPLACE) != 0)
		options |= XATTR_REPLACE;
	try {
		const auto host = host_attribute(name);
		if (host.size() > XATTR_MAXNAMELEN)
			return -l::erange;
		return ::fsetxattr(descriptor.get(), host.c_str(), value, size, 0,
				   options) == 0 ? 0 : failure();
	} catch (...) {
		return -l::enomem;
	}
}

long HostDirectories::listxattr(int identifier, std::string_view path,
				char *list, std::size_t size) noexcept
{
	const ScopedHostWait wait{HostWait::disk_read};
	const auto found = share(identifier);
	if (!found)
		return -l::einval;
	if (!valid_guest_path(path))
		return -l::enoent;
	uml::platform::UniqueDescriptor descriptor{
		open_beneath(found->root.get(), path, O_RDONLY,
				found->names)};
	if (descriptor.get() < 0)
		return descriptor.release();
	const ssize_t needed = ::flistxattr(descriptor.get(), nullptr, 0, 0);
	if (needed < 0)
		return failure();
	std::vector<char> names;
	try {
		names.resize(static_cast<std::size_t>(needed));
	} catch (...) {
		return -l::enomem;
	}
	const ssize_t got = ::flistxattr(descriptor.get(), names.data(),
					 names.size(), 0);
	if (got < 0)
		return failure();
	std::size_t total = 0;
	for (std::size_t at = 0; at < static_cast<std::size_t>(got);) {
		const std::string_view host{names.data() + at};
		at += host.size() + 1;
		if (!host.starts_with(guest_attribute_prefix))
			continue;
		const auto guest = host.substr(guest_attribute_prefix.size());
		if (size != 0) {
			if (total + guest.size() + 1 > size)
				return -l::erange;
			std::memcpy(list + total, guest.data(), guest.size());
			list[total + guest.size()] = '\0';
		}
		total += guest.size() + 1;
	}
	return static_cast<long>(total);
}

int HostDirectories::removexattr(int identifier, std::string_view path,
				 std::string_view name) noexcept
{
	const ScopedHostWait wait{HostWait::disk_write};
	const auto found = share(identifier);
	if (!found)
		return -l::einval;
	if (found->read_only)
		return -l::erofs;
	if (!valid_guest_path(path))
		return -l::enoent;
	uml::platform::UniqueDescriptor descriptor{
		open_beneath(found->root.get(), path, O_RDONLY,
				found->names)};
	if (descriptor.get() < 0)
		return descriptor.release();
	try {
		const auto host = host_attribute(name);
		return ::fremovexattr(descriptor.get(), host.c_str(), 0) == 0 ?
			0 : failure();
	} catch (...) {
		return -l::enomem;
	}
}

} // namespace uml::files
