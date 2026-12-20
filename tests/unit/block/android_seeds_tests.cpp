// SPDX-License-Identifier: GPL-2.0-or-later

/* The seeds a release places in a guest's data folder (docs/android-seeds.md):
 * the manifest's strict parser, each row of the placement table, the host's
 * own attributes and the guest's metadata and labels on what it places, the
 * recovery of a placement a start cut short, the erase that makes the next
 * start place every seed again, both darwinfs name forms, and the copy of a
 * release file with and without a clone. */

#include "android_boot.hpp"
#include "android_folders.hpp"
#include "android_seeds.hpp"
#include "host_form.hpp"
#include "require.hpp"
#include "scratch_directory.hpp"

#include <CommonCrypto/CommonDigest.h>
#include <fcntl.h>
#include <sys/attr.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <map>
#include <optional>
#include <set>
#include <stdexcept>
#include <string>
#include <string_view>
#include <vector>

namespace {

namespace android = uml::android;
namespace files = uml::files;
namespace fs = std::filesystem;
using uml::testing::require;
using uml::testing::requireSyscall;
using uml::testing::requireThrows;
using android::SeedOutcome;

const std::string versionA(64, 'a');
const std::string versionB(64, 'b');
const std::string versionC(64, 'c');
constexpr std::string_view apkLabel{"u:object_r:apk_data_file:s0"};
constexpr std::string_view adbLabel{"u:object_r:adb_data_file:s0"};

void writeText(const fs::path &path, std::string_view text)
{
	fs::create_directories(path.parent_path());
	std::FILE *file = std::fopen(path.c_str(), "wb");
	require(file != nullptr);
	require(std::fwrite(text.data(), 1, text.size(), file) == text.size());
	require(std::fclose(file) == 0);
}

std::string readText(const fs::path &path)
{
	std::FILE *file = std::fopen(path.c_str(), "rb");
	require(file != nullptr, "the file can be read");
	std::string text(static_cast<std::size_t>(fs::file_size(path)), '\0');
	require(std::fread(text.data(), 1, text.size(), file) == text.size());
	require(std::fclose(file) == 0);
	return text;
}

std::string sha256Hex(std::string_view bytes)
{
	std::array<unsigned char, CC_SHA256_DIGEST_LENGTH> digest{};
	CC_SHA256(bytes.data(), static_cast<CC_LONG>(bytes.size()), digest.data());
	std::string hex;
	for (const auto byte : digest) {
		constexpr std::string_view digits{"0123456789abcdef"};
		hex += digits[byte >> 4U];
		hex += digits[byte & 0xfU];
	}
	return hex;
}

/* A seed as a test writes it into a release. */
struct TestEntry {
	std::string path;
	bool directory = false;
	std::string mode;
	std::uint32_t uid = 1000;
	std::uint32_t gid = 1000;
	std::string label{apkLabel};
	/* A file's bytes. */
	std::string content;
};

struct TestSeed {
	std::string name;
	std::string kind{"package"};
	std::string path;
	std::string version;
	/* The `condition` key's JSON value, written when not empty. */
	std::string condition;
	std::vector<TestEntry> parents;
	std::vector<TestEntry> entries;
};

std::string entryJson(const TestEntry &entry)
{
	std::string text = "{\"path\":\"" + entry.path + "\",\"type\":\"" +
		(entry.directory ? "directory" : "file") + "\",\"mode\":\"" +
		entry.mode + "\",\"uid\":" + std::to_string(entry.uid) +
		",\"gid\":" + std::to_string(entry.gid) + ",\"label\":\"" +
		entry.label + "\"";
	if (!entry.directory)
		text += ",\"size\":" + std::to_string(entry.content.size()) +
			",\"sha256\":\"" + sha256Hex(entry.content) + "\"";
	return text + "}";
}

std::string manifestJson(const std::vector<TestSeed> &seeds)
{
	std::string text = "{\"format\":1,\"seeds\":[";
	for (std::size_t index = 0; index < seeds.size(); ++index) {
		const auto &seed = seeds[index];
		if (index != 0)
			text += ',';
		text += "{\"name\":\"" + seed.name + "\",\"kind\":\"" + seed.kind +
			"\",\"path\":\"" + seed.path + "\",\"version\":\"" +
			seed.version + "\"" +
			(seed.condition.empty() ? ""
						: ",\"condition\":" + seed.condition) +
			",\"parents\":[";
		for (std::size_t at = 0; at < seed.parents.size(); ++at)
			text += (at == 0 ? "" : ",") + entryJson(seed.parents[at]);
		text += "],\"entries\":[";
		for (std::size_t at = 0; at < seed.entries.size(); ++at)
			text += (at == 0 ? "" : ",") + entryJson(seed.entries[at]);
		text += "]}";
	}
	return text + "]}";
}

/* Writes a release root with these seeds: the manifest and each file under
 * `seeds/files/<path>`. The path a test gives is JSON text: a `\u` escape is
 * written to the release decoded. */
void writeRelease(const fs::path &release, const std::vector<TestSeed> &seeds,
		  const std::map<std::string, std::string> &decoded = {})
{
	fs::remove_all(release);
	fs::create_directories(release / "seeds" / "files");
	writeText(release / "seeds" / "seeds.json", manifestJson(seeds));
	for (const auto &seed : seeds)
		for (const auto &entry : seed.entries)
			if (!entry.directory) {
				const auto found = decoded.find(entry.path);
				writeText(release / "seeds" / "files" /
						  (found == decoded.end() ? entry.path
									  : found->second),
					  entry.content);
			}
}

TestEntry appParent()
{
	return {.path = "app", .directory = true, .mode = "0771"};
}

/* A package seed in PackageManager's layout, with one library. */
TestSeed packageSeed(const std::string &name, const std::string &version,
		     const std::string &apk)
{
	const auto unit = "app/~~idroid-" + name;
	const auto folder = unit + "/" + name + "-idroid";
	return {
		.name = name,
		.path = unit,
		.version = version,
		.parents = {appParent()},
		.entries = {
			{.path = unit, .directory = true, .mode = "0771"},
			{.path = folder, .directory = true, .mode = "0755"},
			{.path = folder + "/base.apk", .mode = "0644", .content = apk},
			{.path = folder + "/lib", .directory = true, .mode = "0755"},
			{.path = folder + "/lib/arm64", .directory = true, .mode = "0755"},
			{.path = folder + "/lib/arm64/libSeed.so", .mode = "0755",
			 .content = "library of " + name},
		},
	};
}

/* KernelSU's daemon as a file seed. */
TestSeed fileSeed(const std::string &version, const std::string &content)
{
	return {
		.name = "ksud",
		.kind = "file",
		.path = "adb/ksud",
		.version = version,
		.parents = {{.path = "adb", .directory = true, .mode = "0700",
			     .uid = 0, .gid = 0, .label = std::string{adbLabel}}},
		.entries = {{.path = "adb/ksud", .mode = "0755", .uid = 0, .gid = 0,
			     .label = std::string{adbLabel}, .content = content}},
	};
}

std::optional<std::string> attribute(const fs::path &path, std::string_view name)
{
	const std::string key{name};
	const auto size = getxattr(path.c_str(), key.c_str(), nullptr, 0, 0,
				   XATTR_NOFOLLOW);
	if (size < 0) {
		require(errno == ENOATTR, "an attribute reads or is absent");
		return std::nullopt;
	}
	std::string value(static_cast<std::size_t>(size), '\0');
	require(getxattr(path.c_str(), key.c_str(), value.data(), value.size(), 0,
			 XATTR_NOFOLLOW) == size);
	return value;
}

std::set<std::string> attributeNames(const fs::path &path)
{
	const auto size = listxattr(path.c_str(), nullptr, 0, XATTR_NOFOLLOW);
	require(size >= 0);
	std::string names(static_cast<std::size_t>(size), '\0');
	require(listxattr(path.c_str(), names.data(), names.size(),
			  XATTR_NOFOLLOW) == size);
	std::set<std::string> result;
	for (std::size_t start = 0; start < names.size();) {
		const auto end = names.find('\0', start);
		result.insert(names.substr(start, end - start));
		start = end + 1;
	}
	return result;
}

std::string record(const fs::path &data)
{
	return attribute(data, android::seedRecordAttribute).value_or("");
}

std::string recordText(const std::vector<std::pair<std::string, std::string>> &rows)
{
	std::string text = "{\"format\":1,\"seeds\":{";
	for (std::size_t index = 0; index < rows.size(); ++index)
		text += (index == 0 ? "\"" : ",\"") + rows[index].first + "\":\"" +
			rows[index].second + "\"";
	return text + "}}";
}

struct Instance {
	fs::path release;
	android::InstanceFolders folders;
};

Instance makeInstance(const fs::path &root)
{
	fs::create_directories(root);
	Instance instance{root / "release", {root / "data", root / "metadata"}};
	(void)android::prepareFolders(instance.folders);
	return instance;
}

std::vector<SeedOutcome> outcomes(const android::SeedPlacement &placement)
{
	std::vector<SeedOutcome> result;
	for (const auto &seed : placement.seeds)
		result.push_back(seed.outcome);
	return result;
}

android::SeedPlacement place(const Instance &instance,
			     files::NameForm form = files::NameForm::utf8,
			     bool clone = true, bool root = false,
			     bool development = false)
{
	return android::placeSeeds(instance.release, instance.folders.data,
				   {.nameForm = form, .clone = clone, .root = root,
				    .development = development});
}

/* The guest's view of a placed entry: darwinfs's metadata and label. */
void requireGuestEntry(const fs::path &host, const TestEntry &entry)
{
	struct stat details {};
	requireSyscall(lstat(host.c_str(), &details) == 0, "a placed entry exists");
	require(S_ISDIR(details.st_mode) == entry.directory, "of its type");
	require((details.st_mode & 07777) ==
			(entry.directory ? 0700U : 0600U),
		"with darwinfs's host permissions");
	require(details.st_flags == 0, "and no flags");
	const auto stat = attribute(host, files::guest_metadata_attribute);
	require(stat.has_value(), "with the guest's metadata");
	files::GuestMetadata metadata;
	require(files::decode_metadata(
			reinterpret_cast<const std::uint8_t *>(stat->data()),
			stat->size(), metadata),
		"that darwinfs decodes");
	const auto expected = files::encode_metadata({
		.mode = static_cast<std::uint32_t>(entry.directory ? S_IFDIR : S_IFREG) |
			static_cast<std::uint32_t>(std::stoul(entry.mode, nullptr, 8)),
		.uid = entry.uid,
		.gid = entry.gid,
	});
	require(std::string(expected.begin(), expected.end()) == *stat,
		"holding the manifest's type, mode and owner");
	const auto label = attribute(host, "com.kernarium.guest.x.security.selinux");
	require(label == std::string{entry.label} + std::string(1, '\0'),
		"and its label, with the NUL the guest's kernel writes");
	if (!entry.directory)
		require(readText(host) == entry.content, "and its bytes");
	for (const auto &name : attributeNames(host))
		require(!name.starts_with("com.kernarium.") ||
				name == files::guest_metadata_attribute ||
				name == "com.kernarium.guest.x.security.selinux" ||
				name == android::seedMarkAttribute,
			"and no other Kernarium attribute");
}

/* The mark the host writes on a unit as it is on the host now: a file's also
 * names its modification time in nanoseconds and its size. */
std::string unitMark(const fs::path &host, const std::string &name,
		     const std::string &version)
{
	struct stat details {};
	requireSyscall(lstat(host.c_str(), &details) == 0, "the unit exists");
	auto mark = name + " " + version;
	if (S_ISREG(details.st_mode))
		mark += " " +
			std::to_string(static_cast<std::int64_t>(details.st_mtimespec.tv_sec) *
					       1'000'000'000 +
				       details.st_mtimespec.tv_nsec) +
			" " + std::to_string(details.st_size);
	return mark;
}

void requirePlacedSeed(const fs::path &data, const TestSeed &seed,
		       files::NameForm form)
{
	for (const auto &entry : seed.entries) {
		const auto host = data / files::host_form(entry.path, form);
		requireGuestEntry(host, entry);
		const auto mark = attribute(host, android::seedMarkAttribute);
		if (entry.path == seed.path)
			require(mark == unitMark(host, seed.name, seed.version),
				"the unit carries the host's mark");
		else
			require(!mark, "only the unit is marked");
	}
}

/* The entries of `directory` whose names the host owns (its staging). */
std::vector<std::string> stagingLeftovers(const fs::path &directory)
{
	std::vector<std::string> found;
	if (!fs::is_directory(directory))
		return found;
	for (const auto &entry : fs::directory_iterator(directory)) {
		const auto name = entry.path().filename().string();
		if (name.find("seed.new.") != std::string::npos ||
		    name.find("seed.old.") != std::string::npos)
			found.push_back(name);
	}
	return found;
}

void testManifest(const fs::path &root)
{
	auto seed = packageSeed("org.example.browser", versionA, "apk");
	const auto good = manifestJson({seed, fileSeed(versionB, "daemon")});
	const auto manifest = android::parseSeedManifest(good);
	require(manifest.seeds.size() == 2, "both seeds parse");
	const auto &first = manifest.seeds.front();
	require(first.name == "org.example.browser" &&
			first.kind == android::SeedKind::package &&
			first.path == "app/~~idroid-org.example.browser" &&
			first.version == versionA,
		"with their names, kinds, units and versions");
	require(first.parents.size() == 1 && first.parents[0].path == "app" &&
			first.parents[0].mode == 0771,
		"their parents");
	require(first.entries.size() == 6 &&
			first.entries[2].type == android::SeedEntryType::file &&
			first.entries[2].mode == 0644 && first.entries[2].size == 3 &&
			first.entries[2].label == apkLabel,
		"and their entries");
	require(manifest.seeds[1].kind == android::SeedKind::file &&
			manifest.seeds[1].entries[0].uid == 0,
		"a file seed parses");
	/* Escapes and UTF-8 in a path. */
	auto named = packageSeed("org.example.names", versionA, "apk");
	named.entries.push_back({.path = named.path + "/caf\\u00e9", .mode = "0600",
				 .content = "x"});
	const auto escaped = android::parseSeedManifest(manifestJson({named}));
	require(escaped.seeds[0].entries.back().path == named.path + "/caf\xc3\xa9",
		"a \\u escape is the character's UTF-8");

	const auto refuses = [](const std::string &text, const char *what) {
		requireThrows<std::invalid_argument>(
			[&] { (void)android::parseSeedManifest(text); });
		(void)what;
	};
	const auto refusesSeeds = [&](const std::vector<TestSeed> &seeds,
				      const char *what) {
		refuses(manifestJson(seeds), what);
	};
	const auto edited = [&](auto change) {
		auto copy = packageSeed("org.example.browser", versionA, "apk");
		change(copy);
		return std::vector<TestSeed>{copy};
	};
	refuses("{\"format\":2,\"seeds\":[]}", "another format");
	refuses("{\"format\":1}", "no seeds");
	refuses("{\"format\":1,\"seeds\":[],\"extra\":1}", "an unknown key");
	refuses("{\"format\":1,\"format\":1,\"seeds\":[]}", "a duplicate key");
	refuses("{\"format\":01,\"seeds\":[]}", "a leading zero");
	refuses("{\"format\":1,\"seeds\":[]} x", "text after the document");
	refuses(std::string{"{\"format\":1,\"seeds\":[{\"name\":\"a\xff\"}]}"},
		"text that is not UTF-8");
	refusesSeeds({seed, seed}, "a repeated name");
	refusesSeeds(edited([](TestSeed &s) { s.name = "bad name"; }), "a bad name");
	refusesSeeds(edited([](TestSeed &s) { s.kind = "other"; }), "a bad kind");
	refusesSeeds(edited([](TestSeed &s) { s.version = "abc"; }), "a bad version");
	refusesSeeds(edited([](TestSeed &s) { s.version = std::string(64, 'A'); }),
		     "an uppercase version");
	refusesSeeds(edited([](TestSeed &s) { s.path = "app/~~idroid-other"; }),
		     "a package unit that is not its name's");
	refusesSeeds(edited([](TestSeed &s) { s.parents.clear(); }),
		     "parents that are not the unit's ancestors");
	refusesSeeds(edited([](TestSeed &s) {
			     s.parents.push_back(appParent());
		     }),
		     "too many parents");
	refusesSeeds(edited([](TestSeed &s) { s.parents[0].directory = false; }),
		     "a parent that is a file");
	refusesSeeds(edited([](TestSeed &s) { s.entries.erase(s.entries.begin()); }),
		     "a first entry that is not the unit");
	refusesSeeds(edited([](TestSeed &s) {
			     s.entries.push_back({.path = "app/elsewhere", .mode = "0644",
						  .content = "x"});
		     }),
		     "an entry outside the unit");
	refusesSeeds(edited([](TestSeed &s) {
			     s.entries.push_back({.path = s.path + "/../x", .mode = "0644",
						  .content = "x"});
		     }),
		     "a .. component");
	refusesSeeds(edited([](TestSeed &s) {
			     s.entries.push_back({.path = s.path + "/./x", .mode = "0644",
						  .content = "x"});
		     }),
		     "a . component");
	refusesSeeds(edited([](TestSeed &s) {
			     s.entries.push_back({.path = s.path + "//x", .mode = "0644",
						  .content = "x"});
		     }),
		     "an empty component");
	refusesSeeds(edited([](TestSeed &s) {
			     s.entries.push_back({.path = s.path + "/missing/x",
						  .mode = "0644", .content = "x"});
		     }),
		     "an entry before its directory");
	refusesSeeds(edited([](TestSeed &s) {
			     s.entries.push_back(s.entries[2]);
		     }),
		     "a repeated entry");
	refusesSeeds(edited([](TestSeed &s) { s.entries[2].mode = "644"; }),
		     "a mode of three digits");
	refusesSeeds(edited([](TestSeed &s) { s.entries[2].mode = "0849"; }),
		     "a mode that is not octal");
	refusesSeeds(edited([](TestSeed &s) { s.entries[2].uid = 0xffffffffU; }),
		     "an owner of -1");
	refusesSeeds(edited([](TestSeed &s) { s.entries[2].label = "a b"; }),
		     "a label with a space");
	refusesSeeds(edited([](TestSeed &s) { s.entries[2].label.clear(); }),
		     "an empty label");
	refusesSeeds(edited([](TestSeed &s) {
			     s.entries[0].directory = false;
			     s.entries.resize(1);
		     }),
		     "a package unit that is a file");
	auto twoFiles = fileSeed(versionA, "x");
	twoFiles.entries.push_back(twoFiles.entries[0]);
	twoFiles.entries.back().path = "adb/other";
	refusesSeeds({twoFiles}, "a file seed of two entries");
	auto inside = fileSeed(versionA, "x");
	inside.name = "inner";
	inside.path = seed.path + "/x";
	inside.parents = {appParent(), {.path = seed.path, .directory = true,
					.mode = "0771"}};
	inside.entries[0].path = inside.path;
	refusesSeeds({seed, inside}, "a unit inside another");
	auto other = packageSeed("org.example.other", versionA, "apk");
	other.parents[0].mode = "0700";
	refusesSeeds({seed, other}, "one parent with two sets of attributes");
	/* The type, size and digest of a file are checked by key. */
	auto text = manifestJson({seed});
	auto noDigest = text;
	const auto digest = noDigest.find(",\"sha256\"");
	noDigest.erase(digest, noDigest.find('}', digest) - digest);
	refuses(noDigest, "a file without its digest");
	auto badType = text;
	badType.replace(badType.find("\"type\":\"file\""), 13, "\"type\":\"link\"");
	refuses(badType, "a link");

	/* A release without seeds/, a seeds/ without its manifest. */
	const auto release = root / "release";
	fs::create_directories(release);
	require(!android::readSeedManifest(release), "no seeds/, no seeds");
	fs::create_directories(release / "seeds");
	requireThrows<std::invalid_argument>(
		[&] { (void)android::readSeedManifest(release); });
	fs::remove(release / "seeds");
	writeText(release / "seeds", "not a directory");
	requireThrows<std::invalid_argument>(
		[&] { (void)android::readSeedManifest(release); });
}

/* The rows of the table, and the attributes on what each places. */
void testTable(const fs::path &root)
{
	constexpr auto form = files::NameForm::utf8;
	const auto instance = makeInstance(root);
	const auto &data = instance.folders.data;
	auto browser = packageSeed("org.example.browser", versionA, "browser 1");
	auto ksud = fileSeed(versionA, "daemon 1");
	writeRelease(instance.release, {browser, ksud});

	/* none, absent: place, record. */
	auto placed = place(instance);
	require(placed.carried && !placed.recordReplaced, "the release has seeds");
	require(outcomes(placed) ==
			std::vector{SeedOutcome::placed, SeedOutcome::placed},
		"both are placed in an empty data folder");
	require(placed.filesCloned + placed.filesCopied == 3, "three files");
	requirePlacedSeed(data, browser, form);
	requirePlacedSeed(data, ksud, form);
	requireGuestEntry(data / "app", appParent());
	requireGuestEntry(data / "adb", ksud.parents[0]);
	require(!attribute(data / "app", android::seedMarkAttribute),
		"a parent is not marked");
	require(record(data) == recordText({{"ksud", versionA},
					   {"org.example.browser", versionA}}),
		"the record holds each name's version, sorted, as compact JSON");
	require(stagingLeftovers(data / "app").empty() &&
			stagingLeftovers(data).empty(),
		"and nothing is left under a staging name");

	/* this version: nothing, and nothing read: a release file that no
	 * longer matches is not looked at. */
	fs::remove(data / browser.entries[2].path);
	writeText(instance.release / "seeds/files" / browser.entries[2].path,
		  "changed");
	require(outcomes(place(instance)) ==
			std::vector{SeedOutcome::current, SeedOutcome::current},
		"a recorded version is current");
	require(!fs::exists(data / browser.entries[2].path),
		"and what the guest changed stays");
	writeRelease(instance.release, {browser, ksud});

	/* none, marked with this name: a start cut short after placing. */
	require(removexattr(data.c_str(), std::string{android::seedRecordAttribute}.c_str(),
			    XATTR_NOFOLLOW) == 0);
	require(outcomes(place(instance)) ==
			std::vector{SeedOutcome::replaced, SeedOutcome::replaced},
		"a marked unit without a record is replaced");
	requirePlacedSeed(data, browser, form);
	require(record(data) == recordText({{"ksud", versionA},
					   {"org.example.browser", versionA}}));

	/* an older version, marked so: replace. */
	auto browser2 = packageSeed("org.example.browser", versionB, "browser 2");
	auto ksud2 = fileSeed(versionB, "daemon 2");
	writeRelease(instance.release, {browser2, ksud2});
	require(outcomes(place(instance)) ==
			std::vector{SeedOutcome::replaced, SeedOutcome::replaced},
		"a newer release replaces the version it placed");
	requirePlacedSeed(data, browser2, form);
	requirePlacedSeed(data, ksud2, form);
	require(record(data) == recordText({{"ksud", versionB},
					   {"org.example.browser", versionB}}));
	require(stagingLeftovers(data / "app").empty() &&
			stagingLeftovers(data / "adb").empty(),
		"and removes the old one");

	/* an older version, marked, but a file the guest rewrote in place since,
	 * which keeps its attributes: of the same size with a new time, or of
	 * the marked time with another size. It is the user's. */
	{
		const auto host = data / ksud2.path;
		writeText(host, "daemon X");
		require(attribute(host, android::seedMarkAttribute).has_value(),
			"a rewrite in place keeps the mark");
		auto rewritten = fileSeed(std::string(64, 'd'), "daemon 4");
		writeRelease(instance.release, {browser2, rewritten});
		require(outcomes(place(instance)) ==
				std::vector{SeedOutcome::current, SeedOutcome::keptChanged},
			"a file unit rewritten in place is not replaced");
		require(readText(host) == "daemon X", "and keeps the guest's bytes");
		const auto mark = *attribute(host, android::seedMarkAttribute);
		const auto fields = mark.substr(mark.find(' ', mark.find(' ') + 1) + 1);
		const auto nanoseconds = std::stoll(fields.substr(0, fields.find(' ')));
		const std::array<timespec, 2> marked{{
			{static_cast<time_t>(nanoseconds / 1'000'000'000),
			 static_cast<long>(nanoseconds % 1'000'000'000)},
			{static_cast<time_t>(nanoseconds / 1'000'000'000),
			 static_cast<long>(nanoseconds % 1'000'000'000)}}};
		const std::string record = "{\"format\":1,\"seeds\":{\"ksud\":\"" + versionB +
			"\",\"org.example.browser\":\"" + versionB + "\"}}";
		writeText(host, "daemon 2 and more");
		require(utimensat(AT_FDCWD, host.c_str(), marked.data(), 0) == 0);
		require(setxattr(data.c_str(), std::string{android::seedRecordAttribute}.c_str(),
				 record.data(), record.size(), 0, XATTR_NOFOLLOW) == 0);
		require(outcomes(place(instance)) ==
				std::vector{SeedOutcome::current, SeedOutcome::keptChanged},
			"nor one of the marked time and another size");
		require(readText(host) == "daemon 2 and more");
		/* Unchanged, the file the host placed is replaced. */
		writeText(host, "daemon 2");
		require(utimensat(AT_FDCWD, host.c_str(), marked.data(), 0) == 0);
		require(setxattr(data.c_str(), std::string{android::seedRecordAttribute}.c_str(),
				 record.data(), record.size(), 0, XATTR_NOFOLLOW) == 0);
		require(outcomes(place(instance)) ==
				std::vector{SeedOutcome::current, SeedOutcome::replaced},
			"while one of the marked time and size is the host's");
		requirePlacedSeed(data, rewritten, files::NameForm::utf8);
	}

	/* an older version, absent (deleted) or not marked so (updated). */
	fs::remove_all(data / browser2.path);
	require(removexattr((data / ksud2.path).c_str(),
			    std::string{android::seedMarkAttribute}.c_str(),
			    XATTR_NOFOLLOW) == 0);
	writeText(data / ksud2.path, "the user's own daemon");
	auto browser3 = packageSeed("org.example.browser", versionC, "browser 3");
	auto ksud3 = fileSeed(versionC, "daemon 3");
	writeRelease(instance.release, {browser3, ksud3});
	require(outcomes(place(instance)) ==
			std::vector{SeedOutcome::keptChanged, SeedOutcome::keptChanged},
		"what the user deleted or updated stays so");
	require(!fs::exists(data / browser3.path) &&
			readText(data / ksud3.path) == "the user's own daemon",
		"nothing is placed");
	require(record(data) == recordText({{"ksud", versionC},
					   {"org.example.browser", versionC}}),
		"and the new version is recorded");
	require(outcomes(place(instance)) ==
			std::vector{SeedOutcome::current, SeedOutcome::current},
		"so the next start does nothing");

	/* none, present otherwise: the guest made it. And a record entry for a
	 * seed the release no longer carries stays. */
	auto guest = packageSeed("org.example.guest", versionA, "seeded");
	fs::create_directories(data / guest.path);
	writeText(data / guest.path / "own", "the guest's");
	writeRelease(instance.release, {browser3, ksud3, guest});
	require(outcomes(place(instance)) ==
			std::vector{SeedOutcome::current, SeedOutcome::current,
				    SeedOutcome::keptGuests},
		"a unit the guest made is left");
	require(readText(data / guest.path / "own") == "the guest's" &&
			!fs::exists(data / guest.entries[1].path),
		"as it was");
	writeRelease(instance.release, {guest});
	require(outcomes(place(instance)) == std::vector{SeedOutcome::current});
	require(record(data) == recordText({{"ksud", versionC},
					   {"org.example.browser", versionC},
					   {"org.example.guest", versionA}}),
		"the record keeps the seeds this release does not carry");

	/* A parent the host would make that is not a directory. */
	auto blocked = fileSeed(versionA, "daemon");
	blocked.name = "blocked";
	blocked.path = "blocker/ksud";
	blocked.parents[0].path = "blocker";
	blocked.entries[0].path = blocked.path;
	writeText(data / "blocker", "a file the guest made");
	writeRelease(instance.release, {blocked});
	require(outcomes(place(instance)) == std::vector{SeedOutcome::blocked},
		"a unit below a file is not placed");
	require(readText(data / "blocker") == "a file the guest made");

	/* An existing parent keeps its own attributes. */
	auto fresh = packageSeed("org.example.fresh", versionA, "fresh");
	writeRelease(instance.release, {fresh});
	const auto appStat = attribute(data / "app", files::guest_metadata_attribute);
	require(removexattr((data / "app").c_str(),
			    "com.kernarium.guest.x.security.selinux",
			    XATTR_NOFOLLOW) == 0);
	require(outcomes(place(instance)) == std::vector{SeedOutcome::placed});
	require(attribute(data / "app", files::guest_metadata_attribute) == appStat &&
			!attribute(data / "app", "com.kernarium.guest.x.security.selinux"),
		"a parent that exists is never changed");
	requirePlacedSeed(data, fresh, form);

	/* A release without seeds/ leaves the record alone. */
	const auto before = record(data);
	fs::remove_all(instance.release / "seeds");
	const auto none = place(instance);
	require(!none.carried && none.seeds.empty() && record(data) == before,
		"a release without seeds places nothing");
}

/* A release file that does not match its manifest, a record that does not
 * parse, and the forms a placement refuses. */
void testRefusals(const fs::path &root)
{
	const auto instance = makeInstance(root);
	const auto &data = instance.folders.data;
	auto good = fileSeed(versionA, "daemon");
	auto browser = packageSeed("org.example.browser", versionA, "browser");
	writeRelease(instance.release, {good, browser});
	writeText(instance.release / "seeds/files" / browser.entries[2].path,
		  "browseR");
	requireThrows<std::invalid_argument>([&] { (void)place(instance); });
	require(record(data) == recordText({{"ksud", versionA}}),
		"the seeds before a bad file are placed and recorded");
	require(!fs::exists(data / browser.path) &&
			stagingLeftovers(data / "app").empty(),
		"a file that does not match its digest is not placed");
	writeText(instance.release / "seeds/files" / browser.entries[2].path,
		  "browser and more");
	requireThrows<std::invalid_argument>([&] { (void)place(instance); });
	fs::remove(instance.release / "seeds/files" / browser.entries[2].path);
	requireThrows<std::invalid_argument>([&] { (void)place(instance); });
	require(!fs::exists(data / browser.path) &&
			stagingLeftovers(data / "app").empty(),
		"nor one of another size, nor a missing one");

	writeText(instance.release / "seeds/seeds.json", "{\"format\":1,\"seeds\":[");
	requireThrows<std::invalid_argument>([&] { (void)place(instance); });

	/* A record that does not parse is written anew. */
	writeRelease(instance.release, {good, browser});
	const std::string broken = "{\"format\":1,\"seeds\":{\"ksud\":1}}";
	require(setxattr(data.c_str(), std::string{android::seedRecordAttribute}.c_str(),
			 broken.data(), broken.size(), 0, XATTR_NOFOLLOW) == 0);
	requireThrows<std::invalid_argument>(
		[&] { (void)android::readSeedRecord(data); });
	const auto again = place(instance);
	require(again.recordReplaced &&
			outcomes(again) ==
				std::vector{SeedOutcome::replaced, SeedOutcome::placed},
		"a record that does not parse counts as none");
	require(android::readSeedRecord(data) ==
			std::map<std::string, std::string>{
				{"ksud", versionA}, {"org.example.browser", versionA}},
		"and is written anew");

	requireThrows<std::invalid_argument>([&] {
		(void)android::placeSeeds(instance.release, data,
					  {.nameForm = files::NameForm::as_is});
	});
}

/* A start cut short at each step of a placement or a replacement. */
void testRecovery(const fs::path &root)
{
	constexpr auto form = files::NameForm::utf8;
	const auto instance = makeInstance(root);
	const auto &data = instance.folders.data;
	const auto prefix = std::string{"\xef\x9f\x82\xef\x9e\xb7"};
	auto browser = packageSeed("org.example.browser", versionA, "browser 1");
	writeRelease(instance.release, {browser});

	/* The staging names are the host's: no guest name has them. */
	for (const auto ownedForm : {files::NameForm::utf8, files::NameForm::caseless}) {
		const std::string owned = ownedForm == files::NameForm::utf8
			? prefix + "seed.new.x" : std::string{"\xc2\xb7"} + "seed.new.x";
		require(files::host_form(files::guest_form(owned, ownedForm),
					 ownedForm) != owned,
			"a staging name is no guest name's host name");
	}

	/* A placement cut short while it built the unit, and a parent's. */
	const auto unitName = std::string{"~~idroid-org.example.browser"};
	fs::create_directories(data / "app" / (prefix + "seed.new." + unitName) / "x");
	fs::create_directories(data / (prefix + "seed.new.adb"));
	require(outcomes(place(instance)) == std::vector{SeedOutcome::placed});
	require(stagingLeftovers(data / "app").empty() && stagingLeftovers(data).empty(),
		"its leftovers are removed first");
	requirePlacedSeed(data, browser, form);

	/* A replacement cut short after the old unit went aside: it is put back
	 * and replaced again. */
	auto browser2 = packageSeed("org.example.browser", versionB, "browser 2");
	writeRelease(instance.release, {browser2});
	const auto unit = data / browser.path;
	const auto aside = data / "app" / (prefix + "seed.old." + unitName);
	fs::rename(unit, aside);
	fs::create_directories(data / "app" / (prefix + "seed.new." + unitName));
	require(outcomes(place(instance)) == std::vector{SeedOutcome::replaced},
		"a unit renamed aside is put back and replaced");
	requirePlacedSeed(data, browser2, form);
	require(stagingLeftovers(data / "app").empty());

	/* A replacement cut short before the old unit was removed. */
	auto browser3 = packageSeed("org.example.browser", versionC, "browser 3");
	writeRelease(instance.release, {browser3});
	fs::create_directories(aside / "stale");
	require(outcomes(place(instance)) == std::vector{SeedOutcome::replaced});
	require(stagingLeftovers(data / "app").empty() && !fs::exists(aside),
		"an old unit left aside beside its successor is removed");
	requirePlacedSeed(data, browser3, form);

	/* A replacement cut short after the unit was renamed in, before the
	 * record: the unit is this version and is recorded as it is. */
	auto browser4 = packageSeed("org.example.browser", versionA, "browser 4");
	writeRelease(instance.release, {browser4});
	const auto mark = browser4.name + " " + browser4.version;
	require(setxattr(unit.c_str(), std::string{android::seedMarkAttribute}.c_str(),
			 mark.data(), mark.size(), 0, XATTR_NOFOLLOW) == 0);
	require(outcomes(place(instance)) == std::vector{SeedOutcome::keptChanged});
	require(record(data) == recordText({{"org.example.browser", versionA}}));
}

/* Android's factory reset erases the record with the data, so the next start
 * places every seed again. */
void testErase(const fs::path &root)
{
	constexpr auto form = files::NameForm::utf8;
	const auto instance = makeInstance(root);
	const auto &data = instance.folders.data;
	auto browser = packageSeed("org.example.browser", versionA, "browser");
	auto ksud = fileSeed(versionA, "daemon");
	writeRelease(instance.release, {browser, ksud});
	(void)place(instance);
	fs::remove_all(data / browser.path);
	require(outcomes(place(instance)) ==
			std::vector{SeedOutcome::current, SeedOutcome::current},
		"a deleted seed stays deleted");
	android::eraseFolders(instance.folders);
	require(fs::is_empty(data) && !attribute(data, android::seedRecordAttribute),
		"the erase removes the record with the data");
	require(outcomes(place(instance)) ==
			std::vector{SeedOutcome::placed, SeedOutcome::placed},
		"and the next start places every seed again");
	requirePlacedSeed(data, browser, form);
	requirePlacedSeed(data, ksud, form);
}

/* A seed that requires root waits for a start with root on. */
void testCondition(const fs::path &root)
{
	constexpr auto form = files::NameForm::utf8;
	const auto parsed = android::parseSeedManifest(manifestJson({
		[] {
			auto seed = fileSeed(versionA, "daemon");
			seed.condition = "\"root\"";
			return seed;
		}(),
		packageSeed("org.example.browser", versionA, "apk")}));
	require(parsed.seeds[0].condition == android::SeedCondition::root &&
			parsed.seeds[1].condition == android::SeedCondition::none,
		"the condition parses, and a seed without one has none");
	for (const char *bad : {"\"su\"", "\"\"", "\"Root\"", "\"Development\"",
				"\"develop\"", "1", "true", "null", "[\"root\"]", "{}"}) {
		auto seed = fileSeed(versionA, "daemon");
		seed.condition = bad;
		requireThrows<std::invalid_argument>([&] {
			(void)android::parseSeedManifest(manifestJson({seed}));
		});
	}

	const auto instance = makeInstance(root);
	const auto &data = instance.folders.data;
	auto browser = packageSeed("org.example.browser", versionA, "browser");
	auto ksud = fileSeed(versionA, "daemon");
	ksud.condition = "\"root\"";
	writeRelease(instance.release, {browser, ksud});

	const auto off = place(instance, form, true, false);
	require(outcomes(off) == std::vector{SeedOutcome::placed} &&
			off.seeds[0].name == browser.name,
		"root off places the seeds without a condition only");
	require(!fs::exists(data / ksud.path), "and not the conditional unit");
	require(record(data) == recordText({{browser.name, versionA}}),
		"nor records it");
	const auto before = record(data);
	require(outcomes(place(instance, form, true, false)) ==
			std::vector{SeedOutcome::current},
		"a second start with root off changes nothing");
	require(record(data) == before, "and leaves the record as it was");

	const auto on = place(instance, form, true, true);
	require(outcomes(on) ==
			std::vector{SeedOutcome::current, SeedOutcome::placed},
		"the first start with root on places it");
	requirePlacedSeed(data, ksud, form);
	require(record(data) ==
			recordText({{ksud.name, versionA}, {browser.name, versionA}}),
		"and records it");

	/* A newer version, root off: the unit and the record stay. */
	ksud.version = versionB;
	ksud.entries[0].content = "daemon 2";
	writeRelease(instance.release, {browser, ksud});
	const auto marked = readText(data / ksud.path);
	const auto recorded = record(data);
	require(place(instance, form, true, false).seeds.size() == 1,
		"root off skips a conditional seed that is placed");
	require(readText(data / ksud.path) == marked && record(data) == recorded,
		"leaving its unit and its record");
	/* Safe mode is root on for the seeds too: the caller passes true. */
	require(outcomes(place(instance, form, true, true)) ==
			std::vector{SeedOutcome::current, SeedOutcome::replaced},
		"a start with root on replaces it");
	require(readText(data / ksud.path) == "daemon 2", "with the new file");

	/* An erase removes the record, and the next start with root on places
	 * it again; one with root off does not. */
	android::eraseFolders(instance.folders);
	require(outcomes(place(instance, form, true, false)) ==
			std::vector{SeedOutcome::placed},
		"after an erase root off places the unconditional seeds");
	require(!fs::exists(data / ksud.path), "and not the conditional one");
	require(outcomes(place(instance, form, true, true)) ==
			std::vector{SeedOutcome::current, SeedOutcome::placed},
		"root on places it after the erase");
	requirePlacedSeed(data, ksud, form);
}

/* A development seed takes part only in a start that places the development
 * seeds, whatever root is, and a root seed only with root on. */
void testDevelopmentCondition(const fs::path &root)
{
	constexpr auto form = files::NameForm::utf8;
	const auto parsed = android::parseSeedManifest(manifestJson({[] {
		auto seed = packageSeed("org.example.checker", versionA, "checker");
		seed.condition = "\"development\"";
		return seed;
	}()}));
	require(parsed.seeds[0].condition == android::SeedCondition::development,
		"the development condition parses");

	const auto instance = makeInstance(root);
	const auto &data = instance.folders.data;
	auto browser = packageSeed("org.example.browser", versionA, "browser");
	auto checker = packageSeed("org.example.checker", versionA, "checker");
	checker.condition = "\"development\"";
	auto ksud = fileSeed(versionA, "daemon");
	ksud.condition = "\"root\"";
	writeRelease(instance.release, {browser, checker, ksud});

	/* A public build, root on: the development seed is not part of it. */
	const auto published = place(instance, form, true, true, false);
	require(outcomes(published) ==
			std::vector{SeedOutcome::placed, SeedOutcome::placed},
		"a public build places the other seeds only");
	require(published.seeds[0].name == browser.name &&
			published.seeds[1].name == ksud.name,
		"the unconditional and the root seed");
	require(!fs::exists(data / checker.path), "and not the development seed");
	require(record(data) ==
			recordText({{ksud.name, versionA}, {browser.name, versionA}}),
		"nor records it");

	/* A development build, root off: it places the development seed and
	 * leaves the root seed as it is. */
	const auto developed = place(instance, form, true, false, true);
	require(outcomes(developed) ==
			std::vector{SeedOutcome::current, SeedOutcome::placed},
		"a development build places it");
	require(developed.seeds[1].name == checker.name, "the development seed");
	requirePlacedSeed(data, checker, form);
	require(record(data) == recordText({{ksud.name, versionA},
					    {browser.name, versionA},
					    {checker.name, versionA}}),
		"and records it");

	/* A newer version in a public build: its unit and record stay. */
	checker.version = versionB;
	writeRelease(instance.release, {browser, checker, ksud});
	const auto recorded = record(data);
	require(outcomes(place(instance, form, true, true, false)) ==
			std::vector{SeedOutcome::current, SeedOutcome::current},
		"a public build skips a development seed that is placed");
	require(record(data) == recorded && fs::exists(data / checker.path),
		"leaving its unit and its record");
	require(outcomes(place(instance, form, true, true, true)) ==
			std::vector{SeedOutcome::current, SeedOutcome::replaced,
				    SeedOutcome::current},
		"a development build replaces it");
}

/* Both escaping forms, and the form the data folder's volume gives. */
void testNameForms(const fs::path &root)
{
	auto seed = packageSeed("org.Example.Names", versionA, "apk");
	const auto folder = seed.path + "/Caf\\u00e9-idroid";
	seed.entries.push_back({.path = folder, .directory = true, .mode = "0755"});
	seed.entries.push_back({.path = folder + "/Base.APK", .mode = "0644",
				.content = "named"});
	const std::map<std::string, std::string> decoded{
		{folder + "/Base.APK", seed.path + "/Caf\xc3\xa9-idroid/Base.APK"}};
	auto guestSeed = seed;
	for (auto &entry : guestSeed.entries)
		if (const auto at = entry.path.find("\\u00e9"); at != std::string::npos)
			entry.path.replace(at, 6, "\xc3\xa9");

	for (const auto form : {files::NameForm::utf8, files::NameForm::caseless}) {
		const auto instance = makeInstance(
			root / (form == files::NameForm::utf8 ? "utf8" : "caseless"));
		writeRelease(instance.release, {seed}, decoded);
		require(outcomes(place(instance, form)) ==
				std::vector{SeedOutcome::placed},
			"a seed is placed in either form");
		requirePlacedSeed(instance.folders.data, guestSeed, form);
		/* What darwinfs lists reads back as the guest's names. */
		const auto data = instance.folders.data.string() + "/";
		std::set<std::string> listed;
		for (const auto &entry : fs::recursive_directory_iterator(
			     instance.folders.data / "app"))
			listed.insert(files::guest_form(
				entry.path().string().substr(data.size()), form));
		std::set<std::string> expected{"app"};
		for (const auto &entry : guestSeed.entries)
			expected.insert(entry.path);
		listed.insert("app");
		require(listed == expected, "darwinfs reads the guest's names back");
		if (form == files::NameForm::caseless)
			require(files::host_form(guestSeed.path, form) != guestSeed.path,
				"the caseless form escapes capitals");
		require(outcomes(place(instance, form)) ==
				std::vector{SeedOutcome::current},
			"and found again");
	}

	/* Without a stated form, the volume's, as darwinfs chooses it. */
	const auto instance = makeInstance(root / "volume");
	writeRelease(instance.release, {seed}, decoded);
	(void)android::placeSeeds(instance.release, instance.folders.data);
	const int directory = open(instance.folders.data.c_str(),
				   O_RDONLY | O_DIRECTORY | O_CLOEXEC);
	requireSyscall(directory >= 0, "the data folder opens");
	const auto form = files::share_name_form(directory);
	(void)close(directory);
	requirePlacedSeed(instance.folders.data, guestSeed, form);
}

bool volumeClones(const fs::path &path)
{
	struct {
		std::uint32_t length;
		vol_capabilities_attr_t capabilities;
	} __attribute__((aligned(4), packed)) reply{};
	attrlist request{};
	request.bitmapcount = ATTR_BIT_MAP_COUNT;
	request.volattr = ATTR_VOL_INFO | ATTR_VOL_CAPABILITIES;
	if (getattrlist(path.c_str(), &request, &reply, sizeof(reply), 0) != 0)
		return false;
	const auto &interfaces =
		reply.capabilities.capabilities[VOL_CAPABILITIES_INTERFACES];
	const auto &valid = reply.capabilities.valid[VOL_CAPABILITIES_INTERFACES];
	return (valid & VOL_CAP_INT_CLONE) != 0 &&
	       (interfaces & VOL_CAP_INT_CLONE) != 0;
}

/* A clone, and the copy of the bytes that follows a copyfile that fails,
 * take only the bytes: not the source's attributes, mode or flags. */
void testCopies(const fs::path &root)
{
	constexpr auto form = files::NameForm::utf8;
	auto seed = packageSeed("org.example.copies", versionA,
				std::string(3U << 20U, 'z') + "tail");
	for (const bool clone : {true, false}) {
		const auto instance = makeInstance(root / (clone ? "clone" : "copy"));
		writeRelease(instance.release, {seed});
		const auto source = instance.release / "seeds/files" / seed.entries[2].path;
		const std::string forged = "forged";
		for (const char *name : {"com.kernarium.guest.stat",
					 "com.kernarium.guest.x.security.selinux",
					 "com.kernarium.android.seed", "org.example.other"})
			require(setxattr(source.c_str(), name, forged.data(), forged.size(),
					 0, XATTR_NOFOLLOW) == 0);
		require(chmod(source.c_str(), 04755) == 0);
		const std::array<timespec, 2> old{{{1'000'000'000, 0}, {1'000'000'000, 0}}};
		require(utimensat(AT_FDCWD, source.c_str(), old.data(), 0) == 0);
		require(chflags(source.c_str(), UF_NODUMP | UF_HIDDEN) == 0);
		const auto placed = place(instance, form, clone);
		require(outcomes(placed) == std::vector{SeedOutcome::placed});
		if (clone)
			require(placed.filesCloned + placed.filesCopied == 2 &&
					(placed.filesCloned == 2) ==
						volumeClones(instance.folders.data),
				"a volume that clones clones each file");
		else
			require(placed.filesCopied == 2 && placed.filesCloned == 0,
				"without clones each file's bytes are copied");
		requirePlacedSeed(instance.folders.data, seed, form);
		const auto placedFile = instance.folders.data / seed.entries[2].path;
		require(!attribute(placedFile, "org.example.other") &&
				!attribute(placedFile, android::seedMarkAttribute),
			"the source's attributes stay behind");
		struct stat details {};
		requireSyscall(stat(placedFile.c_str(), &details) == 0, "the file is there");
		require(details.st_mtimespec.tv_sec > 1'000'000'000,
			"and so do its times: the file is as new as its placement");
		require(chflags(source.c_str(), 0) == 0);
	}
}

} // namespace

int main()
{
	const uml::testing::ScratchSubdirectory scratch{
		"uml-android-seeds-tests.XXXXXX"};
	testManifest(scratch.path() / "manifest");
	testTable(scratch.path() / "table");
	testRefusals(scratch.path() / "refusals");
	testRecovery(scratch.path() / "recovery");
	testErase(scratch.path() / "erase");
	testCondition(scratch.path() / "condition");
	testDevelopmentCondition(scratch.path() / "development");
	testNameForms(scratch.path() / "forms");
	testCopies(scratch.path() / "copies");
	return 0;
}
