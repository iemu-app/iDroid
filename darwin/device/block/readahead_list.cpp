// SPDX-License-Identifier: GPL-2.0-or-later
#include "readahead_list.hpp"

#include <algorithm>
#include <array>
#include <charconv>
#include <set>
#include <utility>

namespace uml::android {
namespace {

constexpr std::string_view heading{"uml-readahead 1"};
constexpr std::string_view ending{"end"};
/* Nothing a guest reads is larger, and a list with more is not one the host
 * wrote. */
constexpr std::uint32_t pageLimit = 1U << 26;
constexpr std::size_t listPageLimit = 1U << 20;
/* Pages this far apart are one request: reading what lies between costs less
 * than another request. */
constexpr std::uint32_t joinedGap = 4;
constexpr std::uint32_t requestPages = 64;

/* A path the text can hold and that stays in the data folder. */
bool usablePath(std::string_view path) noexcept
{
	if (path.empty() || path.size() > 4096 || path.front() == '/' ||
	    path.find('\n') != std::string_view::npos)
		return false;
	for (std::size_t start = 0; start <= path.size();) {
		const auto end = std::min(path.find('/', start), path.size());
		if (const auto name = path.substr(start, end - start);
		    name.empty() || name == "." || name == "..")
			return false;
		start = end + 1;
	}
	return true;
}

bool usableKey(std::string_view key) noexcept
{
	return key.size() <= 256 &&
		std::ranges::all_of(key, [](char character) {
			return character > ' ' && character < 0x7f;
		});
}

/* The runs of pages of the same phase, one line each. */
void writePages(std::string &text, char kind, const PageSet &set,
		std::string_view path)
{
	const auto &pages = set.pages();
	for (auto run = pages.begin(); run != pages.end();) {
		auto last = run;
		auto next = std::next(run);
		while (next != pages.end() && next->first == last->first + 1 &&
		       next->second == run->second)
			last = next++;
		text += kind;
		for (const auto value :
		     {static_cast<std::uint32_t>(run->second), run->first,
		      last->first - run->first + 1}) {
			text += ' ';
			text += std::to_string(value);
		}
		if (!path.empty()) {
			text += ' ';
			text += path;
		}
		text += '\n';
		run = next;
	}
}

/* Takes the number that `line` starts with and the space after it. */
bool takeNumber(std::string_view &line, std::uint32_t &value, bool last)
{
	const auto [end, error] =
		std::from_chars(line.data(), line.data() + line.size(), value);
	if (error != std::errc{})
		return false;
	line.remove_prefix(static_cast<std::size_t>(end - line.data()));
	if (last)
		return line.empty();
	if (!line.starts_with(' '))
		return false;
	line.remove_prefix(1);
	return true;
}

} // namespace

std::uint8_t readaheadPhase(double secondsIntoStart) noexcept
{
	constexpr double fine = 2.0;
	constexpr double middle = 4.0;
	constexpr int first_middle = 20;
	constexpr int first_late = 24;
	if (!(secondsIntoStart > 0))
		return 0;
	if (secondsIntoStart < fine)
		return static_cast<std::uint8_t>(secondsIntoStart * 10);
	if (secondsIntoStart < middle)
		return static_cast<std::uint8_t>(
			first_middle + (secondsIntoStart - fine) * 2);
	auto phase = first_late;
	for (double end = 2 * middle;
	     phase < readaheadPhases - 1 && secondsIntoStart >= end; end *= 2)
		++phase;
	return static_cast<std::uint8_t>(phase);
}

std::size_t PageSet::addRange(std::uint64_t offset, std::uint64_t length,
			      std::uint8_t phase)
{
	if (length == 0 || offset / readaheadPage >= pageLimit ||
	    length > static_cast<std::uint64_t>(pageLimit) * readaheadPage)
		return 0;
	const auto before = pages_.size();
	const auto last = std::min<std::uint64_t>(
		(offset + length - 1) / readaheadPage, pageLimit - 1);
	for (auto page = offset / readaheadPage; page <= last; ++page)
		add(static_cast<std::uint32_t>(page), phase);
	return pages_.size() - before;
}

void PageSet::add(std::uint32_t page, std::uint8_t phase)
{
	const auto [found, added] = pages_.try_emplace(page, phase);
	if (!added)
		found->second = std::min(found->second, phase);
}

std::string ReadaheadList::text() const
{
	std::string text{heading};
	text += "\nsystem ";
	text += systemKey;
	text += "\ncode ";
	text += codeKey;
	text += '\n';
	writePages(text, 's', system, {});
	writePages(text, 'c', code, {});
	for (const auto &[path, pages] : files)
		if (usablePath(path))
			writePages(text, 'f', pages, path);
	text += ending;
	text += '\n';
	return text;
}

std::optional<ReadaheadList> ReadaheadList::parse(std::string_view text)
{
	ReadaheadList list;
	std::size_t line_number = 0;
	std::size_t pages = 0;
	while (!text.empty()) {
		const auto end = text.find('\n');
		if (end == std::string_view::npos)
			return std::nullopt;
		auto line = text.substr(0, end);
		text.remove_prefix(end + 1);
		++line_number;
		if (line_number == 1) {
			if (line != heading)
				return std::nullopt;
			continue;
		}
		if (line_number <= 3) {
			const std::string_view name =
				line_number == 2 ? "system " : "code ";
			if (!line.starts_with(name) ||
			    !usableKey(line.substr(name.size())))
				return std::nullopt;
			(line_number == 2 ? list.systemKey : list.codeKey) =
				line.substr(name.size());
			continue;
		}
		if (line == ending)
			return text.empty() ? std::optional{std::move(list)}
					    : std::nullopt;
		if (line.size() < 2 || line[1] != ' ')
			return std::nullopt;
		const char kind = line.front();
		line.remove_prefix(2);
		std::uint32_t phase{}, first{}, count{};
		if (!takeNumber(line, phase, false) ||
		    !takeNumber(line, first, false) ||
		    !takeNumber(line, count, kind != 'f') ||
		    phase >= readaheadPhases || count == 0 ||
		    first >= pageLimit || count > pageLimit - first ||
		    (pages += count) > listPageLimit)
			return std::nullopt;
		PageSet *set{};
		if (kind == 's')
			set = &list.system;
		else if (kind == 'c')
			set = &list.code;
		else if (kind == 'f' && usablePath(line))
			set = &list.files[std::string{line}];
		else
			return std::nullopt;
		for (std::uint32_t index = 0; index < count; ++index)
			set->add(first + index, static_cast<std::uint8_t>(phase));
	}
	return std::nullopt;
}

std::vector<ReadaheadSpan> readaheadPlan(const ReadaheadList &list,
					 std::uint64_t budget)
{
	using Source = ReadaheadSpan::Source;
	struct File {
		Source source{};
		const std::string *path{};
		std::array<std::vector<std::uint32_t>, readaheadPhases> phases;
		/* The pages asked for with others already. */
		std::set<std::uint32_t> joined;
	};
	std::vector<File> files;
	const auto take = [&files](Source source, const std::string *path,
				   const PageSet &pages) {
		auto &file = files.emplace_back(File{.source = source, .path = path});
		for (const auto &[page, phase] : pages.pages())
			file.phases[phase].push_back(page);
	};
	take(Source::code, nullptr, list.code);
	take(Source::system, nullptr, list.system);
	for (const auto &[path, pages] : list.files)
		take(Source::file, &path, pages);

	std::vector<ReadaheadSpan> plan;
	std::uint64_t total = 0;
	/* False when the budget is spent. */
	const auto ask = [&](File &file, std::uint32_t first, std::uint32_t last) {
		for (auto page = first; page <= last; page += requestPages) {
			const auto bytes = std::min(requestPages, last - page + 1) *
				readaheadPage;
			if (total + bytes > budget)
				return false;
			total += bytes;
			plan.push_back({.source = file.source,
					.path = file.path,
					.offset = page * readaheadPage,
					.length = static_cast<std::uint32_t>(bytes)});
		}
		for (auto page = first; page <= last; ++page)
			file.joined.insert(page);
		return true;
	};
	for (std::size_t phase = 0; phase < readaheadPhases; ++phase) {
		for (auto &file : files) {
			std::optional<std::uint32_t> first;
			std::uint32_t last{};
			for (const auto page : file.phases[phase]) {
				if (file.joined.contains(page))
					continue;
				if (first && page - last > joinedGap) {
					if (!ask(file, *first, last))
						return plan;
					first.reset();
				}
				if (!first)
					first = page;
				last = page;
			}
			if (first && !ask(file, *first, last))
				return plan;
		}
	}
	return plan;
}

} // namespace uml::android
