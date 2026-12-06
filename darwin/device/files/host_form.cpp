// SPDX-License-Identifier: GPL-2.0-or-later
#include "host_form.hpp"

#include "uml_darwin_files.h"

#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>

namespace uml::files {
namespace {

constexpr std::uint8_t metadata_version = 1;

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

NameForm share_name_form(int directory) noexcept
{
	/* A volume that does not say whether it tells case apart gets the
	 * caseless form, which keeps names apart on either kind. */
	return ::fpathconf(directory, _PC_CASE_SENSITIVE) == 1 ?
		NameForm::utf8 : NameForm::caseless;
}

} // namespace uml::files
