// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "uml_darwin_files.h"
#include "platform/descriptor.hpp"

#include <array>
#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <unordered_map>
#include <vector>

namespace uml::files {

/* The extended attribute that holds a file's guest metadata, and the prefix
 * of the guest's own extended attributes on the host file. */
inline constexpr std::string_view guest_metadata_attribute =
	"com.kernarium.guest.stat";
inline constexpr std::string_view guest_attribute_prefix =
	"com.kernarium.guest.x.";

/* A file's guest metadata as the host stores it: version 1, then mode, uid,
 * gid and rdev as little-endian 32-bit values. */
struct GuestMetadata final {
	std::uint32_t mode{};
	std::uint32_t uid{};
	std::uint32_t gid{};
	std::uint32_t rdev{};
};
inline constexpr std::size_t guest_metadata_size = 20;
[[nodiscard]] std::array<std::uint8_t, guest_metadata_size> encode_metadata(
	const GuestMetadata &metadata) noexcept;
[[nodiscard]] bool decode_metadata(const std::uint8_t *bytes, std::size_t size,
				   GuestMetadata &metadata) noexcept;

/* Whether `path` is one the guest may name: relative, '/'-separated, with no
 * empty, "." or ".." component; the empty path is the root. */
[[nodiscard]] bool valid_guest_path(std::string_view path) noexcept;

/*
 * How a mount's guest names become host names. APFS takes only UTF-8 names,
 * counts a name in UTF-16 code units, and treats two names that differ only
 * in Unicode normalization, or on a case-insensitive volume only in case, as
 * one file; Linux takes any bytes. Escaping makes a byte U+F700 plus the
 * byte, one UTF-16 code unit, so a guest name of at most 255 bytes has a host
 * name of at most 255 code units.
 */
enum class NameForm : std::uint8_t {
	/* The host's names as they are: a name that is not UTF-8 is refused. */
	as_is,
	/* A case-sensitive volume: a name that is UTF-8 with no character in
	 * U+F780 to U+F7FF is its own host name; otherwise each byte outside a
	 * well-formed UTF-8 sequence, and each byte of a character in that
	 * range, is escaped. */
	utf8,
	/* Any other volume: each ASCII capital letter and each byte from 0x80
	 * up is escaped, so a host name holds only ASCII that is not a capital
	 * letter and characters in U+F741 to U+F75A and U+F780 to U+F7FF, none
	 * of which a case or normalization mapping changes. */
	caseless,
};

/* A guest name's host name in `form`, and back. Each escaping form gives
 * every guest name exactly one host name and reverses it. Slashes pass
 * through, so both apply to whole paths. */
[[nodiscard]] std::string host_form(std::string_view guest, NameForm form);
[[nodiscard]] std::string guest_form(std::string_view host, NameForm form);

/*
 * The host side of the guest's host directories (uml_darwin_files.h). Each
 * share is a host directory opened once; every operation resolves its path
 * beneath it without following a host symbolic link, so the guest reaches
 * nothing outside the share. Methods return a non-negative value or a negated
 * Linux errno and may run on several threads at once: the guest kernel's host
 * workers make the calls that reach the file system, and its vCPU carriers
 * read and close directory snapshots on the guest kernel's stack, so none
 * keeps a large buffer on its own.
 */
class HostDirectories final {
public:
	HostDirectories() = default;
	HostDirectories(const HostDirectories &) = delete;
	HostDirectories &operator=(const HostDirectories &) = delete;

	/* Shares `directory` under `tag` before a run starts. Its volume, as
	 * it is now, chooses the escaping form of every mount that asks for
	 * one: NameForm::utf8 on a case-sensitive volume, otherwise
	 * NameForm::caseless. Returns 0 or a negated Linux errno; `reason` says
	 * why a share was refused. */
	int add_share(std::string tag, const std::filesystem::path &directory,
		      bool read_only, std::string &reason);

	int mount(std::string_view tag, std::uint32_t &flags) noexcept;
	int unmount(int share) noexcept;
	int statfs(int share, struct darwin_uml_hfs_volume &statfs) noexcept;
	int getattr(int share, std::string_view path,
		    darwin_uml_hfs_attributes &attributes) noexcept;
	int create(int share, std::string_view path, std::uint32_t mode,
		   std::uint32_t uid, std::uint32_t gid, std::uint32_t rdev,
		   const void *target, std::size_t target_length,
		   darwin_uml_hfs_attributes &attributes) noexcept;
	int change(int share, std::string_view path,
		   const struct darwin_uml_hfs_change &change) noexcept;
	int unlink(int share, std::string_view path, bool directory) noexcept;
	int link(int share, std::string_view existing,
		 std::string_view path) noexcept;
	int rename(int share, std::string_view from, std::string_view to,
		   unsigned int flags) noexcept;

	int open(int share, std::string_view path) noexcept;
	int close(int file) noexcept;
	long read(int file, void *buffer, std::size_t length,
		  std::uint64_t offset) noexcept;
	long write(int file, const void *buffer, std::size_t length,
		   std::uint64_t offset) noexcept;
	int truncate(int file, std::uint64_t size) noexcept;
	int sync(int file) noexcept;
	int allocate(int file, unsigned int mode, std::uint64_t offset,
		     std::uint64_t length) noexcept;

	int opendir(int share, std::string_view path) noexcept;
	long readdir(int directory, std::uint64_t position, void *buffer,
		     std::size_t capacity) noexcept;
	int closedir(int directory) noexcept;

	long getxattr(int share, std::string_view path, std::string_view name,
		      void *value, std::size_t size) noexcept;
	int setxattr(int share, std::string_view path, std::string_view name,
		     const void *value, std::size_t size,
		     unsigned int flags) noexcept;
	long listxattr(int share, std::string_view path, char *list,
		       std::size_t size) noexcept;
	int removexattr(int share, std::string_view path,
			std::string_view name) noexcept;

	[[nodiscard]] std::size_t open_handles() const noexcept;

private:
	/* A shared directory, as added and, once mounted, as one mount sees
	 * it: each mount has its own root descriptor and options. */
	struct Share final {
		std::string tag;
		uml::platform::UniqueDescriptor root;
		bool read_only{};
		/* The escaping form the volume needs, and the one this mount
		 * uses: that or NameForm::as_is. */
		NameForm escaped{NameForm::utf8};
		NameForm names{NameForm::as_is};
	};
	struct File final {
		uml::platform::UniqueDescriptor descriptor;
		bool writable{};
	};
	struct Entry final {
		std::string name;
		std::uint64_t inode{};
		std::uint8_t type{};
	};
	struct Directory final {
		std::vector<Entry> entries;
	};

	[[nodiscard]] std::shared_ptr<Share> share(int identifier) const noexcept;
	[[nodiscard]] std::shared_ptr<File> file(int identifier) const noexcept;
	[[nodiscard]] std::shared_ptr<Directory> directory(int identifier) const noexcept;
	int next_identifier() noexcept;

	mutable std::mutex mutex_;
	std::vector<std::shared_ptr<Share>> shares_;
	std::unordered_map<int, std::shared_ptr<Share>> mounts_;
	std::unordered_map<int, std::shared_ptr<File>> files_;
	std::unordered_map<int, std::shared_ptr<Directory>> directories_;
	int next_{1};
};

} // namespace uml::files
