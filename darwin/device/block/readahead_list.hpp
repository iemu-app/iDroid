// SPDX-License-Identifier: GPL-2.0-or-later
#ifndef UML_DEVICE_BLOCK_READAHEAD_LIST_HPP
#define UML_DEVICE_BLOCK_READAHEAD_LIST_HPP

#include <cstddef>
#include <cstdint>
#include <map>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

/* What an Android guest's start used of the host's files, page by page: the
 * list boot_readahead.hpp records and reads ahead from. */
namespace uml::android {

/* The unit of the list, a host page. */
inline constexpr std::uint64_t readaheadPage = 16384;

/* When in a start a page was first used: the list is read ahead in this order,
 * and within a phase in the files' order. A phase is a tenth of a second while
 * the start waits for most of what it reads, and longer later: storage that
 * reads some 600 MB a second takes a second for what a start uses in its first,
 * so the order decides how long the start waits. */
inline constexpr std::uint8_t readaheadPhases = 28;
[[nodiscard]] std::uint8_t readaheadPhase(double secondsIntoStart) noexcept;

/* The pages of one file, each with the phase it was first used in. */
class PageSet final {
public:
	/* How many pages it did not have. The earlier phase of a page stays. */
	std::size_t addRange(std::uint64_t offset, std::uint64_t length,
			     std::uint8_t phase);
	void add(std::uint32_t page, std::uint8_t phase);
	[[nodiscard]] std::size_t size() const noexcept { return pages_.size(); }
	[[nodiscard]] bool empty() const noexcept { return pages_.empty(); }
	[[nodiscard]] const std::map<std::uint32_t, std::uint8_t> &pages() const noexcept
	{
		return pages_;
	}
	void clear() noexcept { pages_.clear(); }

private:
	std::map<std::uint32_t, std::uint8_t> pages_;
};

struct ReadaheadList {
	/* What the system disk's pages and the ahead-of-time code's belong to: a
	 * list says nothing of another release's. */
	std::string systemKey;
	std::string codeKey;
	PageSet system;
	PageSet code;
	/* By path in the data folder. */
	std::map<std::string, PageSet> files;

	[[nodiscard]] std::string text() const;
	/* Empty for anything but a whole list. */
	[[nodiscard]] static std::optional<ReadaheadList> parse(
		std::string_view text);
};

/* One request to read ahead. */
struct ReadaheadSpan {
	enum class Source : std::uint8_t { system, code, file };
	Source source{};
	/* The file's path, for Source::file. */
	const std::string *path{};
	std::uint64_t offset{};
	std::uint32_t length{};
};

/* The requests for the pages of `list`, in the order a start uses them, joined
 * over gaps of a few pages, each page once and `budget` bytes at most. The
 * spans point into the list. */
[[nodiscard]] std::vector<ReadaheadSpan> readaheadPlan(
	const ReadaheadList &list, std::uint64_t budget);

} // namespace uml::android

#endif
