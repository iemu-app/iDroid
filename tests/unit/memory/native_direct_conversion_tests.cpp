// SPDX-License-Identifier: GPL-2.0-or-later
/* A 16 KiB native slot, the host page, stays one shared ("direct") mapping
 * of its backing until a 4 KiB guest operation needs one quarter to differ.
 * The slot then becomes four private quarters built from a snapshot of it.
 * Another carrier can store through the direct slot meanwhile, and the store
 * must not be lost from the native view: the slot is read-only from the
 * snapshot until the private quarters replace it, and a conversion that fails
 * gives the slot its write access back. A store that reaches the slot while it
 * is held read-only waits for the conversion and lands.
 */
#include "allocation_fault.hpp"
#include "frame_accounting.hpp"
#include "mach_vm_region_test_support.hpp"
#include "native_address_space.hpp"
#include "native_window_test_support.hpp"
#include "require.hpp"
#include "scratch_backing.hpp"
#include "uml_darwin_memory.h"

#include <atomic>
#include <cerrno>
#include <chrono>
#include <csetjmp>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <exception>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <pthread.h>
#include <signal.h>
#include <stdexcept>
#include <sys/mman.h>
#include <thread>
#include <unistd.h>

namespace {

constexpr std::size_t guest_page_size = 4096;
constexpr std::size_t marker_offset = 23;
constexpr std::string_view backing_name = "uml-native-direct.XXXXXX";

using uml::memory::testing::AllocationSite;
using uml::testing::ScratchBacking;

using uml::testing::host_page;
using uml::testing::require;

[[nodiscard]] vm_prot_t protection_at(std::uintptr_t address)
{
	const auto region = uml::testing::region_containing(address);
	return region ? region->protection : VM_PROT_NONE;
}

[[nodiscard]] std::byte load(std::uintptr_t address) noexcept
{
	return *reinterpret_cast<volatile const std::byte *>(address);
}

void store(std::uintptr_t address, std::byte value) noexcept
{
	*reinterpret_cast<volatile std::byte *>(address) = value;
}

/* A range of the test window the slot is mapped into. */
class WindowSlot final {
public:
	WindowSlot()
		: address_{uml::testing::reserve_native_test_window(host_page())}
	{
		require(address_ != 0, "native window reservation failed");
		require(uml::testing::release_native_test_window(
			address_, host_page()),
			"native window reservation release failed");
	}

	~WindowSlot()
	{
		(void)munmap(reinterpret_cast<void *>(address_), host_page());
	}

	WindowSlot(const WindowSlot &) = delete;
	WindowSlot &operator=(const WindowSlot &) = delete;

	[[nodiscard]] std::uintptr_t address() const noexcept { return address_; }

private:
	std::uintptr_t address_{};
};

/* The first shadow-page checkpoint a conversion reaches falls after its
 * snapshot and before the private quarters replace the slot. The observer
 * acts there as another carrier would: it stores to a quarter the operation
 * does not touch, if the slot lets it. */
struct ConversionProbe final {
	std::atomic<std::uintptr_t> target{};
	std::atomic<bool> reached{};
	std::atomic<vm_prot_t> protection{VM_PROT_NONE};
	std::atomic<bool> stored{};
	std::byte value{};
};

ConversionProbe probe;

void observe_conversion(AllocationSite site) noexcept
{
	if (site != AllocationSite::native_mapping)
		return;
	const auto target = probe.target.exchange(0, std::memory_order_acq_rel);
	if (target == 0)
		return;
	const auto protection = protection_at(target);
	probe.protection.store(protection, std::memory_order_relaxed);
	probe.reached.store(true, std::memory_order_release);
	if ((protection & VM_PROT_WRITE) == 0)
		return;
	store(target, probe.value);
	probe.stored.store(true, std::memory_order_release);
}

void aStoreDuringTheConversionIsKept()
{
	ScratchBacking backing{backing_name, 4 * guest_page_size};
	WindowSlot slot;
	auto space = uml::memory::native_address_space();
	require(space != nullptr, "native address space unavailable");
	const auto base = slot.address();
	const auto initial_direct = space->direct_mapping_count_for_testing();
	require(darwin_uml_vm_map(reinterpret_cast<void *>(base),
		backing.descriptor(), 0, host_page(), PROT_READ | PROT_WRITE,
		0, 1) == 0, "direct map failed");
	require(space->direct_mapping_count_for_testing() == initial_direct + 1,
		"an aligned map did not become direct");
	const auto sibling = base + 3 * guest_page_size + marker_offset;
	store(sibling, std::byte{0x11});

	probe.value = std::byte{0x5a};
	probe.target.store(sibling, std::memory_order_release);
	uml::memory::testing::set_allocation_observer(observe_conversion);
	const int protected_quarter = darwin_uml_vm_protect(
		reinterpret_cast<void *>(base + guest_page_size),
		guest_page_size, PROT_READ);
	uml::memory::testing::set_allocation_observer(nullptr);
	probe.target.store(0, std::memory_order_release);

	require(protected_quarter == 0, "the quarter protect failed");
	require(space->direct_mapping_count_for_testing() == initial_direct,
		"the quarter protect did not convert the direct slot");
	require(probe.reached.load(std::memory_order_acquire),
		"the conversion reached no shadow-page checkpoint");
	if (probe.stored.load(std::memory_order_acquire))
		require(load(sibling) == probe.value,
			"a store made during the conversion was lost from the "
			"native view");
	require((probe.protection.load(std::memory_order_relaxed) &
		VM_PROT_WRITE) == 0,
		"the direct slot stayed writable while it was converted");
	require((protection_at(sibling) & VM_PROT_WRITE) != 0,
		"the converted sibling quarter lost its write access");
	store(sibling, std::byte{0x22});
	require(load(sibling) == std::byte{0x22},
		"a store after the conversion did not land");
	require(darwin_uml_vm_drop(reinterpret_cast<void *>(
		base + 3 * guest_page_size), guest_page_size) == 0 &&
		backing.get_byte(3 * guest_page_size + marker_offset) ==
			std::byte{0x22},
		"dropping the converted quarter did not publish its store");
	require(darwin_uml_vm_unmap(reinterpret_cast<void *>(base),
		host_page()) == 0 &&
		space->direct_mapping_count_for_testing() == initial_direct,
		"unmapping the converted slot failed");
}

void aFailedConversionKeepsTheSlotWritable()
{
	ScratchBacking backing{backing_name, 4 * guest_page_size};
	WindowSlot slot;
	auto space = uml::memory::native_address_space();
	require(space != nullptr, "native address space unavailable");
	const auto base = slot.address();
	const auto initial_direct = space->direct_mapping_count_for_testing();
	const auto initial_mappings = space->mapping_count_for_testing();
	require(darwin_uml_vm_map(reinterpret_cast<void *>(base),
		backing.descriptor(), 0, host_page(), PROT_READ | PROT_WRITE,
		0, 1) == 0, "direct map failed");

	uml::memory::testing::fail_next_allocation(AllocationSite::native_mapping);
	errno = 0;
	const int protected_quarter = darwin_uml_vm_protect(
		reinterpret_cast<void *>(base + guest_page_size),
		guest_page_size, PROT_READ);
	const int error = errno;
	uml::memory::testing::clear_allocation_failure();
	require(protected_quarter == -1 && error == ENOMEM,
		"the injected conversion failure was not reported");
	require(space->direct_mapping_count_for_testing() == initial_direct + 1 &&
		space->mapping_count_for_testing() == initial_mappings,
		"a failed conversion changed the slot's ownership");
	require((protection_at(base) & (VM_PROT_READ | VM_PROT_WRITE)) ==
		(VM_PROT_READ | VM_PROT_WRITE),
		"a failed conversion left the direct slot without write access");
	store(base + 2 * guest_page_size + marker_offset, std::byte{0x33});
	require(backing.get_byte(2 * guest_page_size + marker_offset) ==
		std::byte{0x33},
		"a store after a failed conversion did not reach the backing");
	require(darwin_uml_vm_unmap(reinterpret_cast<void *>(base),
		host_page()) == 0 &&
		space->direct_mapping_count_for_testing() == initial_direct,
		"unmapping the direct slot failed");
}

/* Another carrier's store that reaches a slot the host holds read-only, while
 * the slot turns from shared to private quarters or back, faults with SIGBUS
 * on Darwin. The kernel then asks darwin_uml_vm_retry_fault(), as the handler
 * below does, which waits for the conversion and answers that the store may
 * run again; the store then lands. The converting thread holds its
 * asynchronous signals meanwhile: kernel code a signal ran there would fault
 * the same way and wait on the lock that thread holds. */
struct HeldStoreProbe final {
	std::atomic<AllocationSite> site{AllocationSite::none};
	std::atomic<std::uintptr_t> target{};
	std::atomic<bool> go{};
	std::atomic<bool> faulted{};
	std::atomic<bool> stored{};
	std::atomic<bool> reached{};
	std::atomic<int> signal{};
	std::atomic<int> answer{-2};
	std::atomic<bool> read_only{};
	std::atomic<bool> signals_held{};
	sigjmp_buf escape{};
	std::byte value{};
};

HeldStoreProbe held;

void retry_like_the_kernel(int signal, siginfo_t *info, void *) noexcept
{
	const auto address = reinterpret_cast<std::uintptr_t>(info->si_addr);
	held.signal.store(signal, std::memory_order_relaxed);
	held.faulted.store(true, std::memory_order_release);
	if (address != held.target.load(std::memory_order_acquire)) {
		held.answer.store(-3, std::memory_order_relaxed);
		siglongjmp(held.escape, 1);
	}
	const int answer = darwin_uml_vm_retry_fault(address, 0, 1);
	held.answer.store(answer, std::memory_order_relaxed);
	if (answer != 1)
		siglongjmp(held.escape, 1);
}

void observe_held_store(AllocationSite site) noexcept
{
	auto expected = site;
	if (site == AllocationSite::none ||
	    !held.site.compare_exchange_strong(expected, AllocationSite::none,
		    std::memory_order_acq_rel))
		return;
	const auto target = held.target.load(std::memory_order_acquire);
	held.read_only.store((protection_at(target) & VM_PROT_WRITE) == 0,
		std::memory_order_relaxed);
	sigset_t mask;
	sigemptyset(&mask);
	(void)pthread_sigmask(SIG_BLOCK, nullptr, &mask);
	held.signals_held.store(sigismember(&mask, SIGALRM) == 1 &&
		sigismember(&mask, SIGUSR1) == 1 &&
		sigismember(&mask, SIGBUS) == 0 &&
		sigismember(&mask, SIGSEGV) == 0, std::memory_order_relaxed);
	held.reached.store(true, std::memory_order_relaxed);
	held.go.store(true, std::memory_order_release);
	/* The store's retry waits for the lock this thread holds, so wait only
	 * until the store has faulted, or has landed without faulting. */
	const auto deadline =
		std::chrono::steady_clock::now() + std::chrono::seconds(5);
	while (!held.faulted.load(std::memory_order_acquire) &&
	       !held.stored.load(std::memory_order_acquire) &&
	       std::chrono::steady_clock::now() < deadline)
		std::this_thread::yield();
}

/* Runs `convert` with a store to `target` from another thread inside the
 * conversion's read-only interval, which `site` marks. */
template<typename Convert>
void storeDuringAConversion(std::uintptr_t target, AllocationSite site,
	std::byte value, Convert &&convert)
{
	held.target.store(target, std::memory_order_release);
	held.go.store(false);
	held.faulted.store(false);
	held.stored.store(false);
	held.reached.store(false);
	held.signal.store(0);
	held.answer.store(-2);
	held.read_only.store(false);
	held.signals_held.store(false);
	held.value = value;

	struct sigaction action {};
	action.sa_sigaction = retry_like_the_kernel;
	action.sa_flags = SA_SIGINFO;
	sigemptyset(&action.sa_mask);
	struct sigaction previous_bus {};
	struct sigaction previous_segv {};
	require(sigaction(SIGBUS, &action, &previous_bus) == 0 &&
		sigaction(SIGSEGV, &action, &previous_segv) == 0,
		"the fault handlers could not be installed");

	std::thread storer{[target] {
		const auto deadline =
			std::chrono::steady_clock::now() + std::chrono::seconds(10);
		while (!held.go.load(std::memory_order_acquire)) {
			if (std::chrono::steady_clock::now() >= deadline)
				return;
			std::this_thread::yield();
		}
		if (sigsetjmp(held.escape, 1) == 0)
			store(target, held.value);
		held.stored.store(true, std::memory_order_release);
	}};
	held.site.store(site, std::memory_order_release);
	uml::memory::testing::set_allocation_observer(observe_held_store);
	const int converted = convert();
	uml::memory::testing::set_allocation_observer(nullptr);
	held.site.store(AllocationSite::none, std::memory_order_release);
	/* A conversion that never reached the interval releases the store now. */
	held.go.store(true, std::memory_order_release);
	storer.join();
	(void)sigaction(SIGBUS, &previous_bus, nullptr);
	(void)sigaction(SIGSEGV, &previous_segv, nullptr);

	require(converted == 0, "the conversion failed");
	require(held.reached.load(), "the conversion reached no read-only interval");
	require(held.read_only.load(),
		"the slot stayed writable while it was converted");
	require(held.signals_held.load(),
		"the converting thread did not hold its asynchronous signals");
	sigset_t mask;
	sigemptyset(&mask);
	(void)pthread_sigmask(SIG_BLOCK, nullptr, &mask);
	require(sigismember(&mask, SIGALRM) == 0,
		"the conversion did not give the thread its signals back");
	require(held.faulted.load() && held.signal.load() == SIGBUS,
		"a store to the read-only slot did not fault with SIGBUS");
	require(held.answer.load() == 1,
		"the retry did not let the held store run again");
	require(held.stored.load() && load(target) == value,
		"the held store did not land once the slot settled");
}

void aHeldStoreWaitsForTheConversion()
{
	ScratchBacking backing{backing_name, 4 * guest_page_size};
	WindowSlot slot;
	auto space = uml::memory::native_address_space();
	require(space != nullptr, "native address space unavailable");
	const auto base = slot.address();
	const auto initial_direct = space->direct_mapping_count_for_testing();
	const auto sibling = base + 3 * guest_page_size + marker_offset;
	require(darwin_uml_vm_map(reinterpret_cast<void *>(base),
		backing.descriptor(), 0, host_page(), PROT_READ | PROT_WRITE,
		0, 1) == 0, "direct map failed");

	/* Shared to private quarters: a quarter protect converts the slot. */
	storeDuringAConversion(sibling, AllocationSite::native_mapping,
		std::byte{0x41}, [&] {
			return darwin_uml_vm_protect(
				reinterpret_cast<void *>(base + guest_page_size),
				guest_page_size, PROT_READ);
		});
	require(space->direct_mapping_count_for_testing() == initial_direct,
		"the quarter protect did not convert the direct slot");
	require(darwin_uml_vm_protect(
		reinterpret_cast<void *>(base + guest_page_size),
		guest_page_size, PROT_READ | PROT_WRITE) == 0,
		"the quarter could not be made writable again");

	/* Private quarters to shared: a whole-slot map replaces the shadow. */
	storeDuringAConversion(sibling, AllocationSite::native_direct_record,
		std::byte{0x42}, [&] {
			return darwin_uml_vm_map(reinterpret_cast<void *>(base),
				backing.descriptor(), 0, host_page(),
				PROT_READ | PROT_WRITE, 0, 1);
		});
	require(space->direct_mapping_count_for_testing() == initial_direct + 1,
		"the whole-slot map did not replace the shadow");
	require(backing.get_byte(3 * guest_page_size + marker_offset) ==
		std::byte{0x42},
		"the held store did not reach the shared page");
	require(darwin_uml_vm_unmap(reinterpret_cast<void *>(base),
		host_page()) == 0 &&
		space->direct_mapping_count_for_testing() == initial_direct,
		"unmapping the slot failed");
}

/* The table of the kernel's direct ranges names the frame a kernel write
 * through a buffer reaches. A shadow over part of a recorded direct slot, or
 * the conversion of the slot to shadows, ends that mapping: the slot's pages
 * must not resolve to the frame the direct mapping named, which a kernel
 * write with the user word absent would publish at instead of the real one. */
void aShadowEndsTheDirectRangeItCovers()
{
	using uml::memory::FrameAccounting;
	ScratchBacking backing{backing_name, 4 * guest_page_size};
	ScratchBacking other{backing_name, 4 * guest_page_size};
	WindowSlot slot;
	auto space = uml::memory::native_address_space();
	require(space != nullptr, "native address space unavailable");
	const auto base = slot.address();
	const auto resolves = [&](std::uintptr_t address) {
		int descriptor = -1;
		std::uint64_t offset = 0;
		return FrameAccounting::resolve_direct(
			reinterpret_cast<const void *>(address), descriptor, offset);
	};
	require(darwin_uml_vm_map(reinterpret_cast<void *>(base),
		backing.descriptor(), 0, host_page(), PROT_READ | PROT_WRITE,
		0, 1) == 0, "direct map failed");
	require(resolves(base) && resolves(base + 3 * guest_page_size),
		"a direct map was not recorded for kernel writes");

	/* A 4 KiB map of another backing inside the slot is a shadow. */
	require(darwin_uml_vm_map(reinterpret_cast<void *>(base + guest_page_size),
		other.descriptor(), 0, guest_page_size, PROT_READ | PROT_WRITE,
		0, 1) == 0, "the shadow map failed");
	require(!resolves(base + guest_page_size + 0x10),
		"a shadow still resolved to the direct mapping it replaced");
	require(!resolves(base + 3 * guest_page_size),
		"a slot converted to shadows still resolved to its direct mapping");
	require(darwin_uml_vm_unmap(reinterpret_cast<void *>(base),
		host_page()) == 0, "unmapping the shadows failed");

	/* A quarter protect converts a direct slot the same way. */
	require(darwin_uml_vm_map(reinterpret_cast<void *>(base),
		backing.descriptor(), 0, host_page(), PROT_READ | PROT_WRITE,
		0, 1) == 0, "direct map failed");
	require(resolves(base + 2 * guest_page_size));
	require(darwin_uml_vm_protect(reinterpret_cast<void *>(base + guest_page_size),
		guest_page_size, PROT_READ) == 0, "the quarter protect failed");
	require(!resolves(base + 2 * guest_page_size),
		"a converted slot still resolved to its direct mapping");
	require(darwin_uml_vm_unmap(reinterpret_cast<void *>(base),
		host_page()) == 0, "unmapping the converted slot failed");
}

/* Kernel uaccess asks whether a page of a direct slot needs a refresh, and a
 * slot the space maps directly answers without the space's lock. The answer
 * follows the slot: a slot converted to shadows answers that a shadow holds
 * it, one unmapped and taken by another space answers that it is that
 * space's, and a retired space answers nothing. */
void theUnlockedAnswerFollowsTheSlot()
{
	ScratchBacking backing{backing_name, 4 * guest_page_size};
	WindowSlot slot;
	const auto base = slot.address();
	uml::memory::NativeAddressSpace first;
	uml::memory::NativeAddressSpace second;
	const auto sync = [](uml::memory::NativeAddressSpace &space,
				  std::uintptr_t page) {
		errno = 0;
		return space.sync_direct_unless_shadow(page, guest_page_size);
	};
	require(first.map_direct(base, backing.descriptor(), 0, host_page(),
		PROT_READ | PROT_WRITE) == 0, "direct map failed");
	for (std::size_t quarter = 0; quarter < 4; ++quarter)
		require(sync(first, base + quarter * guest_page_size) == 0,
			"a direct slot did not answer as direct");
	errno = 0;
	require(first.sync_direct_unless_shadow(base + guest_page_size,
		2 * guest_page_size) == 0,
		"a range inside a direct slot did not answer as direct");

	/* A quarter of another offset makes the slot four shadows. */
	require(first.map(base + guest_page_size, backing.descriptor(),
		3 * guest_page_size, guest_page_size,
		PROT_READ | PROT_WRITE) == 0, "the shadow map failed");
	require(first.direct_mapping_count_for_testing() == 0,
		"the shadow map did not convert the slot");
	require(sync(first, base + 2 * guest_page_size) == 1,
		"a converted slot still answered as direct");
	require(first.unmap(base, host_page()) == 0,
		"unmapping the shadows failed");

	require(first.map_direct(base, backing.descriptor(), 0, host_page(),
		PROT_READ | PROT_WRITE) == 0 && sync(first, base) == 0,
		"a slot mapped directly again did not answer as direct");
	require(first.unmap_direct(base, host_page()) == 0,
		"the direct unmap failed");
	require(second.map_direct(base, backing.descriptor(), 0, host_page(),
		PROT_READ | PROT_WRITE) == 0, "another space's direct map failed");
	require(sync(first, base) == -1 && errno == EBUSY,
		"an unmapped slot still answered as the space's own");
	require(sync(second, base) == 0,
		"the slot's new owner did not answer as direct");
	second.retire();
	require(sync(second, base) == -1 && errno == ESHUTDOWN,
		"a retired space answered for a slot");
}

} // namespace

int main()
{
	try {
		uml::testing::NativeTestWindowScope window;
		require(window.entered(), "could not configure the native window");
		aStoreDuringTheConversionIsKept();
		aFailedConversionKeepsTheSlotWritable();
		aHeldStoreWaitsForTheConversion();
		aShadowEndsTheDirectRangeItCovers();
		theUnlockedAnswerFollowsTheSlot();
	} catch (const std::exception &error) {
		std::fprintf(stderr, "FAIL: %s\n", error.what());
		return EXIT_FAILURE;
	}
	std::puts("PASS: direct slot conversion keeps concurrent stores");
	return EXIT_SUCCESS;
}
