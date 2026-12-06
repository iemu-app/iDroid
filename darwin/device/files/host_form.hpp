// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <string>
#include <string_view>

/* How darwinfs keeps a guest's files on the host: the host names of guest
 * names and the extended attributes that hold the guest's metadata. Host
 * directories (host_directories.hpp) serve shares in this form, and the
 * Android seeds' placement (device/block) writes in it before a guest mounts
 * its data folder. */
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

/* The escaping form a share in the directory open as `directory` takes: the
 * one its volume needs, NameForm::utf8 on a case-sensitive volume and
 * otherwise NameForm::caseless. A folder is read back with the form that wrote
 * it, so it stays on its kind of volume. */
[[nodiscard]] NameForm share_name_form(int directory) noexcept;

} // namespace uml::files
