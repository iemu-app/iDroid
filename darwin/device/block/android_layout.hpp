// SPDX-License-Identifier: GPL-2.0-or-later
#ifndef UML_DEVICE_BLOCK_ANDROID_LAYOUT_HPP
#define UML_DEVICE_BLOCK_ANDROID_LAYOUT_HPP

#include "android_gpt.hpp"

#include <cstdint>
#include <filesystem>
#include <string>
#include <string_view>
#include <vector>

namespace uml::android {

/* A release's guest/partition-layout.json (schema 3), which
 * android/lineage-24/tools/ubd-disk.py writes: the exact partitions of the
 * read-only system disk, the guest's one block device. The host reads this
 * file and nothing else about the layout, so a size or an offset changes with
 * the release and needs no host change. parseLayout checks every rule
 * ubd-disk.py checks. */

struct SystemPartition {
	std::string name;
	std::uint64_t offset;
	std::uint64_t size;
	/* The bytes the partition's image occupies; the rest of the partition,
	 * under 4 KiB, is zero. */
	std::uint64_t imageBytes;
	std::string sha256;
	Guid type;
	Guid unique;
};

struct Layout {
	std::uint64_t systemDiskBytes;
	std::string systemDiskSha256;
	std::uint64_t systemAlignment;
	std::uint32_t systemEntryCount;
	Guid systemDiskGuid;
	/* In disk order: init_boot, then the filesystems. */
	std::vector<SystemPartition> systemPartitions;

	const SystemPartition &systemPartition(std::string_view name) const;
	/* The GPT metadata the system disk must carry. */
	GptImage systemGpt() const;
};

/* Throws std::invalid_argument for a document that is not exactly a valid
 * schema 3 layout. A layout that describes a data disk (schema 2) is a release
 * from before /data and /metadata were host folders, and is refused with a
 * message that says so. */
Layout parseLayout(std::string_view json);

/* Reads a layout file (a regular file of at most 1 MiB). */
Layout readLayout(const std::filesystem::path &path);

} // namespace uml::android

#endif
