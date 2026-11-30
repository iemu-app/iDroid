// SPDX-License-Identifier: GPL-2.0-or-later
#ifndef UML_DEVICE_BLOCK_ANDROID_BOOT_HPP
#define UML_DEVICE_BLOCK_ANDROID_BOOT_HPP

#include "android_data_disk.hpp"
#include "android_identity.hpp"
#include "android_layout.hpp"
#include "android_release_identity.hpp"

#include <cstdint>
#include <filesystem>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <vector>

namespace uml::android {

enum class BootMode : std::uint32_t {
	automatic = 0,
	normal = 1,
	recovery = 2,
};

struct FileRange {
	std::uint64_t offset;
	std::uint64_t size;
};

/* Which normal-boot ramdisk the guest starts with: the release's own
 * `init_boot`, or the copy of it that has Magisk patched in, which the release
 * carries beside its system disk (`releaseRootBootImage`). Recovery always
 * boots its own ramdisk. */
enum class RootMode : std::uint32_t {
	off = 0,
	on = 1,
};

/* Which of the release's ramdisks a selection boots. */
enum class RamdiskKind : std::uint32_t {
	stock = 0,
	root = 1,
	recovery = 2,
};

struct BootSelection {
	BootMode mode;
	FileRange ramdisk;
	/* The boot image the ramdisk lies in, when it is not the system disk's
	 * partition: the release's root image. Empty for the system disk. */
	std::filesystem::path ramdiskFile;

	/* What the boot that this selection starts runs: recovery's own
	 * ramdisk, the root image's, or the system disk's `init_boot`. */
	[[nodiscard]] RamdiskKind kind() const noexcept
	{
		if (mode == BootMode::recovery)
			return RamdiskKind::recovery;
		return ramdiskFile.empty() ? RamdiskKind::stock : RamdiskKind::root;
	}
};

struct RestartBoot {
	BootSelection boot;
	/* The disk held a bootloader request, now cleared. */
	bool bootloaderConsumed;
};

/* What a release carries, relative to its root: the read-only system disk, the
 * layout that describes it and the writable disk's template, and the kernel
 * command line. */
inline constexpr std::string_view releaseSystemDisk{"guest/system.img"};
inline constexpr std::string_view releaseLayout{"guest/partition-layout.json"};
inline constexpr std::string_view releaseCommandLine{"boot/kernel-command-line.txt"};
/* The release's own `init_boot` with Magisk patched in (a kernel-less boot
 * image v4 like the partition), present only in a release that carries root.
 * It is the one file the host takes a ramdisk from besides the system disk;
 * no path of the caller's ever names one. */
inline constexpr std::string_view releaseRootBootImage{"root/init_boot-magisk.img"};

/* The only block devices an Android guest has: the release's system disk as
 * `ubd0r` and the instance's own data disk as `ubd1`, whose platform devices
 * the release's command line names to first-stage init. First-stage init
 * takes a partition by name from any Android GPT disk it finds, and waits
 * twenty seconds and reboots when one that matters is missing, so a third disk
 * (or a second instance's) must never be attached. Storage is the single
 * source of the guest's `ubd` arguments, and rejectStorageArguments refuses
 * every other way to ask for one.
 *
 * Construction checks the layout, both disks and that they are two files; the
 * boot operations check them again, since a guest that restarts boots on
 * whatever the files are by then. Every check throws std::invalid_argument, or
 * std::system_error for an I/O failure. */
class Storage final {
public:
	/* `release` is the release root and `dataDisk` an existing data disk
	 * (prepareDataDisk creates one), both absolute. */
	Storage(std::filesystem::path release, std::filesystem::path dataDisk);

	const Layout &layout() const noexcept { return layout_; }
	/* What this release says it is (android_release_identity.hpp), for the
	 * launch to tell the emulator which system it boots. It is the release's
	 * own declared digests, not a hash of the partition's bytes at each launch:
	 * the per-page SHA-256 check keeps unmatched bytes out of translated code. */
	std::optional<ReleaseIdentity> releaseIdentity() const noexcept
	{
		return readReleaseIdentity(release_, layout_);
	}
	const std::filesystem::path &release() const noexcept { return release_; }
	const std::filesystem::path &systemDisk() const noexcept { return systemDisk_; }
	const std::filesystem::path &dataDisk() const noexcept { return dataDisk_; }

	/* Checks both disks and that they are different files. */
	void validate() const;

	/* Whether the release carries the root ramdisk (releaseRootBootImage). It
	 * says nothing of the image's content: selectBoot validates that. */
	bool carriesRoot() const noexcept;

	/* The ramdisk of the boot the guest should make. In automatic mode the
	 * data disk's bootloader message decides between recovery and a normal
	 * boot.
	 *
	 * RootMode::on takes the normal boot's ramdisk from the release's root
	 * image in place of the system disk's `init_boot`, on this boot and, by
	 * the same argument to selectRestartBoot, on every restart. Only the
	 * ramdisk is read: the image's kernel and command line are never used, and
	 * recovery keeps the release's own ramdisk whatever the mode. The image
	 * must be a regular file of at most 256 MiB, with the header of the
	 * release's own `init_boot` form and a ramdisk in a format the kernel
	 * unpacks; a release without one, and anything malformed, throw
	 * std::invalid_argument. */
	BootSelection selectBoot(BootMode requestedMode,
				 RootMode root = RootMode::off) const;

	/* There is no bootloader to take the one-shot request that `reboot
	 * bootloader` leaves in the misc partition's bootloader message (its
	 * command field reads "bootonce-bootloader"). A bootloader that continues
	 * clears the request and boots normally, and so does this: it clears the
	 * 32-byte command field and returns true, or changes nothing and returns
	 * false when the field holds anything else. Left in place, the request
	 * makes Android's init skip the "boot-recovery" it writes for a later
	 * `reboot recovery`. Throws std::system_error when the field cannot be
	 * written. */
	bool consumeBootloaderCommand() const;

	/* The boot after the guest restarted itself: consumes a bootloader
	 * request, then selects the ramdisk in automatic mode whatever mode the
	 * first boot was given, so that `reboot recovery` boots recovery and
	 * anything else boots normally. Recovery clears its own "boot-recovery"
	 * request when it is done. */
	RestartBoot selectRestartBoot(RootMode root = RootMode::off) const;

	/* With /data in a host directory the data disk's userdata partition
	 * holds nothing, and only recovery writes it: its wipe of user data
	 * formats the partition as it would the real /data. Returns true, and
	 * clears the ext4 superblock, when the partition holds one: the guest
	 * asked for its data to be wiped, from Settings or from recovery's menu.
	 * Throws std::system_error when the disk cannot be read or written. */
	bool takeDataWipe() const;

	/* The kernel arguments that attach the two disks and give the guest
	 * `boot`'s ramdisk. */
	std::vector<std::string> kernelArguments(const BootSelection &boot) const;

private:
	std::filesystem::path release_;
	std::filesystem::path systemDisk_;
	std::filesystem::path dataDisk_;
	Layout layout_;
};

/* The argument prefixes only Storage may set: the block devices and the
 * ramdisk they carry. */
std::span<const std::string_view> storageArgumentPrefixes() noexcept;

/* Throws std::invalid_argument for a kernel argument of `arguments` that
 * names a block device or a ramdisk. */
void rejectStorageArguments(std::span<const std::string> arguments);

/* The name of a release's two UBD platform devices as first-stage init takes
 * them: `uml-blkdev.0` is the system disk and `uml-blkdev.1` the data disk. */
inline constexpr std::string_view bootDevicesArgument{
	"androidboot.boot_devices=uml-blkdev.0,uml-blkdev.1"};

/* Throws std::invalid_argument naming `label`, for a path that a UBD kernel
 * argument cannot carry as itself (see uml::block::usable_ubd_path). */
void validateUbdPath(const std::filesystem::path &path, std::string_view label);

/* `text` without its quote characters (`"` and `'`), which Android's
 * command-line reader removes before it looks at an argument: a word written
 * `"androidboot.serialno=x"` sets a serial number like the plain one. */
[[nodiscard]] std::string withoutQuotes(std::string_view text);

/* Whether a whitespace-separated word of `text`, quotes removed, starts with
 * `prefix`. A launcher argument that carries a word of the arguments it sets
 * itself must be refused whole, the compound `quiet androidboot.serialno=x`
 * included, because UML joins its arguments with spaces. */
[[nodiscard]] bool carriesPrefix(std::string_view text,
				 std::string_view prefix);

/* The whitespace-separated arguments of a release's kernel command-line file.
 * Throws when the file is not a readable regular file, when it holds no
 * argument, when a `"` group spans white space or a `"` never closes (the
 * words would no longer be the arguments Android reads, and the launcher's own
 * come after them), when an argument, quotes removed, starts with one of
 * `launcherPrefixes`, which the launcher sets itself, or with one of
 * storageArgumentPrefixes(), or when it lacks bootDevicesArgument. A launcher
 * that lists hwTimeoutMultiplierPrefix has the one argument
 * legacyHwTimeoutMultiplierArgument dropped from the result instead of refused,
 * and one that lists serialPrefix (android_identity.hpp) the same for
 * legacySerialArgument, so the guest gets exactly one serial number. An
 * argument that starts with one of `replacedPrefixes`, which this launch sets
 * in place of the release's, is dropped too. */
std::vector<std::string> readKernelCommandLine(
	const std::filesystem::path &path,
	std::span<const std::string_view> launcherPrefixes,
	std::span<const std::string_view> replacedPrefixes = {});

/* The kernel argument that names the fstab Android reads,
 * /vendor/etc/fstab.<suffix>. */
inline constexpr std::string_view fstabSuffixPrefix{"androidboot.fstab_suffix="};

/* A launch that keeps /data in a host directory shares it under
 * hostDataShareTag and replaces the release's fstab suffix with this one,
 * whose fstab mounts the share at /data. fs_mgr resolves a mount source with
 * realpath from /, so the tag names nothing there. */
inline constexpr std::string_view hostDataFstabSuffixArgument{
	"androidboot.fstab_suffix=uml_hostdata"};
inline constexpr std::string_view hostDataShareTag{"hostdata"};

/* The kernel argument that picks hwui's pipeline; the product's vendor init
 * copies it to debug.hwui.renderer. A launch whose guest GPU offers no Vulkan
 * replaces the release's with glesHwuiRendererArgument, because hwui's Vulkan
 * pipeline aborts without a Vulkan device. */
inline constexpr std::string_view hwuiRendererPrefix{
	"androidboot.hardware.guest_hwui_renderer="};
inline constexpr std::string_view glesHwuiRendererArgument{
	"androidboot.hardware.guest_hwui_renderer=skiagl"};

/* The kernel argument that gives the guest its display density. Android init
 * imports it as ro.boot.lcd_density and the product's vendor init copies it to
 * ro.sf.lcd_density, so every launcher sets it and a release's command line
 * may not. */
inline constexpr std::string_view lcdDensityPrefix{"androidboot.lcd_density="};

/* The density SurfaceFlinger uses, in dots per inch, when a display has no
 * physical size to derive one from. */
inline constexpr std::uint32_t defaultLcdDensity = 213;

/* `androidboot.lcd_density=` followed by the density of the EDID the launcher
 * advertises (its --gpu-dpi), or defaultLcdDensity when it advertises none
 * (`dotsPerInch` is 0). */
std::string lcdDensityArgument(std::uint32_t dotsPerInch);

/* The dots per inch in the text of a --gpu-dpi value: a positive decimal
 * number with no other character. Throws std::invalid_argument otherwise. */
std::uint32_t parseDotsPerInch(std::string_view text);

/* The kernel argument that gives the guest the shape of the host's screens
 * under a display that covers one: the cutout, the sensor housing and the
 * corners for each such display size, in pixels (the p0007 display topic of
 * android/lineage-24 reads it as ro.boot.kernarium.display_cutout). Only an
 * application that knows its screens passes it, so a release's command line
 * may not. */
inline constexpr std::string_view displayCutoutPrefix{
	"androidboot.kernarium.display_cutout="};

/* The longest display cutout value a launch passes. */
inline constexpr std::size_t maximumDisplayCutoutLength = 512;

/* Whether `value` may follow displayCutoutPrefix: at most
 * maximumDisplayCutoutLength characters of the value's alphabet (digits, the
 * field letters T, B, L, R, H and C, an x and the , / ; separators), so it
 * stays one argument with no `=` that Android's init would drop. */
[[nodiscard]] constexpr bool validDisplayCutoutValue(
	std::string_view value) noexcept
{
	if (value.empty() || value.size() > maximumDisplayCutoutLength)
		return false;
	for (const char character : value) {
		const bool digit = character >= '0' && character <= '9';
		if (!digit && std::string_view{"TBLRHCx,/;"}.find(character) ==
				      std::string_view::npos)
			return false;
	}
	return true;
}

/* The kernel argument that scales the framework's ANR, watchdog and input
 * timeouts. Android init imports it as ro.boot.hw_timeout_multiplier and the
 * product's vendor init copies it to ro.hw_timeout_multiplier, so every
 * launcher sets it from the guest's vCPU count and a release's command line
 * may not. */
inline constexpr std::string_view hwTimeoutMultiplierPrefix{
	"androidboot.hw_timeout_multiplier="};

/* The multiplier for a guest of `vcpus` vCPUs: 3 with six or more, 5 below,
 * where the first minutes after a boot are too slow for 3. */
[[nodiscard]] constexpr std::uint32_t hwTimeoutMultiplier(
	unsigned vcpus) noexcept
{
	return vcpus >= 6U ? 3U : 5U;
}

/* `androidboot.hw_timeout_multiplier=` followed by hwTimeoutMultiplier(vcpus). */
std::string hwTimeoutMultiplierArgument(unsigned vcpus);

/* The kernel argument that presets loops_per_jiffy, so the kernel skips the
 * calibration of its delay loop (about 0.2 s at the start of a boot, before
 * init runs). The value is about twice an M4 core's calibration, above any
 * host's, so a delay waits at least as long as it asks. Every launcher passes
 * it. */
inline constexpr std::string_view presetLoopsPerJiffyArgument{"lpj=67108864"};

/* The argument every release published before the launchers set the
 * multiplier carries. readKernelCommandLine() drops it for a launcher that
 * sets the multiplier, so older releases keep booting. */
inline constexpr std::string_view legacyHwTimeoutMultiplierArgument{
	"androidboot.hw_timeout_multiplier=5"};

/* Removes everything in `directory`, which holds a guest's /data, and the
 * guest metadata darwinfs keeps on the directory itself, so the next boot
 * starts from an empty /data. The directory stays. Throws
 * std::filesystem::filesystem_error when something cannot be removed. */
void emptyHostData(const std::filesystem::path &directory);

} // namespace uml::android

#endif
