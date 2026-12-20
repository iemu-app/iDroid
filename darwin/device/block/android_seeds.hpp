// SPDX-License-Identifier: GPL-2.0-or-later
#ifndef UML_DEVICE_BLOCK_ANDROID_SEEDS_HPP
#define UML_DEVICE_BLOCK_ANDROID_SEEDS_HPP

#include "host_form.hpp"

#include <array>
#include <cstdint>
#include <filesystem>
#include <map>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

/* The seeds of an Android release: files the host places in a guest's data
 * folder before Android boots it (docs/android-seeds.md). The release carries
 * them under `seeds/`, listed in `seeds/seeds.json`, each regular file at
 * `seeds/files/<guest path>`. Every start places the seeds of the release it
 * boots after the folders are prepared and the bootloader message is acted on,
 * and before the guest mounts the folders; nothing else may use the data
 * folder meanwhile. */
namespace uml::android {

/* The seeds' directory in a release, and its manifest and files in it. */
inline constexpr std::string_view releaseSeeds{"seeds"};
inline constexpr std::string_view seedsManifestName{"seeds.json"};
inline constexpr std::string_view seedFilesDirectory{"files"};

/* The host's own attributes, which darwinfs never shows the guest: the record
 * on the data folder, a JSON object of the version the host placed or declined
 * for each seed name, and the mark on each unit it placed: `<name> <version>`,
 * and for a file unit `<name> <version> <mtime_ns> <size>` of the file as
 * placed. */
inline constexpr std::string_view seedRecordAttribute{"com.kernarium.android.seeds"};
inline constexpr std::string_view seedMarkAttribute{"com.kernarium.android.seed"};

enum class SeedKind : std::uint8_t { package, file };
enum class SeedEntryType : std::uint8_t { directory, file };
/* When the host handles a seed: at every start (`none`, a seed without a
 * `condition`), only at a start with root on (`"root"`), or only in a host
 * build that places the development seeds (`"development"`). */
enum class SeedCondition : std::uint8_t { none, root, development };

/* One directory or file of a seed, or a directory above its unit. */
struct SeedEntry {
	/* Relative to /data, `/`-separated, without `.` or `..` components. */
	std::string path;
	SeedEntryType type = SeedEntryType::directory;
	/* The permission bits (at most 07777); the type gives the file type. */
	std::uint32_t mode = 0;
	std::uint32_t uid = 0;
	std::uint32_t gid = 0;
	/* The SELinux context, without a terminator. */
	std::string label;
	/* A regular file's size and SHA-256. */
	std::uint64_t size = 0;
	std::array<std::uint8_t, 32> sha256{};
};

struct Seed {
	std::string name;
	SeedKind kind = SeedKind::package;
	/* The unit: the one directory or file the host places, replaces and
	 * marks. */
	std::string path;
	/* 64 lowercase hex digits. */
	std::string version;
	/* The seed's `condition`. */
	SeedCondition condition = SeedCondition::none;
	/* The directories above the unit, outermost first. */
	std::vector<SeedEntry> parents;
	/* The unit first, then everything below it, each after its directory. */
	std::vector<SeedEntry> entries;
};

struct SeedManifest {
	/* In the order the host places them. */
	std::vector<Seed> seeds;
};

/* Parses `seeds.json` strictly: format 1, unique names, valid paths with every
 * entry at or below its unit and every unit apart from the others' units,
 * parents that are exactly the unit's ancestors (with the same attributes
 * wherever two seeds name one), and well-formed types, modes, owners, labels,
 * sizes and digests. A package seed's unit is `app/~~idroid-<name>`, a
 * directory; a file seed's is its one regular file. Throws
 * std::invalid_argument. */
[[nodiscard]] SeedManifest parseSeedManifest(std::string_view text);

/* The manifest of the release at `release`, or nothing for a release without
 * `seeds/`. Throws std::invalid_argument for a manifest that is missing from
 * a `seeds/` directory or does not parse, and std::system_error when it
 * cannot be read. */
[[nodiscard]] std::optional<SeedManifest> readSeedManifest(
	const std::filesystem::path &release);

/* The record on `dataFolder`: the version recorded for each seed name, empty
 * when there is none. Throws std::invalid_argument for a record that does not
 * parse and std::system_error when it cannot be read. */
[[nodiscard]] std::map<std::string, std::string> readSeedRecord(
	const std::filesystem::path &dataFolder);

/* The record's text for `record`: compact JSON, names sorted. */
[[nodiscard]] std::string seedRecordText(
	const std::map<std::string, std::string> &record);

/* What a start did with one seed (the table in docs/android-seeds.md). */
enum class SeedOutcome : std::uint8_t {
	/* The record holds this version. */
	current,
	/* The unit was absent and is placed. */
	placed,
	/* The unit was the host's, from an earlier placement, and is this
	 * version now. */
	replaced,
	/* The unit is the guest's (no version was recorded and the unit is not
	 * the host's): it stays, and this version is recorded. */
	keptGuests,
	/* The user deleted or updated the version the host placed (a file unit
	 * changed since its placement included): nothing is placed, and this
	 * version is recorded. */
	keptChanged,
	/* A directory above the unit is not a directory on the host: nothing is
	 * placed, and this version is recorded. */
	blocked,
};

/* A short description of `outcome` for a launcher's message. */
[[nodiscard]] std::string_view seedOutcomeText(SeedOutcome outcome) noexcept;

struct SeedResult {
	std::string name;
	SeedOutcome outcome = SeedOutcome::current;
};

struct SeedPlacement {
	/* False for a release without seeds: nothing was read or changed. */
	bool carried = false;
	/* The record could not be read, and the start went on as if it were
	 * empty; it holds every seed of this release now. */
	bool recordReplaced = false;
	std::vector<SeedResult> seeds;
	/* The regular files placed: cloned, or copied byte by byte. */
	std::uint64_t filesCloned = 0;
	std::uint64_t filesCopied = 0;
};

struct SeedOptions {
	/* The data folder's darwinfs name form; none for the one its volume
	 * gives a share (uml::files::share_name_form). It must be an escaping
	 * form: the release's fstab mounts /data with escape_names. */
	std::optional<uml::files::NameForm> nameForm;
	/* Clone each regular file with copyfile(3)'s COPYFILE_CLONE, which
	 * copies the data where the volumes or the file system cannot clone,
	 * or copy its bytes only, as placement also does when copyfile fails. */
	bool clone = true;
	/* This start has root on (KernelSU `--root=on` or `safe`). A seed
	 * that requires root is skipped entirely otherwise: it is neither
	 * placed nor replaced, its record entry and unit stay as they are, and
	 * it has no entry in SeedPlacement::seeds. */
	bool root = false;
	/* The host places the release's development seeds (a development
	 * build of the application, a test, the desktop launcher). A seed with
	 * the condition `development` is skipped entirely otherwise, as a seed
	 * that requires root is at a start without it. */
	bool development = false;
};

/* Places the seeds of the release at `release` in `dataFolder` as the table
 * in docs/android-seeds.md says, in manifest order, and records each seed as
 * it goes. Leftovers of a placement that a start cut short are removed first,
 * and a unit a cut-short replacement had renamed aside is put back. Each
 * regular file is checked against its size and SHA-256 when it is placed.
 * Throws std::invalid_argument for a release whose seeds are invalid or whose
 * files do not match their manifest, and std::system_error or
 * std::filesystem::filesystem_error for an I/O failure; the seeds placed and
 * recorded before it stay. */
SeedPlacement placeSeeds(const std::filesystem::path &release,
			 const std::filesystem::path &dataFolder,
			 const SeedOptions &options = {});

} // namespace uml::android

#endif
