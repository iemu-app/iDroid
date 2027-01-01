// SPDX-License-Identifier: GPL-2.0-or-later
#ifndef UML_DEVICE_BLOCK_BOOT_READAHEAD_HPP
#define UML_DEVICE_BLOCK_BOOT_READAHEAD_HPP

#include <chrono>
#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <functional>
#include <memory>
#include <string>
#include <string_view>

/*
 * Reads ahead what an Android guest's start is about to use of the host's
 * files, and records what it uses for the next one.
 *
 * A start uses several hundred megabytes: the code of the ahead-of-time
 * component, the system disk and a few files of the data folder. When the host
 * still has them in its file cache they cost nothing; after a while in which
 * the device did something else, or after an update, it has not, and the guest
 * waits for the storage a few pages at a time.
 *
 * The two halves are independent, and a start does both unless it is told
 * otherwise:
 *
 * - Recording notes which pages the start and the first minute of use take, so
 *   that the application a person opens first is among them, and replaces the
 *   installation's list (readahead_list.hpp) with them. What this start did not
 *   use is not in it: the list is always the last start's. Whether the host
 *   had a page in memory makes no difference to that. The ahead-of-time code is
 *   mapped and not read, and there the system's mark of a page whose signature
 *   it checked, which it does as the page is first run, says that it was used
 *   since it came into memory.
 * - Reading ahead asks the host for everything the list names, as the start
 *   begins, and uses each page once it is there. Otherwise a host short of
 *   memory gives it up again before the guest wants it.
 *
 * A release may bring a list of its own, which stands in where the
 * installation has none for that release: the first start, and the first one
 * after an update.
 *
 * Everything here is an optimization: nothing it fails at fails a start.
 */
namespace uml::android {

class Storage;

/* What is appended to an identity file's name to name the installation's
 * list. As with the Bluetooth file, the name starts with the identity file's,
 * so that what removes the installation's identity removes the list, which
 * names the applications a person uses. */
inline constexpr std::string_view readaheadFileSuffix{".readahead"};
/* The release's own list, a file of the release root. */
inline constexpr std::string_view releaseReadaheadList{"readahead.txt"};

/* The process's ahead-of-time code: its mapping, the file it is of, where the
 * mapping starts in the file and what the pages belong to. Nothing when the
 * process has none. */
struct CodeFile {
	const std::byte *begin{};
	std::size_t size{};
	std::filesystem::path file;
	std::uint64_t offset{};
	std::string key;
};
[[nodiscard]] CodeFile aheadOfTimeCode();

struct ReadaheadRequest {
	/* Replace the installation's list with what this start uses. */
	bool record{true};
	/* Read ahead what the list names. */
	bool prefetch{true};
	std::filesystem::path systemDisk;
	/* What the system disk's pages belong to: its digest. */
	std::string systemKey;
	std::filesystem::path dataFolder;
	/* The pieces of the disk's compressed files that the guest uses in place
	 * (UnpackedFiles::piecesFile), or empty. */
	std::filesystem::path unpackedPieces;
	/* The installation's list, and the release's, which need not exist. */
	std::filesystem::path list;
	std::filesystem::path releaseList;
	CodeFile code;
	/* The most a list names, after which a recording ends, and the most of
	 * one file of the data folder: a file a start reads more of is read in
	 * long runs, which gain little, and is left out. */
	std::uint64_t totalLimit{readaheadTotalLimit()};
	std::uint64_t fileLimit{32U << 20U};
	/* When a recording is written, from the start on. The first is for an
	 * application that is ended early. */
	std::chrono::milliseconds firstSave{std::chrono::seconds{20}};
	std::chrono::milliseconds lastSave{std::chrono::seconds{60}};
	/* Whether the guest is still on its way up, when the caller can tell. Such
	 * a start is not written: half of one would replace a whole one. */
	std::function<bool()> unfinished;

	/* An eighth of the device's memory. What is read ahead is clean file
	 * pages, which the system takes back without writing them. */
	[[nodiscard]] static std::uint64_t readaheadTotalLimit() noexcept;
};

/* What a start of `storage` reads ahead: the release's disk, the data folder
 * and the process's ahead-of-time code, with the list beside `identity`, the
 * installation's identity file. */
[[nodiscard]] ReadaheadRequest readaheadRequest(
	const Storage &storage, const std::filesystem::path &identity);

/* One start's reading ahead and recording. One at a time in a process. */
class BootReadahead final {
public:
	/* Begins both at once, on a thread of its own. */
	explicit BootReadahead(ReadaheadRequest request);
	/* Ends the recording, and writes it if the start got as far as the first
	 * save and the guest is up. */
	~BootReadahead();
	BootReadahead(const BootReadahead &) = delete;
	BootReadahead &operator=(const BootReadahead &) = delete;

	/* What was asked for so far. For its test. */
	struct Progress {
		std::uint64_t bytes{};
		std::size_t requests{};
		bool finished{};
		unsigned saves{};
	};
	[[nodiscard]] Progress progress() const;

private:
	struct State;
	std::unique_ptr<State> state_;
};

} // namespace uml::android

#endif
