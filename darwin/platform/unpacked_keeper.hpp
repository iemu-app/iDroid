// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <span>

namespace uml::platform {

/*
 * Who keeps the pieces of the system disk's compressed files that the guest has
 * decompressed (device/block/unpacked_files.hpp). The guest's kernel gives each
 * piece with the position of its file's inode on the disk and the piece's place
 * in the file; the answer is whether the host has it now, and false ends the
 * guest's offers for that file. A keeper is called on the giving thread, stays
 * for the life of the process and may be called for a moment after it is taken
 * back.
 */
using UnpackedKeeper = bool (*)(std::uint64_t position, std::uint32_t chunk,
				std::span<const std::byte> data) noexcept;

inline std::atomic<UnpackedKeeper> unpacked_keeper{};

inline bool keep_unpacked(std::uint64_t position, std::uint32_t chunk,
			  std::span<const std::byte> data) noexcept
{
	const auto keeper = unpacked_keeper.load(std::memory_order_acquire);
	return keeper != nullptr && keeper(position, chunk, data);
}

} // namespace uml::platform
