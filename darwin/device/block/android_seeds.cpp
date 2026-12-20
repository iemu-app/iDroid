// SPDX-License-Identifier: GPL-2.0-or-later

#include "android_seeds.hpp"

#include <CommonCrypto/CommonDigest.h>
#include <copyfile.h>
#include <dirent.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <climits>
#include <initializer_list>
#include <limits>
#include <set>
#include <stdexcept>
#include <system_error>
#include <utility>

namespace uml::android {
namespace {

using uml::files::NameForm;

constexpr std::uint64_t manifestFormat = 1;
constexpr std::uint64_t recordFormat = 1;
constexpr std::size_t maximumManifestBytes = 16U * 1024U * 1024U;
constexpr std::size_t maximumRecordBytes = 1024U * 1024U;
constexpr unsigned int maximumJsonDepth = 8;
constexpr std::size_t maximumSeeds = 4096;
constexpr std::size_t maximumEntries = 1U << 20U;
constexpr std::size_t maximumNameBytes = 255;
constexpr std::size_t maximumComponentBytes = 255;
/* A unit's host name behind the host's staging prefix stays within APFS's 255
 * UTF-16 code units: a host name has at most one code unit per guest byte. */
constexpr std::size_t maximumUnitNameBytes = 240;
constexpr std::size_t maximumPathBytes = 4095;
constexpr std::size_t maximumLabelBytes = 4095;
constexpr std::uint64_t maximumOwner = 0xfffffffeU;
constexpr std::string_view packageUnitPrefix{"app/~~idroid-"};
constexpr std::size_t copyChunk = 1U << 20U;
/* Host permissions of what darwinfs holds: the guest's own live in the
 * metadata. */
constexpr mode_t hostFileMode = 0600;
constexpr mode_t hostDirectoryMode = 0700;
constexpr std::string_view selinuxAttribute{"security.selinux"};

[[noreturn]] void bad(std::string_view what, const std::string &message)
{
	throw std::invalid_argument(std::string{what} + ": " + message);
}

[[noreturn]] void failWith(int error, const std::string &what)
{
	throw std::system_error(error, std::generic_category(), what);
}

class Descriptor final {
public:
	explicit Descriptor(int descriptor) noexcept : descriptor_(descriptor) {}
	~Descriptor()
	{
		if (descriptor_ >= 0)
			(void)close(descriptor_);
	}
	Descriptor(const Descriptor &) = delete;
	Descriptor &operator=(const Descriptor &) = delete;

	int get() const noexcept { return descriptor_; }

	void closeChecked(const std::string &what)
	{
		const int result = close(descriptor_);
		descriptor_ = -1;
		if (result != 0)
			failWith(errno, what);
	}

private:
	int descriptor_;
};

/* The JSON the manifest and the record use: objects, arrays, strings,
 * non-negative integers and null. Duplicate keys, other numbers and literals,
 * and text that is not UTF-8 are errors. */
struct Json {
	enum class Kind { null, integer, string, array, object };

	Kind kind = Kind::null;
	std::uint64_t integer = 0;
	std::string string;
	std::vector<Json> array;
	std::vector<std::pair<std::string, Json>> object;

	const Json *find(std::string_view key) const
	{
		for (const auto &member : object)
			if (member.first == key)
				return &member.second;
		return nullptr;
	}
};

/* The length of the well-formed UTF-8 character at `at`, or 0. */
std::size_t utf8Length(std::string_view text, std::size_t at) noexcept
{
	const auto byte = [&](std::size_t index) {
		return static_cast<unsigned char>(text[index]);
	};
	const unsigned char lead = byte(at);
	std::size_t length;
	std::uint32_t minimum;
	std::uint32_t code;
	if (lead >= 0xc2U && lead <= 0xdfU) {
		length = 2;
		minimum = 0x80;
		code = lead & 0x1fU;
	} else if (lead >= 0xe0U && lead <= 0xefU) {
		length = 3;
		minimum = 0x800;
		code = lead & 0x0fU;
	} else if (lead >= 0xf0U && lead <= 0xf4U) {
		length = 4;
		minimum = 0x10000;
		code = lead & 0x07U;
	} else {
		return 0;
	}
	if (at + length > text.size())
		return 0;
	for (std::size_t index = 1; index < length; ++index) {
		const unsigned char next = byte(at + index);
		if ((next & 0xc0U) != 0x80U)
			return 0;
		code = code << 6U | (next & 0x3fU);
	}
	if (code < minimum || code > 0x10ffffU ||
	    (code >= 0xd800U && code <= 0xdfffU))
		return 0;
	return length;
}

void appendUtf8(std::string &out, std::uint32_t code)
{
	if (code < 0x80U) {
		out += static_cast<char>(code);
	} else if (code < 0x800U) {
		out += static_cast<char>(0xc0U | code >> 6U);
		out += static_cast<char>(0x80U | (code & 0x3fU));
	} else if (code < 0x10000U) {
		out += static_cast<char>(0xe0U | code >> 12U);
		out += static_cast<char>(0x80U | (code >> 6U & 0x3fU));
		out += static_cast<char>(0x80U | (code & 0x3fU));
	} else {
		out += static_cast<char>(0xf0U | code >> 18U);
		out += static_cast<char>(0x80U | (code >> 12U & 0x3fU));
		out += static_cast<char>(0x80U | (code >> 6U & 0x3fU));
		out += static_cast<char>(0x80U | (code & 0x3fU));
	}
}

class JsonParser final {
public:
	JsonParser(std::string_view text, std::string_view what)
		: text_(text), what_(what)
	{
	}

	Json parse()
	{
		auto value = parseValue(0);
		skipSpace();
		if (position_ != text_.size())
			fail("unexpected text after the document");
		return value;
	}

private:
	[[noreturn]] void fail(const std::string &message) const
	{
		bad(what_, message);
	}

	void skipSpace()
	{
		while (position_ < text_.size() &&
		       (text_[position_] == ' ' || text_[position_] == '\n' ||
			text_[position_] == '\r' || text_[position_] == '\t'))
			++position_;
	}

	char peek()
	{
		skipSpace();
		if (position_ >= text_.size())
			fail("the document ends early");
		return text_[position_];
	}

	void expect(char character)
	{
		if (peek() != character)
			fail(std::string{"expected '"} + character + "'");
		++position_;
	}

	Json parseValue(unsigned int depth)
	{
		if (depth > maximumJsonDepth)
			fail("the document nests too deeply");
		Json value;
		const char first = peek();
		if (first == '{') {
			++position_;
			value.kind = Json::Kind::object;
			if (peek() == '}') {
				++position_;
				return value;
			}
			for (;;) {
				if (peek() != '"')
					fail("an object key must be a string");
				auto key = parseString();
				if (value.find(key) != nullptr)
					fail("duplicate key " + key);
				expect(':');
				auto member = parseValue(depth + 1U);
				value.object.emplace_back(std::move(key), std::move(member));
				if (peek() == ',') {
					++position_;
					continue;
				}
				expect('}');
				return value;
			}
		}
		if (first == '[') {
			++position_;
			value.kind = Json::Kind::array;
			if (peek() == ']') {
				++position_;
				return value;
			}
			for (;;) {
				value.array.push_back(parseValue(depth + 1U));
				if (peek() == ',') {
					++position_;
					continue;
				}
				expect(']');
				return value;
			}
		}
		if (first == '"') {
			value.kind = Json::Kind::string;
			value.string = parseString();
			return value;
		}
		if (first >= '0' && first <= '9') {
			value.kind = Json::Kind::integer;
			value.integer = parseInteger();
			return value;
		}
		if (text_.substr(position_, 4) == "null") {
			position_ += 4;
			return value;
		}
		fail("unexpected character in the document");
	}

	std::uint64_t parseInteger()
	{
		const auto begin = position_;
		std::uint64_t value = 0;
		while (position_ < text_.size() && text_[position_] >= '0' &&
		       text_[position_] <= '9') {
			const auto digit =
				static_cast<std::uint64_t>(text_[position_] - '0');
			if (value > (std::numeric_limits<std::uint64_t>::max() - digit) / 10U)
				fail("an integer is too large");
			value = value * 10U + digit;
			++position_;
		}
		if (position_ - begin > 1U && text_[begin] == '0')
			fail("an integer has a leading zero");
		if (position_ < text_.size() &&
		    (text_[position_] == '.' || text_[position_] == 'e' ||
		     text_[position_] == 'E'))
			fail("numbers must be non-negative integers");
		return value;
	}

	std::uint32_t parseHex4()
	{
		if (position_ + 4U > text_.size())
			fail("a string is not terminated");
		std::uint32_t value = 0;
		for (int index = 0; index < 4; ++index) {
			const char digit = text_[position_++];
			value <<= 4U;
			if (digit >= '0' && digit <= '9')
				value |= static_cast<std::uint32_t>(digit - '0');
			else if (digit >= 'a' && digit <= 'f')
				value |= static_cast<std::uint32_t>(digit - 'a' + 10);
			else if (digit >= 'A' && digit <= 'F')
				value |= static_cast<std::uint32_t>(digit - 'A' + 10);
			else
				fail("a \\u escape needs four hex digits");
		}
		return value;
	}

	std::string parseString()
	{
		++position_;
		std::string result;
		for (;;) {
			if (position_ >= text_.size())
				fail("a string is not terminated");
			const char character = text_[position_];
			const auto byte = static_cast<unsigned char>(character);
			if (character == '"') {
				++position_;
				return result;
			}
			if (byte < 0x20U)
				fail("a string has a control character");
			if (byte >= 0x80U) {
				const auto length = utf8Length(text_, position_);
				if (length == 0)
					fail("a string is not UTF-8");
				result.append(text_.substr(position_, length));
				position_ += length;
				continue;
			}
			++position_;
			if (character != '\\') {
				result.push_back(character);
				continue;
			}
			if (position_ >= text_.size())
				fail("a string is not terminated");
			const char escape = text_[position_++];
			switch (escape) {
			case '"':
			case '\\':
			case '/':
				result.push_back(escape);
				break;
			case 'b':
				result.push_back('\b');
				break;
			case 'f':
				result.push_back('\f');
				break;
			case 'n':
				result.push_back('\n');
				break;
			case 'r':
				result.push_back('\r');
				break;
			case 't':
				result.push_back('\t');
				break;
			case 'u': {
				auto code = parseHex4();
				if (code >= 0xdc00U && code <= 0xdfffU)
					fail("a string has a lone low surrogate");
				if (code >= 0xd800U && code <= 0xdbffU) {
					if (text_.substr(position_, 2) != "\\u")
						fail("a string has a lone high surrogate");
					position_ += 2;
					const auto low = parseHex4();
					if (low < 0xdc00U || low > 0xdfffU)
						fail("a string has a lone high surrogate");
					code = 0x10000U + ((code - 0xd800U) << 10U) +
					       (low - 0xdc00U);
				}
				appendUtf8(result, code);
				break;
			}
			default:
				fail("a string has an unsupported escape");
			}
		}
	}

	std::string_view text_;
	std::string_view what_;
	std::size_t position_ = 0;
};

constexpr std::string_view manifestWhat{"Android seeds manifest"};
constexpr std::string_view recordWhat{"Android seeds record"};

/* `object` is an object whose keys are all of `required` and any of
 * `optional`. */
void requireKeys(std::string_view what, const Json &object,
		 std::initializer_list<std::string_view> required,
		 const std::string &label,
		 std::initializer_list<std::string_view> optional = {})
{
	if (object.kind != Json::Kind::object)
		bad(what, label + " must be an object");
	for (const auto &member : object.object)
		if (std::find(required.begin(), required.end(), member.first) ==
			    required.end() &&
		    std::find(optional.begin(), optional.end(), member.first) ==
			    optional.end())
			bad(what, label + " has the unknown key " + member.first);
	for (const auto key : required)
		if (object.find(key) == nullptr)
			bad(what, label + " lacks " + std::string{key});
}

const std::string &stringOf(std::string_view what, const Json &object,
			    std::string_view key, const std::string &label)
{
	const auto *value = object.find(key);
	if (value == nullptr || value->kind != Json::Kind::string)
		bad(what, label + "'s " + std::string{key} + " must be a string");
	return value->string;
}

std::uint64_t integerOf(std::string_view what, const Json &object,
			std::string_view key, std::uint64_t maximum,
			const std::string &label)
{
	const auto *value = object.find(key);
	if (value == nullptr || value->kind != Json::Kind::integer)
		bad(what, label + "'s " + std::string{key} + " must be an integer");
	if (value->integer > maximum)
		bad(what, label + "'s " + std::string{key} + " is too large");
	return value->integer;
}

const std::vector<Json> &arrayOf(std::string_view what, const Json &object,
				 std::string_view key, const std::string &label)
{
	const auto *value = object.find(key);
	if (value == nullptr || value->kind != Json::Kind::array)
		bad(what, label + "'s " + std::string{key} + " must be an array");
	return value->array;
}

bool validName(std::string_view name) noexcept
{
	if (name.empty() || name.size() > maximumNameBytes)
		return false;
	return std::all_of(name.begin(), name.end(), [](char character) {
		return (character >= 'a' && character <= 'z') ||
		       (character >= 'A' && character <= 'Z') ||
		       (character >= '0' && character <= '9') ||
		       character == '.' || character == '_' || character == '-';
	});
}

bool lowerHex(std::string_view text, std::size_t length) noexcept
{
	return text.size() == length &&
	       std::all_of(text.begin(), text.end(), [](char character) {
		       return (character >= '0' && character <= '9') ||
			      (character >= 'a' && character <= 'f');
	       });
}

std::array<std::uint8_t, 32> digestOf(std::string_view text)
{
	std::array<std::uint8_t, 32> digest{};
	const auto nibble = [](char character) {
		return static_cast<std::uint8_t>(character <= '9' ? character - '0'
								  : character - 'a' + 10);
	};
	for (std::size_t index = 0; index < digest.size(); ++index)
		digest[index] = static_cast<std::uint8_t>(
			nibble(text[2 * index]) << 4U | nibble(text[2 * index + 1]));
	return digest;
}

std::string_view lastComponent(std::string_view path) noexcept
{
	const auto slash = path.rfind('/');
	return slash == std::string_view::npos ? path : path.substr(slash + 1);
}

std::string_view parentOf(std::string_view path) noexcept
{
	const auto slash = path.rfind('/');
	return slash == std::string_view::npos ? std::string_view{}
					       : path.substr(0, slash);
}

/* Whether `inner` is `outer` or lies below it. */
bool within(std::string_view inner, std::string_view outer) noexcept
{
	return inner == outer ||
	       (inner.size() > outer.size() && inner.starts_with(outer) &&
		inner[outer.size()] == '/');
}

void requirePath(std::string_view path, const std::string &label)
{
	if (path.empty() || path.size() > maximumPathBytes ||
	    !uml::files::valid_guest_path(path))
		bad(manifestWhat, label + " has an invalid path");
	for (std::size_t start = 0; start <= path.size();) {
		const auto end = std::min(path.find('/', start), path.size());
		if (end - start > maximumComponentBytes)
			bad(manifestWhat, label + " has a name over 255 bytes");
		start = end + 1;
	}
}

SeedEntry parseEntry(const Json &value, bool parent, const std::string &label)
{
	if (value.kind != Json::Kind::object)
		bad(manifestWhat, label + " must be an object");
	SeedEntry entry;
	const auto &type = stringOf(manifestWhat, value, "type", label);
	if (type == "directory")
		entry.type = SeedEntryType::directory;
	else if (type == "file" && !parent)
		entry.type = SeedEntryType::file;
	else
		bad(manifestWhat, label + " has the type " + type);
	if (entry.type == SeedEntryType::file)
		requireKeys(manifestWhat, value,
			    {"path", "type", "mode", "uid", "gid", "label", "size",
			     "sha256"},
			    label);
	else
		requireKeys(manifestWhat, value,
			    {"path", "type", "mode", "uid", "gid", "label"}, label);
	entry.path = stringOf(manifestWhat, value, "path", label);
	requirePath(entry.path, label);
	const auto &mode = stringOf(manifestWhat, value, "mode", label);
	if (mode.size() != 4 ||
	    !std::all_of(mode.begin(), mode.end(), [](char character) {
		    return character >= '0' && character <= '7';
	    }))
		bad(manifestWhat, label + "'s mode must be four octal digits");
	for (const char digit : mode)
		entry.mode = entry.mode << 3U | static_cast<std::uint32_t>(digit - '0');
	entry.uid = static_cast<std::uint32_t>(
		integerOf(manifestWhat, value, "uid", maximumOwner, label));
	entry.gid = static_cast<std::uint32_t>(
		integerOf(manifestWhat, value, "gid", maximumOwner, label));
	entry.label = stringOf(manifestWhat, value, "label", label);
	if (entry.label.empty() || entry.label.size() > maximumLabelBytes ||
	    !std::all_of(entry.label.begin(), entry.label.end(), [](char character) {
		    return character > ' ' && character < 0x7f;
	    }))
		bad(manifestWhat, label + " has an invalid label");
	if (entry.type == SeedEntryType::file) {
		entry.size = integerOf(manifestWhat, value, "size",
				       std::numeric_limits<std::int64_t>::max(), label);
		const auto &digest = stringOf(manifestWhat, value, "sha256", label);
		if (!lowerHex(digest, 64))
			bad(manifestWhat,
			    label + "'s sha256 must be 64 lowercase hex digits");
		entry.sha256 = digestOf(digest);
	}
	return entry;
}

Seed parseSeed(const Json &value, std::size_t index)
{
	std::string label = "seed " + std::to_string(index);
	requireKeys(manifestWhat, value,
		    {"name", "kind", "path", "version", "parents", "entries"}, label,
		    {"condition"});
	Seed seed;
	seed.name = stringOf(manifestWhat, value, "name", label);
	if (!validName(seed.name))
		bad(manifestWhat, label + " has an invalid name");
	label = "seed " + seed.name;
	const auto &kind = stringOf(manifestWhat, value, "kind", label);
	if (kind == "package")
		seed.kind = SeedKind::package;
	else if (kind == "file")
		seed.kind = SeedKind::file;
	else
		bad(manifestWhat, label + " has the kind " + kind);
	seed.path = stringOf(manifestWhat, value, "path", label);
	requirePath(seed.path, label);
	if (lastComponent(seed.path).size() > maximumUnitNameBytes)
		bad(manifestWhat, label + "'s unit name is over 240 bytes");
	seed.version = stringOf(manifestWhat, value, "version", label);
	if (!lowerHex(seed.version, 64))
		bad(manifestWhat, label + "'s version must be 64 lowercase hex digits");
	if (value.find("condition") != nullptr) {
		const auto &condition = stringOf(manifestWhat, value, "condition", label);
		if (condition == "root")
			seed.condition = SeedCondition::root;
		else if (condition == "development")
			seed.condition = SeedCondition::development;
		else
			bad(manifestWhat, label + " has the condition " + condition);
	}

	/* The parents are exactly the unit's ancestors, outermost first. */
	std::vector<std::string_view> ancestors;
	for (auto above = parentOf(seed.path); !above.empty(); above = parentOf(above))
		ancestors.insert(ancestors.begin(), above);
	const auto &parents = arrayOf(manifestWhat, value, "parents", label);
	if (parents.size() != ancestors.size())
		bad(manifestWhat, label + "'s parents are not the unit's ancestors");
	for (std::size_t at = 0; at < parents.size(); ++at) {
		auto parent = parseEntry(parents[at], true,
					 label + "'s parent " + std::to_string(at));
		if (parent.path != ancestors[at])
			bad(manifestWhat,
			    label + "'s parents are not the unit's ancestors");
		seed.parents.push_back(std::move(parent));
	}

	const auto &entries = arrayOf(manifestWhat, value, "entries", label);
	if (entries.empty())
		bad(manifestWhat, label + " has no entries");
	std::set<std::string, std::less<>> seen;
	std::set<std::string, std::less<>> directories;
	for (std::size_t at = 0; at < entries.size(); ++at) {
		const auto entryLabel = label + "'s entry " + std::to_string(at);
		auto entry = parseEntry(entries[at], false, entryLabel);
		if (at == 0) {
			if (entry.path != seed.path)
				bad(manifestWhat,
				    label + "'s first entry is not its unit");
		} else if (!within(entry.path, seed.path) ||
			   !directories.contains(parentOf(entry.path))) {
			bad(manifestWhat,
			    entryLabel + " is not in a directory of the unit listed "
					 "before it");
		}
		if (!seen.insert(entry.path).second)
			bad(manifestWhat, entryLabel + " repeats a path");
		if (entry.type == SeedEntryType::directory)
			directories.insert(entry.path);
		seed.entries.push_back(std::move(entry));
	}
	if (seed.kind == SeedKind::package &&
	    (seed.path != std::string{packageUnitPrefix} + seed.name ||
	     seed.entries.front().type != SeedEntryType::directory))
		bad(manifestWhat, label + "'s unit must be the directory " +
				  std::string{packageUnitPrefix} + seed.name);
	if (seed.kind == SeedKind::file &&
	    (seed.entries.size() != 1 ||
	     seed.entries.front().type != SeedEntryType::file))
		bad(manifestWhat, label + " must be one regular file");
	return seed;
}

bool sameAttributes(const SeedEntry &left, const SeedEntry &right) noexcept
{
	return left.type == right.type && left.mode == right.mode &&
	       left.uid == right.uid && left.gid == right.gid &&
	       left.label == right.label;
}

/* A regular file opened without following a link and checked on the
 * descriptor. */
std::string readSmallFile(const std::filesystem::path &path, std::size_t limit,
			  std::string_view what)
{
	const Descriptor descriptor{
		open(path.c_str(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC)};
	if (descriptor.get() < 0) {
		if (errno == ELOOP || errno == ENOENT)
			bad(what, path.string() + " is not a regular file");
		failWith(errno, "cannot open " + path.string());
	}
	struct stat details {};
	if (fstat(descriptor.get(), &details) != 0)
		failWith(errno, "cannot inspect " + path.string());
	if (!S_ISREG(details.st_mode))
		bad(what, path.string() + " is not a regular file");
	if (static_cast<std::uint64_t>(details.st_size) > limit)
		bad(what, path.string() + " is too large");
	std::string text(static_cast<std::size_t>(details.st_size), '\0');
	std::size_t done = 0;
	while (done < text.size()) {
		const auto count = pread(descriptor.get(), text.data() + done,
					 text.size() - done, static_cast<off_t>(done));
		if (count < 0 && errno == EINTR)
			continue;
		if (count <= 0)
			failWith(count < 0 ? errno : EIO, "cannot read " + path.string());
		done += static_cast<std::size_t>(count);
	}
	return text;
}

std::map<std::string, std::string> parseRecord(std::string_view text)
{
	const auto document = JsonParser{text, recordWhat}.parse();
	requireKeys(recordWhat, document, {"format", "seeds"}, "the record");
	if (integerOf(recordWhat, document, "format",
		      std::numeric_limits<std::uint64_t>::max(), "the record") !=
	    recordFormat)
		bad(recordWhat, "unknown format");
	const auto *seeds = document.find("seeds");
	if (seeds->kind != Json::Kind::object)
		bad(recordWhat, "the record's seeds must be an object");
	std::map<std::string, std::string> record;
	for (const auto &[name, version] : seeds->object) {
		if (!validName(name) || version.kind != Json::Kind::string ||
		    !lowerHex(version.string, 64))
			bad(recordWhat, "the record names an invalid seed or version");
		record.emplace(name, version.string);
	}
	return record;
}

void flushDirectory(const std::filesystem::path &directory)
{
	const Descriptor descriptor{
		open(directory.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC)};
	if (descriptor.get() >= 0)
		(void)fsync(descriptor.get());
}

/* A host name that no guest name has in `form` and that no case or
 * normalization mapping joins with one, so a name the host owns: in the
 * utf8 form the escapes of the bytes of U+00B7, which that form writes as
 * the character itself, and in the caseless form the character itself, since
 * that form escapes every byte from 0x80 up. */
std::string_view ownedPrefix(NameForm form) noexcept
{
	return form == NameForm::utf8 ? std::string_view{"\xef\x9f\x82\xef\x9e\xb7"}
				      : std::string_view{"\xc2\xb7"};
}

constexpr std::string_view stagingNew{"seed.new."};
constexpr std::string_view stagingOld{"seed.old."};

enum class UnitState { absent, marked, other, blocked };

struct Unit {
	UnitState state = UnitState::absent;
	std::string mark;
	struct stat details {};
};

/* The longest mark the host writes: a name, a version, and a file's
 * modification time in nanoseconds and size. */
constexpr std::size_t maximumMarkBytes = maximumNameBytes + 64 + 2 * 20 + 3;

/* The mark of a unit as it is now: `<name> <version>`, and for a regular
 * file also its modification time in nanoseconds and its size, so that a file
 * the guest rewrote in place, which keeps its attributes, is no longer the
 * file the host placed. */
std::string markText(std::string_view name, std::string_view version,
		     const struct stat &details)
{
	auto text = std::string{name} + " " + std::string{version};
	if (S_ISREG(details.st_mode)) {
		const auto nanoseconds =
			static_cast<std::int64_t>(details.st_mtimespec.tv_sec) *
				1'000'000'000 +
			details.st_mtimespec.tv_nsec;
		text += " " + std::to_string(nanoseconds) + " " +
			std::to_string(details.st_size);
	}
	return text;
}

void renameExclusive(const std::filesystem::path &from,
		     const std::filesystem::path &to)
{
	if (renamex_np(from.c_str(), to.c_str(), RENAME_EXCL) == 0)
		return;
	if (errno != ENOTSUP && errno != EINVAL)
		failWith(errno, "cannot rename " + from.string() + " to " +
					to.string());
	/* A file system without exclusive renames: nothing else uses the data
	 * folder meanwhile. */
	struct stat details {};
	if (lstat(to.c_str(), &details) == 0)
		failWith(EEXIST, "cannot rename " + from.string() + " to " +
					 to.string());
	if (rename(from.c_str(), to.c_str()) != 0)
		failWith(errno, "cannot rename " + from.string() + " to " +
					to.string());
}

/* Removes `path` and everything below it, if it is there. */
void removeTree(const std::filesystem::path &path)
{
	std::error_code error;
	(void)std::filesystem::remove_all(path, error);
	if (error)
		throw std::filesystem::filesystem_error("cannot remove", path, error);
}

class Placer final {
public:
	Placer(std::filesystem::path release, std::filesystem::path data,
	       NameForm form, bool clone, SeedPlacement &result)
		: files_(std::move(release) / releaseSeeds / seedFilesDirectory),
		  data_(std::move(data)), form_(form), clone_(clone),
		  result_(result)
	{
	}

	/* Puts back a unit that a cut-short replacement renamed aside and
	 * removes every other entry under a staging name, in each directory
	 * that holds a unit or a parent of the manifest. */
	void recoverLeftovers(const SeedManifest &manifest)
	{
		std::set<std::string> directories;
		for (const auto &seed : manifest.seeds) {
			directories.emplace(parentOf(seed.path));
			for (const auto &parent : seed.parents)
				directories.emplace(parentOf(parent.path));
		}
		for (const auto &directory : directories)
			recoverIn(directory.empty() ? data_ : hostPath(directory));
	}

	SeedOutcome place(const Seed &seed, std::map<std::string, std::string> &record)
	{
		const auto found = record.find(seed.name);
		if (found != record.end() && found->second == seed.version)
			return SeedOutcome::current;
		const auto unitPath = hostPath(seed.path);
		const auto unit = inspect(unitPath);
		auto outcome = SeedOutcome::current;
		if (unit.state == UnitState::blocked) {
			outcome = SeedOutcome::blocked;
		} else if (found == record.end()) {
			if (unit.state == UnitState::absent)
				outcome = SeedOutcome::placed;
			else if (unit.state == UnitState::marked &&
				 unit.mark.starts_with(seed.name + " "))
				outcome = SeedOutcome::replaced;
			else
				outcome = SeedOutcome::keptGuests;
		} else if (unit.state == UnitState::marked &&
			   unit.mark == markText(seed.name, found->second, unit.details)) {
			/* The unit the host placed, and for a file one unchanged
			 * since. */
			outcome = SeedOutcome::replaced;
		} else {
			outcome = SeedOutcome::keptChanged;
		}
		if (outcome == SeedOutcome::placed && !makeParents(seed))
			outcome = SeedOutcome::blocked;
		if (outcome == SeedOutcome::placed || outcome == SeedOutcome::replaced)
			install(seed, unitPath, outcome == SeedOutcome::replaced);
		record[seed.name] = seed.version;
		writeRecord(record);
		return outcome;
	}

private:
	/* The host path of a guest path below /data. */
	std::filesystem::path hostPath(std::string_view guest) const
	{
		return checked(data_ / uml::files::host_form(guest, form_));
	}

	static std::filesystem::path checked(std::filesystem::path path)
	{
		if (path.native().size() >= PATH_MAX)
			bad(manifestWhat, "the host path " + path.string() +
					  " is too long");
		return path;
	}

	std::filesystem::path staging(const std::filesystem::path &unit,
				      std::string_view role) const
	{
		return checked(unit.parent_path() /
			       (std::string{ownedPrefix(form_)} + std::string{role} +
				unit.filename().string()));
	}

	void recoverIn(const std::filesystem::path &directory)
	{
		struct stat details {};
		if (lstat(directory.c_str(), &details) != 0 || !S_ISDIR(details.st_mode))
			return;
		const auto prefix = std::string{ownedPrefix(form_)};
		std::vector<std::string> old;
		std::vector<std::string> other;
		std::error_code error;
		for (std::filesystem::directory_iterator it{directory, error}, end;
		     !error && it != end; it.increment(error)) {
			const auto name = it->path().filename().string();
			if (!name.starts_with(prefix))
				continue;
			if (std::string_view{name}.substr(prefix.size()).starts_with(stagingOld))
				old.push_back(name);
			else
				other.push_back(name);
		}
		if (error)
			throw std::filesystem::filesystem_error("cannot list", directory,
								error);
		for (const auto &name : old) {
			const auto unit = directory /
				name.substr(prefix.size() + stagingOld.size());
			if (!unit.filename().empty() &&
			    lstat(unit.c_str(), &details) != 0 && errno == ENOENT)
				renameExclusive(directory / name, unit);
			else
				removeTree(directory / name);
		}
		for (const auto &name : other)
			removeTree(directory / name);
		if (!old.empty() || !other.empty())
			flushDirectory(directory);
	}

	static Unit inspect(const std::filesystem::path &path)
	{
		struct stat details {};
		if (lstat(path.c_str(), &details) != 0) {
			if (errno == ENOENT)
				return {UnitState::absent, {}, {}};
			if (errno == ENOTDIR)
				return {UnitState::blocked, {}, {}};
			failWith(errno, "cannot inspect " + path.string());
		}
		const std::string attribute{seedMarkAttribute};
		const auto size = getxattr(path.c_str(), attribute.c_str(), nullptr, 0,
					   0, XATTR_NOFOLLOW);
		if (size < 0) {
			if (errno == ENOATTR)
				return {UnitState::other, {}, details};
			failWith(errno, "cannot read the seed mark of " + path.string());
		}
		/* A mark longer than any the host writes is not the host's. */
		if (static_cast<std::size_t>(size) > maximumMarkBytes)
			return {UnitState::other, {}, details};
		std::string mark(static_cast<std::size_t>(size), '\0');
		const auto read = getxattr(path.c_str(), attribute.c_str(), mark.data(),
					   mark.size(), 0, XATTR_NOFOLLOW);
		if (read < 0)
			failWith(errno, "cannot read the seed mark of " + path.string());
		mark.resize(static_cast<std::size_t>(read));
		return {UnitState::marked, std::move(mark), details};
	}

	/* Makes each missing directory above the unit with its attributes;
	 * false when one is there and is no directory. */
	bool makeParents(const Seed &seed)
	{
		for (const auto &parent : seed.parents) {
			const auto path = hostPath(parent.path);
			struct stat details {};
			if (lstat(path.c_str(), &details) == 0) {
				if (!S_ISDIR(details.st_mode))
					return false;
				continue;
			}
			if (errno == ENOTDIR)
				return false;
			if (errno != ENOENT)
				failWith(errno, "cannot inspect " + path.string());
			const auto building = staging(path, stagingNew);
			removeTree(building);
			try {
				makeDirectory(building, parent);
				renameExclusive(building, path);
			} catch (...) {
				std::error_code ignored;
				(void)std::filesystem::remove_all(building, ignored);
				throw;
			}
			flushDirectory(path.parent_path());
		}
		return true;
	}

	/* Builds the unit beside its place under a staging name, marks it and
	 * renames it in; a replacement renames the old unit aside first and
	 * removes it last. */
	void install(const Seed &seed, const std::filesystem::path &unit, bool replace)
	{
		const auto building = staging(unit, stagingNew);
		removeTree(building);
		try {
			for (const auto &entry : seed.entries) {
				const auto path = entry.path == seed.path ? building :
					checked(building /
						uml::files::host_form(
							std::string_view{entry.path}.substr(
								seed.path.size() + 1),
							form_));
				if (entry.type == SeedEntryType::directory)
					makeDirectory(path, entry);
				else
					placeFile(entry, path);
			}
			struct stat built {};
			if (lstat(building.c_str(), &built) != 0)
				failWith(errno, "cannot inspect " + building.string());
			/* Neither the mark nor the renames change the times. */
			const auto mark = markText(seed.name, seed.version, built);
			const std::string attribute{seedMarkAttribute};
			if (setxattr(building.c_str(), attribute.c_str(), mark.data(),
				     mark.size(), 0, XATTR_NOFOLLOW) != 0)
				failWith(errno, "cannot mark " + building.string());
			if (!replace) {
				renameExclusive(building, unit);
			} else {
				const auto aside = staging(unit, stagingOld);
				removeTree(aside);
				renameExclusive(unit, aside);
				renameExclusive(building, unit);
				flushDirectory(unit.parent_path());
				/* What cannot be removed now is a leftover the next
				 * placement removes. */
				std::error_code ignored;
				(void)std::filesystem::remove_all(aside, ignored);
			}
		} catch (...) {
			std::error_code ignored;
			(void)std::filesystem::remove_all(building, ignored);
			throw;
		}
		flushDirectory(unit.parent_path());
	}

	static void setGuestAttributes(int descriptor, const SeedEntry &entry,
				       const std::filesystem::path &path)
	{
		const auto metadata = uml::files::encode_metadata({
			.mode = static_cast<std::uint32_t>(
				entry.type == SeedEntryType::directory ? S_IFDIR : S_IFREG) |
				entry.mode,
			.uid = entry.uid,
			.gid = entry.gid,
			.rdev = 0,
		});
		const std::string stat{uml::files::guest_metadata_attribute};
		if (fsetxattr(descriptor, stat.c_str(), metadata.data(),
			      metadata.size(), 0, 0) != 0)
			failWith(errno, "cannot set the guest metadata of " +
						path.string());
		/* As the guest's kernel and restorecon write a context: with its
		 * terminating NUL. */
		const auto label = std::string{uml::files::guest_attribute_prefix} +
				   std::string{selinuxAttribute};
		if (fsetxattr(descriptor, label.c_str(), entry.label.c_str(),
			      entry.label.size() + 1, 0, 0) != 0)
			failWith(errno, "cannot set the label of " + path.string());
	}

	static void makeDirectory(const std::filesystem::path &path,
				  const SeedEntry &entry)
	{
		if (mkdir(path.c_str(), hostDirectoryMode) != 0)
			failWith(errno, "cannot make " + path.string());
		Descriptor descriptor{open(path.c_str(),
			O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)};
		if (descriptor.get() < 0)
			failWith(errno, "cannot open " + path.string());
		setGuestAttributes(descriptor.get(), entry, path);
		descriptor.closeChecked("cannot close " + path.string());
	}

	/* Copies the bytes of `source` to the new file `destination`. */
	static void copyBytes(const std::filesystem::path &source,
			      const std::filesystem::path &destination)
	{
		const Descriptor from{
			open(source.c_str(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC)};
		if (from.get() < 0)
			failWith(errno, "cannot open " + source.string());
		Descriptor to{open(destination.c_str(),
			O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
			hostFileMode)};
		if (to.get() < 0)
			failWith(errno, "cannot make " + destination.string());
		std::vector<char> buffer(copyChunk);
		for (;;) {
			const auto count = read(from.get(), buffer.data(), buffer.size());
			if (count < 0 && errno == EINTR)
				continue;
			if (count < 0)
				failWith(errno, "cannot read " + source.string());
			if (count == 0)
				break;
			std::size_t written = 0;
			while (written < static_cast<std::size_t>(count)) {
				const auto done = write(to.get(), buffer.data() + written,
					static_cast<std::size_t>(count) - written);
				if (done < 0 && errno == EINTR)
					continue;
				if (done <= 0)
					failWith(done < 0 ? errno : EIO,
						 "cannot write " + destination.string());
				written += static_cast<std::size_t>(done);
			}
		}
		to.closeChecked("cannot close " + destination.string());
	}

	/* Copies `source` to the new file `destination`: a clone where
	 * copyfile(3) can make one, and its copy of the data where it cannot.
	 * COPYFILE_CLONE takes the source's extended attributes, mode, flags
	 * and times as well, which takeOnlyBytes drops. A copyfile that fails is
	 * followed by a copy of the bytes. True for a clone. */
	bool copyFrom(const std::filesystem::path &source,
		      const std::filesystem::path &destination) const
	{
		if (clone_) {
			const auto state = copyfile_state_alloc();
			if (state == nullptr)
				failWith(ENOMEM, "cannot copy " + source.string());
			const int copied = copyfile(source.c_str(), destination.c_str(),
						    state, COPYFILE_CLONE);
			bool cloned = false;
			(void)copyfile_state_get(state, COPYFILE_STATE_WAS_CLONED,
						 &cloned);
			(void)copyfile_state_free(state);
			if (copied == 0)
				return cloned;
			removeTree(destination);
		}
		copyBytes(source, destination);
		return false;
	}

	/* What a copy keeps of the source besides its bytes is removed: its
	 * user flags, its mode, its times and every extended attribute it
	 * lists. A clone of a compressed file stays compressed: its compression
	 * flag and attributes, which list only with XATTR_SHOWCOMPRESSION, hold
	 * its bytes. The file's times are the placement's, so that a file
	 * replaced by one of the same release time still looks changed to the
	 * guest (PackageManager compares an APK's modification time). */
	static void takeOnlyBytes(int descriptor, const std::filesystem::path &path)
	{
		struct stat details {};
		if (fstat(descriptor, &details) != 0)
			failWith(errno, "cannot inspect " + path.string());
		const auto flags = details.st_flags &
			~static_cast<decltype(details.st_flags)>(UF_SETTABLE & ~UF_COMPRESSED);
		if (flags != details.st_flags && fchflags(descriptor, flags) != 0)
			failWith(errno, "cannot clear the flags of " + path.string());
		if (fchmod(descriptor, hostFileMode) != 0)
			failWith(errno, "cannot set the mode of " + path.string());
		const std::array<timespec, 2> now{{{0, UTIME_NOW}, {0, UTIME_NOW}}};
		if (futimens(descriptor, now.data()) != 0)
			failWith(errno, "cannot set the times of " + path.string());
		const auto size = flistxattr(descriptor, nullptr, 0, 0);
		if (size < 0)
			failWith(errno, "cannot list the attributes of " + path.string());
		if (size == 0)
			return;
		std::string names(static_cast<std::size_t>(size), '\0');
		const auto listed = flistxattr(descriptor, names.data(), names.size(), 0);
		if (listed < 0)
			failWith(errno, "cannot list the attributes of " + path.string());
		names.resize(static_cast<std::size_t>(listed));
		for (std::size_t start = 0; start < names.size();) {
			const auto end = std::min(names.find('\0', start), names.size());
			const auto name = names.substr(start, end - start);
			start = end + 1;
			/* The system may keep its own attributes (provenance); the
			 * guest sees only Kernarium's, which must all go. */
			if (fremovexattr(descriptor, name.c_str(), 0) != 0 &&
			    errno != ENOATTR && name.starts_with("com.kernarium."))
				failWith(errno, "cannot remove " + name + " from " +
							path.string());
		}
	}

	static void verify(int descriptor, const SeedEntry &entry,
			   const std::filesystem::path &path)
	{
		struct stat details {};
		if (fstat(descriptor, &details) != 0)
			failWith(errno, "cannot inspect " + path.string());
		if (!S_ISREG(details.st_mode) ||
		    static_cast<std::uint64_t>(details.st_size) != entry.size)
			bad(manifestWhat, entry.path + " is not of its listed size");
		CC_SHA256_CTX context;
		CC_SHA256_Init(&context);
		std::vector<std::uint8_t> buffer(copyChunk);
		std::uint64_t done = 0;
		while (done < entry.size) {
			const auto count = pread(descriptor, buffer.data(), buffer.size(),
						 static_cast<off_t>(done));
			if (count < 0 && errno == EINTR)
				continue;
			if (count <= 0)
				failWith(count < 0 ? errno : EIO,
					 "cannot read " + path.string());
			CC_SHA256_Update(&context, buffer.data(),
					 static_cast<CC_LONG>(count));
			done += static_cast<std::uint64_t>(count);
		}
		std::array<std::uint8_t, CC_SHA256_DIGEST_LENGTH> digest{};
		CC_SHA256_Final(digest.data(), &context);
		if (!std::equal(digest.begin(), digest.end(), entry.sha256.begin()))
			bad(manifestWhat, entry.path + " does not match its sha256");
	}

	void placeFile(const SeedEntry &entry, const std::filesystem::path &path)
	{
		const auto source = files_ / entry.path;
		struct stat details {};
		if (lstat(source.c_str(), &details) != 0 || !S_ISREG(details.st_mode))
			bad(manifestWhat, "the release has no regular file " +
					  source.string());
		if (static_cast<std::uint64_t>(details.st_size) != entry.size)
			bad(manifestWhat, source.string() + " is not of its listed size");
		const bool cloned = copyFrom(source, path);
		Descriptor descriptor{
			open(path.c_str(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC)};
		if (descriptor.get() < 0)
			failWith(errno, "cannot open " + path.string());
		takeOnlyBytes(descriptor.get(), path);
		verify(descriptor.get(), entry, path);
		setGuestAttributes(descriptor.get(), entry, path);
		if (fsync(descriptor.get()) != 0)
			failWith(errno, "cannot flush " + path.string());
		descriptor.closeChecked("cannot close " + path.string());
		++(cloned ? result_.filesCloned : result_.filesCopied);
	}

	void writeRecord(const std::map<std::string, std::string> &record)
	{
		const auto text = seedRecordText(record);
		const std::string attribute{seedRecordAttribute};
		if (setxattr(data_.c_str(), attribute.c_str(), text.data(), text.size(),
			     0, XATTR_NOFOLLOW) != 0)
			failWith(errno, "cannot write the seeds record of " +
						data_.string());
	}

	std::filesystem::path files_;
	std::filesystem::path data_;
	NameForm form_;
	bool clone_;
	SeedPlacement &result_;
};

} // namespace

SeedManifest parseSeedManifest(std::string_view text)
{
	if (text.size() > maximumManifestBytes)
		bad(manifestWhat, "the manifest is too large");
	const auto document = JsonParser{text, manifestWhat}.parse();
	requireKeys(manifestWhat, document, {"format", "seeds"}, "the manifest");
	if (integerOf(manifestWhat, document, "format",
		      std::numeric_limits<std::uint64_t>::max(),
		      "the manifest") != manifestFormat)
		bad(manifestWhat, "unknown format");
	const auto &seeds = arrayOf(manifestWhat, document, "seeds", "the manifest");
	if (seeds.size() > maximumSeeds)
		bad(manifestWhat, "too many seeds");
	SeedManifest manifest;
	std::set<std::string, std::less<>> names;
	std::map<std::string, SeedEntry, std::less<>> parents;
	std::size_t entries = 0;
	for (std::size_t index = 0; index < seeds.size(); ++index) {
		auto seed = parseSeed(seeds[index], index);
		if (!names.insert(seed.name).second)
			bad(manifestWhat, "the name " + seed.name + " repeats");
		entries += seed.entries.size() + seed.parents.size();
		if (entries > maximumEntries)
			bad(manifestWhat, "too many entries");
		for (const auto &other : manifest.seeds)
			if (within(seed.path, other.path) || within(other.path, seed.path))
				bad(manifestWhat, "the units of " + other.name + " and " +
						  seed.name + " overlap");
		for (const auto &parent : seed.parents) {
			const auto [known, added] = parents.emplace(parent.path, parent);
			if (!added && !sameAttributes(known->second, parent))
				bad(manifestWhat, "seeds give the directory " + parent.path +
						  " different attributes");
		}
		manifest.seeds.push_back(std::move(seed));
	}
	return manifest;
}

std::optional<SeedManifest> readSeedManifest(const std::filesystem::path &release)
{
	const auto directory = release / releaseSeeds;
	struct stat details {};
	if (lstat(directory.c_str(), &details) != 0) {
		if (errno == ENOENT)
			return std::nullopt;
		failWith(errno, "cannot inspect " + directory.string());
	}
	if (!S_ISDIR(details.st_mode))
		bad(manifestWhat, directory.string() + " is not a directory");
	return parseSeedManifest(readSmallFile(directory / seedsManifestName,
					       maximumManifestBytes, manifestWhat));
}

std::map<std::string, std::string> readSeedRecord(
	const std::filesystem::path &dataFolder)
{
	const std::string attribute{seedRecordAttribute};
	for (;;) {
		const auto size = getxattr(dataFolder.c_str(), attribute.c_str(),
					   nullptr, 0, 0, XATTR_NOFOLLOW);
		if (size < 0) {
			if (errno == ENOATTR)
				return {};
			failWith(errno, "cannot read the seeds record of " +
						dataFolder.string());
		}
		if (static_cast<std::size_t>(size) > maximumRecordBytes)
			bad(recordWhat, "the record is too large");
		std::string text(static_cast<std::size_t>(size), '\0');
		const auto read = getxattr(dataFolder.c_str(), attribute.c_str(),
					   text.data(), text.size(), 0, XATTR_NOFOLLOW);
		if (read < 0 && errno == ERANGE)
			continue;
		if (read < 0)
			failWith(errno, "cannot read the seeds record of " +
						dataFolder.string());
		text.resize(static_cast<std::size_t>(read));
		return parseRecord(text);
	}
}

std::string seedRecordText(const std::map<std::string, std::string> &record)
{
	/* Names and versions need no escapes (validName, lowerHex). */
	std::string text = "{\"format\":" + std::to_string(recordFormat) +
			   ",\"seeds\":{";
	bool first = true;
	for (const auto &[name, version] : record) {
		if (!first)
			text += ',';
		first = false;
		text += '"' + name + "\":\"" + version + '"';
	}
	return text + "}}";
}

std::string_view seedOutcomeText(SeedOutcome outcome) noexcept
{
	switch (outcome) {
	case SeedOutcome::current:
		return "is current";
	case SeedOutcome::placed:
		return "is placed";
	case SeedOutcome::replaced:
		return "is replaced with the release's version";
	case SeedOutcome::keptGuests:
		return "is left as the guest made it";
	case SeedOutcome::keptChanged:
		return "is left as the user deleted or updated it";
	case SeedOutcome::blocked:
		return "is not placed: a folder above it is not a folder";
	}
	return "is unknown";
}

SeedPlacement placeSeeds(const std::filesystem::path &release,
			 const std::filesystem::path &dataFolder,
			 const SeedOptions &options)
{
	const auto manifest = readSeedManifest(release);
	if (!manifest)
		return {};
	const Descriptor data{open(dataFolder.c_str(),
		O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)};
	if (data.get() < 0)
		failWith(errno, "cannot open the Android data folder " +
					dataFolder.string());
	const auto form = options.nameForm.value_or(
		uml::files::share_name_form(data.get()));
	if (form != NameForm::utf8 && form != NameForm::caseless)
		throw std::invalid_argument(
			"Android seeds are placed only in an escaping name form");
	SeedPlacement result;
	result.carried = true;
	std::map<std::string, std::string> record;
	try {
		record = readSeedRecord(dataFolder);
	} catch (const std::invalid_argument &) {
		result.recordReplaced = true;
	}
	Placer placer{release, dataFolder, form, options.clone, result};
	placer.recoverLeftovers(*manifest);
	for (const auto &seed : manifest->seeds) {
		/* A seed whose condition this start does not meet is not part
		 * of it: not placed, replaced or recorded, its unit left as it
		 * is. */
		if ((seed.condition == SeedCondition::root && !options.root) ||
		    (seed.condition == SeedCondition::development &&
		     !options.development))
			continue;
		result.seeds.push_back({seed.name, placer.place(seed, record)});
	}
	return result;
}

} // namespace uml::android
