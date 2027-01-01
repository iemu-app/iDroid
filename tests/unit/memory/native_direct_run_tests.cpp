// SPDX-License-Identifier: GPL-2.0-or-later
/* A large range mapped directly at once, as guest RAM is, is one run in the
 * native address space's records and in the process's. What changes a part of
 * it unfolds the blocks around that part into records of their own, and every
 * answer about a slot is the one a record for each slot would give. */
#include "native_address_space.hpp"
#include "native_window_test_support.hpp"
#include "page_runs.hpp"
#include "require.hpp"
#include "scratch_backing.hpp"

#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <exception>
#include <sys/mman.h>

namespace {

using uml::memory::NativeAddressSpace;
using uml::testing::host_page;
using uml::testing::require;
using uml::testing::ScratchBacking;
using Runs = uml::memory::PageRuns<int>;

constexpr std::size_t guest_page = 4096;
constexpr std::size_t length = std::size_t{64} << 20;
constexpr std::uintptr_t block = Runs::block;
constexpr int read_write = PROT_READ | PROT_WRITE;

void store(std::uintptr_t address, std::byte value) noexcept
{
	*reinterpret_cast<volatile std::byte *>(address) = value;
}

void aRunIsFoundAndCut()
{
	Runs runs;
	const auto add = [&runs](std::uintptr_t begin, std::uintptr_t end,
				 int value) {
		runs.prepare();
		runs.add({begin, end, value});
	};
	const auto cut = [&runs](std::uintptr_t begin, std::uintptr_t end) {
		runs.prepare();
		runs.cut(begin, end);
	};
	require(runs.find(block) == nullptr &&
		runs.overlap(0, 100 * block) == nullptr, "an empty index has a run");
	add(20 * block, 30 * block, 2);
	add(2 * block, 10 * block, 1);
	require(runs.find(2 * block - 1) == nullptr &&
		runs.find(2 * block)->value == 1 &&
		runs.find(10 * block - 1)->value == 1 &&
		runs.find(10 * block) == nullptr &&
		runs.find(20 * block)->value == 2, "a run's bounds are wrong");
	require(runs.overlap(0, 2 * block) == nullptr &&
		runs.overlap(0, 2 * block + 1)->value == 1 &&
		runs.overlap(10 * block, 20 * block) == nullptr &&
		runs.overlap(9 * block, 40 * block)->value == 1 &&
		runs.overlap(10 * block, 40 * block)->value == 2 &&
		runs.overlap(5 * block, 5 * block) == nullptr,
		"an overlap is wrong");
	cut(4 * block, 5 * block);
	require(runs.all().size() == 3 && runs.find(4 * block) == nullptr &&
		runs.find(4 * block - 1)->value == 1 &&
		runs.find(5 * block)->end == 10 * block,
		"a cut inside a run is wrong");
	cut(2 * block, 3 * block);
	cut(9 * block, 10 * block);
	require(runs.all().size() == 3 && runs.find(2 * block) == nullptr &&
		runs.find(3 * block)->end == 4 * block &&
		runs.find(5 * block)->end == 9 * block,
		"a cut at a run's end is wrong");
	cut(3 * block, 4 * block);
	require(runs.all().size() == 2 && runs.find(3 * block) == nullptr &&
		runs.find(20 * block)->value == 2, "a whole run was not cut");
}

void aChangeUnfoldsWholeBlocks()
{
	const Runs::Run run{block + host_page(), 5 * block + host_page(), 0};
	using Part = std::pair<std::uintptr_t, std::uintptr_t>;
	const auto page = host_page();
	require(Runs::blocks(run, 2 * block + page, 2 * block + 2 * page) ==
		Part{2 * block, 3 * block}, "a page unfolds more than its block");
	require(Runs::blocks(run, 3 * block - page, 3 * block + page) ==
		Part{2 * block, 4 * block}, "two blocks' pages unfold wrongly");
	require(Runs::blocks(run, 0, block + 2 * page) ==
		Part{run.begin, 2 * block}, "the first block is not clipped");
	require(Runs::blocks(run, 5 * block, 9 * block) ==
		Part{5 * block, run.end}, "the last block is not clipped");
	require(Runs::blocks(run, 3 * block, 4 * block) ==
		Part{3 * block, 4 * block}, "a whole block unfolds its neighbour");
}

[[nodiscard]] int sync(const NativeAddressSpace &space, std::uintptr_t address)
{
	errno = 0;
	return space.sync_direct_unless_shadow(address, 1);
}

/* A range of the test window, released again so that it can be mapped. */
class Window final {
public:
	Window() : address_{uml::testing::reserve_native_test_window(length)}
	{
		require(address_ != 0 && uml::testing::release_native_test_window(
			address_, length), "the native window is unavailable");
	}
	~Window() { (void)munmap(reinterpret_cast<void *>(address_), length); }
	Window(const Window &) = delete;
	Window &operator=(const Window &) = delete;
	[[nodiscard]] std::uintptr_t address() const noexcept { return address_; }

private:
	std::uintptr_t address_{};
};

void aLargeMappingAnswersSlotBySlot()
{
	constexpr std::size_t shift = 1 << 20;
	ScratchBacking backing{"uml-native-run.XXXXXX", length + shift};
	Window window;
	const auto base = window.address();
	const auto page = host_page();
	const auto slots = length / page;
	NativeAddressSpace first;
	NativeAddressSpace second;
	require(first.map_direct(base, backing.descriptor(), shift, length,
		read_write) == 0 &&
		first.direct_mapping_count_for_testing() == slots,
		"the large direct map failed");
	for (const auto offset : {std::size_t{0}, length / 2, length - page}) {
		require(sync(first, base + offset) == 0,
			"a slot of the run did not answer as direct");
		require(sync(second, base + offset) == -1 && errno == EBUSY,
			"a slot of another space's run was given away");
		store(base + offset + 5, std::byte{0x41});
		require(backing.get_byte(static_cast<off_t>(shift + offset + 5)) ==
			std::byte{0x41}, "a store to the run missed its backing");
	}
	require(second.map_direct(base + length / 2, backing.descriptor(), 0,
		page, read_write) == -1 && errno == EBUSY,
		"another space mapped over a run");
	require(second.map_direct(base, backing.descriptor(), 0, length,
		read_write) == -1 && errno == EBUSY,
		"another space mapped a run over a run");

	/* One quarter differs: its slot becomes a shadow, its neighbours stay
	 * what they were. */
	const auto middle = base + length / 2 + 3 * page;
	require(first.map(middle + guest_page, backing.descriptor(), 0, guest_page,
		read_write) == 0 &&
		first.direct_mapping_count_for_testing() == slots - 1 &&
		sync(first, middle) == 1 && sync(first, middle - page) == 0 &&
		sync(first, middle + page) == 0,
		"a shadow inside the run changed more than its slot");
	for (const auto neighbour : {middle - page, middle + page}) {
		store(neighbour + 9, std::byte{0x52});
		require(backing.get_byte(static_cast<off_t>(
			shift + (neighbour - base) + 9)) == std::byte{0x52},
			"a neighbour of the shadow lost its backing");
	}
	/* The same quarter of its own backing again is no change. */
	const auto repeated = base + 7 * page;
	require(first.map(repeated + guest_page, backing.descriptor(),
		shift + 7 * page + guest_page, guest_page, read_write) == 0 &&
		sync(first, repeated) == 0 &&
		first.direct_mapping_count_for_testing() == slots - 1,
		"a repeated quarter of the run converted its slot");

	require(first.protect_direct(base + 2 * block, page, PROT_READ) == 0 &&
		first.retry_direct(base + 2 * block, false, true) == 0 &&
		first.retry_direct(base + 2 * block + page, false, true) == 1 &&
		first.retry_direct(base + length - page, false, true) == 1,
		"a protected slot of the run changed its neighbours");
	require(first.unmap_direct(base + page, 2 * page) == 0 &&
		first.direct_mapping_count_for_testing() == slots - 3 &&
		sync(first, base) == 0 && sync(first, base + 3 * page) == 0,
		"an unmap inside the run changed more than its slots");
	require(second.map_direct(base + page, backing.descriptor(), 0, page,
		read_write) == 0 && sync(second, base + page) == 0,
		"a slot unmapped from the run was not given back");

	first.retire();
	require(second.map_direct(base + length / 2, backing.descriptor(),
		shift + length / 2, length / 2, read_write) == 0 &&
		sync(second, base + length - page) == 0,
		"a retired space kept its run");
	store(base + length - 1, std::byte{0x63});
	require(backing.get_byte(static_cast<off_t>(shift + length - 1)) ==
		std::byte{0x63}, "the next owner's run has the wrong backing");
	second.retire();
}

/* A run mapped over records, and records over a run. */
void aMappingReplacesWhatWasThere()
{
	ScratchBacking backing{"uml-native-run.XXXXXX", 2 * length};
	Window window;
	const auto base = window.address();
	const auto page = host_page();
	NativeAddressSpace space;
	require(space.map_direct(base + 4 * page, backing.descriptor(), 0, page,
		read_write) == 0 && space.map_direct(base, backing.descriptor(), 0,
			length, read_write) == 0 &&
		space.direct_mapping_count_for_testing() == length / page,
		"a large map over a mapped slot failed");
	require(space.unmap_direct(base, length) == 0 &&
		space.direct_mapping_count_for_testing() == 0,
		"the large unmap failed");
	require(space.map_direct(base, backing.descriptor(), 0, length,
		read_write) == 0 && space.map_direct(base, backing.descriptor(),
			length, length, read_write) == 0 &&
		space.direct_mapping_count_for_testing() == length / page,
		"a large map over a run failed");
	store(base + block, std::byte{0x74});
	require(backing.get_byte(static_cast<off_t>(length + block)) ==
		std::byte{0x74}, "the run kept its former backing");
	require(space.unmap_direct(base, length) == 0 &&
		space.direct_mapping_count_for_testing() == 0,
		"unmapping a whole run failed");
}

} // namespace

int main()
{
	try {
		uml::testing::NativeTestWindowScope window;
		require(window.entered(), "could not configure the native window");
		aRunIsFoundAndCut();
		aChangeUnfoldsWholeBlocks();
		aLargeMappingAnswersSlotBySlot();
		aMappingReplacesWhatWasThere();
	} catch (const std::exception &error) {
		std::fprintf(stderr, "FAIL: %s\n", error.what());
		return EXIT_FAILURE;
	}
	std::puts("PASS: a large direct mapping is one run");
	return EXIT_SUCCESS;
}
