// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>

namespace uml::platform {

/*
 * Who hears of the guest's reads of host files while a start is recorded
 * (device/block/boot_readahead.hpp).
 *
 * The two places that read a host file for the guest, the kernel's block
 * device (runtime/kernel_waits.cpp) and the shared directories (device/files),
 * report each read after it is made. With no observer a report is one load. An
 * observer is called on the reading thread, stays for the life of the process
 * and may be called for a moment after it is taken back.
 */
struct ReadObserver {
	void (*disk)(int descriptor, std::uint64_t offset, std::size_t length) noexcept;
	void (*file)(int descriptor, std::uint64_t offset, std::size_t length) noexcept;
};

inline std::atomic<const ReadObserver *> read_observer{};

inline void observe_disk_read(int descriptor, std::uint64_t offset,
			      long length) noexcept
{
	const auto *const observer = read_observer.load(std::memory_order_acquire);
	if (observer != nullptr && length > 0)
		observer->disk(descriptor, offset, static_cast<std::size_t>(length));
}

inline void observe_file_read(int descriptor, std::uint64_t offset,
			      long length) noexcept
{
	const auto *const observer = read_observer.load(std::memory_order_acquire);
	if (observer != nullptr && length > 0)
		observer->file(descriptor, offset, static_cast<std::size_t>(length));
}

} // namespace uml::platform
