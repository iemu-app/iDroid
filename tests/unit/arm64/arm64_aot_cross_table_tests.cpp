// SPDX-License-Identifier: GPL-2.0-or-later
/* The cross-library lookup of the ahead-of-time runtime: the table rewritten
 * code branches through (aot_runtime.hpp: CrossTable) finds, for every
 * address, the entry the scan over its entries finds, whatever the guess in
 * its hint holds, and keeps the layout the generated code reads
 * (tools/aot/rewrite.py).
 *
 * argv[1] is the directory of tools/aot, whose rewrite.py states the offsets
 * the table is held to. */
#include "cpu/arm64/aot/aot_runtime.hpp"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <fstream>
#include <random>
#include <sstream>
#include <string>
#include <vector>

namespace {

namespace aot = uml::cpu::arm64::aot;
using Table = aot::CrossTable;
using Entry = aot::CrossEntry;

#define require(condition) \
	do { \
		if (!(condition)) { \
			std::fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, \
				#condition); \
			return false; \
		} \
	} while (false)

/* The layout the blob's thunks read, and the size of what each of an executor
 * thread's tables holds. */
static_assert(sizeof(Entry) == 40);
static_assert(offsetof(Entry, bias) == 16 && offsetof(Entry, pages) == 24);
static_assert(Table::capacity == 128);
static_assert(Table::hint_slots == 512);
static_assert(offsetof(Table, entries) > offsetof(Table, remembered));
static_assert(sizeof(Table) == 138880);

constexpr std::uint64_t max_address = ~std::uint64_t{0};

/* A table's entries as the binder writes them: any order, then sealed. */
struct Range final {
	std::uint64_t low, high;
};

void load(Table &table, const std::vector<Range> &ranges)
{
	table.count = ranges.size();
	for (std::size_t at = 0; at < ranges.size(); ++at)
		table.entries[at] = {ranges[at].low, ranges[at].high,
			ranges[at].low, nullptr, static_cast<std::uint32_t>(at), 0};
	table.seal();
}

/* Whether no range is empty and none overlaps another. */
bool sound_ranges(const std::vector<Range> &ranges)
{
	auto sorted = ranges;
	std::sort(sorted.begin(), sorted.end(),
		[](const Range &a, const Range &b) { return a.low < b.low; });
	for (std::size_t at = 0; at < sorted.size(); ++at)
		if (sorted[at].low >= sorted[at].high ||
		    (at != 0 && sorted[at - 1].high > sorted[at].low))
			return false;
	return true;
}

/* `count` ranges that do not overlap: some adjacent, some a byte or a page
 * or a gigabyte apart, some of a byte, some of megabytes, edges on the
 * hint's regions, and (`top`) up against the end of the address space. */
std::vector<Range> disjoint_ranges(std::mt19937_64 &rng, std::size_t count,
	bool top)
{
	std::vector<Range> ranges;
	std::uint64_t cursor = top ? max_address - (std::uint64_t{count} << 30) :
		0x1000 + (rng() & 0x7fff'ffff'ffffULL);
	for (std::size_t at = 0; at < count; ++at) {
		std::uint64_t gap = 0;
		switch (rng() % 5) {
		case 0:
			gap = 0;
			break;
		case 1:
			gap = 1 + rng() % 16;
			break;
		case 2:
			gap = 4096 * (1 + rng() % 8);
			break;
		case 3:
			gap = (rng() % 3) << Table::hint_shift;
			break;
		default:
			gap = rng() % (std::uint64_t{1} << 28);
			break;
		}
		std::uint64_t size = 0;
		switch (rng() % 4) {
		case 0:
			size = 1 + rng() % 64;
			break;
		case 1:
			size = 4096 * (1 + rng() % 64);
			break;
		case 2:
			size = (1 + rng() % 4) << Table::hint_shift;
			break;
		default:
			size = 1 + rng() % (std::uint64_t{1} << 23);
			break;
		}
		if (cursor > max_address - gap - size - 1)
			break;
		const auto low = cursor + gap;
		ranges.push_back({low, low + size});
		cursor = low + size;
	}
	return ranges;
}

/* `count` ranges that may overlap, nest, repeat, share a start, or hold
 * nothing. */
std::vector<Range> tangled_ranges(std::mt19937_64 &rng, std::size_t count)
{
	std::vector<Range> ranges;
	const std::uint64_t base = 0x7000'0000'0000ULL;
	for (std::size_t at = 0; at < count; ++at) {
		const auto low = base + (rng() % 64) * 4096;
		switch (rng() % 6) {
		case 0:
			ranges.push_back({low, low}); // empty
			break;
		case 1:
			ranges.push_back({low + 8, low}); // inverted
			break;
		case 2:
			ranges.push_back({low, low + 4096 * (1 + rng() % 4)});
			ranges.push_back(ranges.back()); // repeated
			break;
		default:
			ranges.push_back({low, low + 4096 * (1 + rng() % 16)});
			break;
		}
	}
	if (ranges.size() > Table::capacity)
		ranges.resize(Table::capacity);
	return ranges;
}

/* The addresses to ask: both sides of every edge, between entries, random
 * ones everywhere and inside, and the edges of the hint's regions. */
std::vector<std::uint64_t> probes(std::mt19937_64 &rng,
	const std::vector<Range> &ranges, std::size_t random)
{
	std::vector<std::uint64_t> out{0, 1, max_address, max_address - 1,
		std::uint64_t{1} << 63};
	std::uint64_t lowest = max_address, highest = 0;
	for (const auto &range : ranges) {
		lowest = std::min(lowest, range.low);
		highest = std::max(highest, range.high);
		for (const std::uint64_t edge : {range.low, range.high})
			for (const std::int64_t shift : {-2, -1, 0, 1, 2})
				out.push_back(edge + static_cast<std::uint64_t>(shift));
		out.push_back(range.low + (range.high - range.low) / 2);
	}
	for (std::size_t at = 0; at < random && !ranges.empty(); ++at) {
		const auto &range = ranges[rng() % ranges.size()];
		switch (rng() % 4) {
		case 0:
			out.push_back(rng());
			break;
		case 1:
			out.push_back(lowest - (rng() % (std::uint64_t{1} << 21)) +
				rng() % (highest - lowest + (std::uint64_t{1} << 22)));
			break;
		case 2:
			out.push_back(range.low +
				rng() % (range.high > range.low ? range.high - range.low : 1));
			break;
		default: {
			const auto region = (range.low >> Table::hint_shift) +
				rng() % 8 - 2;
			out.push_back((region << Table::hint_shift) +
				static_cast<std::uint64_t>(rng() % 3) - 1);
			break;
		}
		}
	}
	return out;
}

/* find() equals the scan for every probe, and learns the entry it found. */
bool find_equals_the_scan(Table &table, const std::vector<std::uint64_t> &asks,
	std::size_t &found, std::size_t &missed)
{
	for (const auto address : asks) {
		const auto *const want = table.find_by_scan(address);
		const auto *const have = table.find(address);
		if (want != have) {
			std::fprintf(stderr, "address %llx: scan %p, find %p (count %llu "
				"indexed %d)\n", static_cast<unsigned long long>(address),
				static_cast<const void *>(want),
				static_cast<const void *>(have),
				static_cast<unsigned long long>(table.count),
				table.indexed ? 1 : 0);
		}
		require(want == have);
		if (have != nullptr) {
			++found;
			/* An indexed table learns the entry it answered with. */
			if (table.indexed)
				require(table.hint[Table::hint_slot(address)] ==
					static_cast<std::size_t>(have - table.entries.data()));
		} else {
			++missed;
		}
	}
	return true;
}

/* Each size of table, disjoint: find() is indexed and equals the scan, with
 * the entries sorted. */
bool disjoint_tables_equal_the_scan()
{
	std::mt19937_64 rng{20261127};
	std::size_t found = 0, missed = 0, tables = 0;
	for (const std::size_t size : {std::size_t{0}, std::size_t{1},
		     std::size_t{2}, std::size_t{3}, std::size_t{63},
		     std::size_t{64}, std::size_t{65}, std::size_t{109},
		     std::size_t{127}, std::size_t{128}}) {
		for (const bool top : {false, true}) {
			for (int round = 0; round < 4; ++round) {
				auto ranges = disjoint_ranges(rng, size, top);
				if (ranges.size() != size)
					continue;
				/* The binder hands the entries over in any order. */
				std::shuffle(ranges.begin(), ranges.end(), rng);
				Table table{};
				load(table, ranges);
				require(table.count == size);
				require(table.indexed);
				for (std::size_t at = 1; at < size; ++at)
					require(table.entries[at - 1].low < table.entries[at].low);
				require(find_equals_the_scan(table,
					probes(rng, ranges, 20000), found, missed));
				++tables;
			}
		}
	}
	require(tables >= 60);
	require(found > 100000 && missed > 100000);
	std::printf("disjoint tables: %zu tables, %zu addresses held, %zu not\n",
		tables, found, missed);
	return true;
}

/* Tables the hint cannot serve (overlapping, repeated, empty or inverted
 * entries): the answer is the scan's, the first entry of the table that
 * holds the address. */
bool tangled_tables_equal_the_scan()
{
	std::mt19937_64 rng{424242};
	std::size_t found = 0, missed = 0, indexed = 0, scanned = 0;
	for (int round = 0; round < 400; ++round) {
		const auto ranges = tangled_ranges(rng, 1 + rng() % 40);
		Table table{};
		load(table, ranges);
		require(table.indexed == sound_ranges(ranges));
		(table.indexed ? indexed : scanned) += 1;
		require(find_equals_the_scan(table, probes(rng, ranges, 400), found,
			missed));
	}
	/* Both kinds of table must have been met. */
	require(indexed > 0 && scanned > 100);
	std::printf("tangled tables: %zu served by the hint, %zu by the scan\n",
		indexed, scanned);
	return true;
}

/* Entries that touch, that end a byte before the next, and addresses just
 * outside: no guess can take an address into the wrong entry. */
bool neighbours_never_blur()
{
	for (const std::uint64_t gap : {std::uint64_t{0}, std::uint64_t{1}}) {
		std::vector<Range> ranges;
		std::uint64_t cursor = std::uint64_t{5} << Table::hint_shift;
		for (int at = 0; at < 100; ++at) {
			const std::uint64_t size = 1 + (at % 7) * 4096;
			ranges.push_back({cursor, cursor + size});
			cursor += size + gap;
		}
		Table table{};
		load(table, ranges);
		require(table.indexed);
		for (std::size_t at = 0; at < ranges.size(); ++at) {
			require(table.find(ranges[at].low) == &table.entries[at]);
			require(table.find(ranges[at].high - 1) == &table.entries[at]);
			const auto *const after = table.find(ranges[at].high);
			if (gap == 0 && at + 1 < ranges.size())
				require(after == &table.entries[at + 1]);
			else
				require(after == nullptr);
			if (at != 0 && gap == 1)
				require(table.find(ranges[at].low - 1) == nullptr);
		}
	}
	std::printf("adjacent entries and one-byte gaps: no address blurs\n");
	return true;
}

/* A table the binder rebuilds in place keeps the guesses of the one before:
 * none may change an answer, whatever the new table is (shorter than a
 * guess, shifted, overlapping, empty, the same). */
bool a_stale_hint_never_changes_an_answer()
{
	std::mt19937_64 rng{777};
	Table table{};
	std::size_t found = 0, missed = 0, rebuilds = 0;
	auto ranges = disjoint_ranges(rng, 109, false);
	load(table, ranges);
	require(find_equals_the_scan(table, probes(rng, ranges, 30000), found,
		missed));
	for (int round = 0; round < 60; ++round) {
		std::vector<Range> next;
		switch (round % 6) {
		case 0:
			next = disjoint_ranges(rng, 1 + rng() % 4, false); // fewer
			break;
		case 1:
			next = ranges; // the same table, rebuilt
			break;
		case 2:
			next = disjoint_ranges(rng, 128, false); // other places
			break;
		case 3:
			next = tangled_ranges(rng, 30); // not indexable
			break;
		case 4:
			next.clear(); // nothing
			break;
		default:
			next = disjoint_ranges(rng, 109, false);
			break;
		}
		std::shuffle(next.begin(), next.end(), rng);
		load(table, next);
		++rebuilds;
		auto asks = probes(rng, next.empty() ? ranges : next, 3000);
		const auto old_asks = probes(rng, ranges, 3000);
		asks.insert(asks.end(), old_asks.begin(), old_asks.end());
		require(find_equals_the_scan(table, asks, found, missed));
		/* The next round starts from what this one learned. */
		if (round % 6 == 5)
			ranges = next;
	}
	/* The entries past `count` still hold the old table's: a guess that
	 * names one is no answer. */
	const std::vector<Range> few{{0x10, 0x20}, {0x30, 0x40}};
	Table shrunk{};
	const auto many = disjoint_ranges(rng, 128, false);
	load(shrunk, many);
	require(find_equals_the_scan(shrunk, probes(rng, many, 50000), found,
		missed));
	load(shrunk, few);
	require(find_equals_the_scan(shrunk, probes(rng, many, 50000), found,
		missed));
	require(shrunk.find(0x18) == &shrunk.entries[0]);
	require(shrunk.find(many[0].low) == nullptr);
	std::printf("stale guesses: %zu rebuilds, %zu addresses held, %zu not\n",
		rebuilds, found, missed);
	return true;
}

/* The generated code's offsets, as the generator states them: the line that
 * assigns `names` (a comma-separated list) holds `count` numbers. */
bool read_offsets(const std::string &source, const char *names,
	unsigned long long (&values)[4], int count)
{
	const auto at = source.find(std::string{"\n"} + names + " =");
	if (at == std::string::npos)
		return false;
	const auto equals = source.find('=', at);
	const std::string line = source.substr(equals + 1,
		source.find('\n', equals) - equals - 1);
	return std::sscanf(line.c_str(), " %llu, %llu, %llu, %llu", &values[0],
		&values[1], &values[2], &values[3]) == count;
}

bool the_generator_states_the_offsets(const char *path)
{
	std::ifstream file{std::string{path} + "/rewrite.py"};
	require(file.good());
	std::stringstream text;
	text << file.rdbuf();
	const auto source = text.str();
	unsigned long long calls[4]{}, features[4]{}, transfer[4]{},
		remembered[4]{}, entry[4]{};
	require(read_offsets(source, "XTAB_REFILL, XTAB_LOOKUP, XTAB_MOPS, XTAB_POLL",
		calls, 4));
	require(read_offsets(source, "XTAB_FEATURES", features, 1));
	require(read_offsets(source, "XTAB_TRANSFER", transfer, 1));
	require(read_offsets(source, "XTAB_VERSION, XTAB_REMEMBERED", remembered,
		2));
	require(read_offsets(source, "CROSS_BIAS, CROSS_PAGES", entry, 2));
	require(calls[0] == offsetof(Table, refill));
	require(calls[1] == offsetof(Table, lookup));
	require(calls[2] == offsetof(Table, mops));
	require(calls[3] == offsetof(Table, poll));
	require(features[0] == offsetof(Table, host_features));
	require(transfer[0] == offsetof(Table, transfer));
	require(remembered[0] == offsetof(Table, version));
	require(remembered[1] == offsetof(Table, remembered));
	require(entry[0] == offsetof(Entry, bias));
	require(entry[1] == offsetof(Entry, pages));
	std::printf("rewrite.py reads the table at %llu, %llu, %llu, %llu, %llu, "
		"%llu, %llu, %llu and the entry at %llu, %llu\n", calls[0], calls[1],
		calls[2], calls[3], features[0], transfer[0], remembered[0],
		remembered[1], entry[0], entry[1]);
	return true;
}

} // namespace

int main(int argc, char **argv)
{
	if (argc != 2) {
		std::fprintf(stderr, "usage: %s <tools/aot directory>\n", argv[0]);
		return 2;
	}
	const bool ok = the_generator_states_the_offsets(argv[1]) &&
		disjoint_tables_equal_the_scan() && tangled_tables_equal_the_scan() &&
		neighbours_never_blur() && a_stale_hint_never_changes_an_answer();
	if (!ok)
		return 1;
	std::printf("the cross-library lookup finds what the scan finds\n");
	return 0;
}
