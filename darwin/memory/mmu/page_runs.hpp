// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <utility>
#include <vector>

namespace uml::memory {

/* Ranges of addresses that one value describes: what an index keeps of a large
 * range mapped at once, guest RAM above all, instead of a record for each of
 * its hundred thousands of pages. The index unfolds the part of a run that it
 * is about to change into records of its own and cuts it out here. */
template <typename Value>
class PageRuns final {
public:
	struct Run final {
		std::uintptr_t begin{};
		std::uintptr_t end{};
		Value value{};
	};

	/* A smaller range is recorded page by page. */
	static constexpr std::uint64_t smallest = std::uint64_t{16} << 20;
	/* What is unfolded around a page. Its neighbours tend to follow. */
	static constexpr std::uintptr_t block = std::uintptr_t{2} << 20;

	/* The run that holds the address. */
	[[nodiscard]] const Run *find(std::uintptr_t address) const noexcept
	{
		const auto next = after(address);
		if (next == runs_.begin())
			return nullptr;
		const auto &run = *std::prev(next);
		return address < run.end ? &run : nullptr;
	}

	/* The lowest run that overlaps [begin, end). */
	[[nodiscard]] const Run *overlap(std::uintptr_t begin,
					 std::uintptr_t end) const noexcept
	{
		if (const auto *const run = find(begin); run != nullptr)
			return begin < end ? run : nullptr;
		const auto next = after(begin);
		return next != runs_.end() && next->begin < end ? &*next : nullptr;
	}

	/* The part of `run` that a change of [begin, end) unfolds. */
	[[nodiscard]] static std::pair<std::uintptr_t, std::uintptr_t> blocks(
		const Run &run, std::uintptr_t begin, std::uintptr_t end) noexcept
	{
		const auto first = std::max(begin, run.begin) & ~(block - 1);
		const auto last = std::min(end, run.end) - 1;
		return {std::max(first, run.begin),
			run.end - 1 <= (last | (block - 1)) ?
				run.end : (last | (block - 1)) + 1};
	}

	/* Makes room for one add() or cut(), neither of which can fail then. */
	void prepare()
	{
		if (runs_.size() == runs_.capacity())
			runs_.reserve(std::max<std::size_t>(8, 2 * runs_.size()));
	}

	/* No run overlaps the new one. */
	void add(const Run &run) noexcept
	{
		runs_.insert(after(run.begin), run);
	}

	/* Takes [begin, end), which lies in one run, out of it. */
	void cut(std::uintptr_t begin, std::uintptr_t end) noexcept
	{
		const auto run = std::prev(after(begin));
		const Run rest{end, run->end, run->value};
		if (run->begin < begin) {
			run->end = begin;
			if (rest.begin < rest.end)
				runs_.insert(std::next(run), rest);
		} else if (rest.begin < rest.end) {
			run->begin = end;
		} else {
			runs_.erase(run);
		}
	}

	[[nodiscard]] const std::vector<Run> &all() const noexcept
	{
		return runs_;
	}

	template <typename Predicate>
	void remove_if(Predicate predicate) noexcept
	{
		std::erase_if(runs_, predicate);
	}

	void clear() noexcept { runs_ = {}; }

private:
	[[nodiscard]] auto after(std::uintptr_t address) const noexcept
	{
		return std::upper_bound(runs_.begin(), runs_.end(), address,
			[](std::uintptr_t value, const Run &run) {
				return value < run.begin;
			});
	}
	[[nodiscard]] auto after(std::uintptr_t address) noexcept
	{
		return std::upper_bound(runs_.begin(), runs_.end(), address,
			[](std::uintptr_t value, const Run &run) {
				return value < run.begin;
			});
	}

	/* Sorted, and none overlaps another. */
	std::vector<Run> runs_;
};

} // namespace uml::memory
