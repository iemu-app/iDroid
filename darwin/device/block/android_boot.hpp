// SPDX-License-Identifier: GPL-2.0-or-later
#ifndef UML_DEVICE_BLOCK_ANDROID_BOOT_HPP
#define UML_DEVICE_BLOCK_ANDROID_BOOT_HPP

#include "android_folders.hpp"
#include "android_identity.hpp"
#include "android_layout.hpp"
#include "android_release_identity.hpp"
#include "android_seeds.hpp"

#include <cstdint>
#include <filesystem>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <vector>

namespace uml::android {

struct FileRange {
	std::uint64_t offset;
	std::uint64_t size;
};

/* Which ramdisk the guest starts with: the release's own `init_boot`, or the
 * copy of it that has Magisk patched in, which the release carries beside its
 * system disk (`releaseRootBootImage`). */
enum class RootMode : std::uint32_t {
	off = 0,
	on = 1,
};

/* Which of the release's ramdisks a selection boots. */
enum class RamdiskKind : std::uint32_t {
	stock = 0,
	root = 1,
};

struct BootSelection {
	FileRange ramdisk;
	/* The boot image the ramdisk lies in, when it is not the system disk's
	 * partition: the release's root image. Empty for the system disk. */
	std::filesystem::path ramdiskFile;

	[[nodiscard]] RamdiskKind kind() const noexcept
	{
		return ramdiskFile.empty() ? RamdiskKind::stock : RamdiskKind::root;
	}
};

/* What a release carries, relative to its root: the read-only system disk, the
 * layout that describes it, and the kernel command line. */
inline constexpr std::string_view releaseSystemDisk{"guest/system.img"};
inline constexpr std::string_view releaseLayout{"guest/partition-layout.json"};
inline constexpr std::string_view releaseCommandLine{"boot/kernel-command-line.txt"};
/* The release's own `init_boot` with Magisk patched in (a kernel-less boot
 * image v4 like the partition), present only in a release that carries root.
 * It is the one file the host takes a ramdisk from besides the system disk;
 * no path of the caller's ever names one. */
inline constexpr std::string_view releaseRootBootImage{"root/init_boot-magisk.img"};

/* The darwinfs tag of the optional shared storage folder, and the kernel
 * argument that has the guest's vold mount it over the primary user's shared
 * storage. The share shows the host's own names (no escape_names). */
inline constexpr std::string_view mediaShareTag{"media"};
inline constexpr std::string_view hostMediaArgument{
	"androidboot.kernarium.host_media=1"};

/* Adds the addresses in which the kernel uses read-only files of the data folder
 * in place (files_window=), unless the arguments already say how many. */
void addFilesWindow(std::vector<std::string> &arguments);

/* The storage of an Android guest: the release's system disk, its only block
 * device, as `ubd0r`, whose platform device the release's command line names to
 * first-stage init, and the instance's data and metadata folders
 * (android_folders.hpp) as darwinfs shares, with an optional shared storage
 * folder. First-stage init takes a partition by name from any Android GPT disk
 * it finds, so a second disk must never be attached. Storage is the single
 * source of the guest's storage arguments, and rejectStorageArguments refuses
 * every other way to ask for one.
 *
 * Construction checks the layout, the system disk and the folders; the boot
 * operations check them again, since a guest that restarts boots on whatever
 * the files are by then. Every check throws std::invalid_argument, or
 * std::system_error for an I/O failure. */
class Storage final {
public:
	/* `release` is the release root, `folders` the instance's folders
	 * (prepareFolders makes them) and `media`, empty for none, the shared
	 * storage folder, all absolute. */
	Storage(std::filesystem::path release, InstanceFolders folders,
		std::filesystem::path media = {});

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
	const InstanceFolders &folders() const noexcept { return folders_; }
	const std::filesystem::path &media() const noexcept { return media_; }

	/* Checks the system disk and the folders (validateFolders). */
	void validate() const;

	/* Whether the release carries the root ramdisk (releaseRootBootImage). It
	 * says nothing of the image's content: selectBoot validates that. */
	bool carriesRoot() const noexcept;

	/* What the bootloader message asks before a boot, acted on
	 * (takeBootloaderRequest in android_folders.hpp), a factory reset as
	 * `reset` says. A launcher calls it before each boot and restart, and
	 * does not boot on BootloaderAction::rescuePrompt until the request is
	 * answered, nor on BootloaderAction::factoryReset until the instance is
	 * erased. */
	BootloaderAction takeBootloaderRequest(
		FactoryReset reset = FactoryReset::erase) const;

	/* Places the release's seeds in the data folder (placeSeeds in
	 * android_seeds.hpp). A launcher calls it before each boot and restart,
	 * after takeBootloaderRequest has let the guest boot. `root` is whether
	 * the start has KernelSU on or in safe mode, which the seeds that
	 * require root wait for (SeedOptions::root), and `development` whether
	 * the launcher places the development seeds (SeedOptions::development). */
	SeedPlacement placeSeeds(bool root = false, bool development = false) const;

	/* The ramdisk the guest boots: the system disk's `init_boot`, or with
	 * RootMode::on the release's root image in its place, on every boot and
	 * restart of a run that asks for it. Only the ramdisk is read: the image's
	 * kernel and command line are never used. The image must be a regular
	 * file of at most 256 MiB, with the header of the release's own
	 * `init_boot` form and a ramdisk in a format the kernel unpacks; a release
	 * without one, and anything malformed, throw std::invalid_argument. */
	BootSelection selectBoot(RootMode root = RootMode::off) const;

	/* The launch arguments that attach the system disk and share the folders
	 * (emulator options and kernel arguments), and give the guest `boot`'s
	 * ramdisk. */
	std::vector<std::string> launchArguments(const BootSelection &boot) const;

private:
	std::filesystem::path release_;
	std::filesystem::path systemDisk_;
	InstanceFolders folders_;
	std::filesystem::path media_;
	Layout layout_;
};

/* The argument prefixes only Storage may set: the block devices, the ramdisk
 * they carry and the storage folders' shares. */
std::span<const std::string_view> storageArgumentPrefixes() noexcept;

/* Throws std::invalid_argument for an argument of `arguments` that names a
 * block device, a ramdisk, a storage folder's share, the guest's fstab or the
 * boot devices. */
void rejectStorageArguments(std::span<const std::string> arguments);

/* The name of the release's one UBD platform device, the system disk, as
 * first-stage init takes it. */
inline constexpr std::string_view bootDevicesArgument{
	"androidboot.boot_devices=uml-blkdev.0"};

/* Throws std::invalid_argument naming `label`, for a path that a UBD kernel
 * argument cannot carry as itself (see uml::block::usable_ubd_path). */
void validateUbdPath(const std::filesystem::path &path, std::string_view label);

/* `text` without its quote characters (`"` and `'`), which Android's
 * command-line reader removes before it looks at an argument: a word written
 * `"androidboot.serialno=x"` sets a serial number like the plain one. */
[[nodiscard]] std::string withoutQuotes(std::string_view text);

/* Whether a whitespace-separated word of `text`, quotes removed, starts with
 * `prefix`, or is that key with no value when `prefix` ends in `=` (Android's
 * init reads a bare key as an empty property, and the first word of a key
 * wins). A launcher argument that carries a word of the arguments it sets
 * itself must be refused whole, the compound `quiet androidboot.serialno=x`
 * included, because UML joins its arguments with spaces. */
[[nodiscard]] bool carriesPrefix(std::string_view text,
				 std::string_view prefix);

/* The whitespace-separated arguments of a release's kernel command-line file.
 * Throws when the file is not a readable regular file, when it holds no
 * argument, when a `"` group spans white space or a `"` never closes (the
 * words would no longer be the arguments Android reads, and the launcher's own
 * come after them), when an argument, quotes removed, starts with one of
 * `launcherPrefixes`, which the launcher sets itself, or is such a prefix's key
 * with no value (a prefix ends in `=`), or starts with one of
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
 * /vendor/etc/fstab.<suffix>: the release's own, which a launch never
 * replaces. */
inline constexpr std::string_view fstabSuffixPrefix{"androidboot.fstab_suffix="};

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

/* The kernel argument of the person's "Start in safe mode". Android init imports
 * it as ro.boot.kernarium.safe_mode, and a release whose image carries
 * kernarium_safe_mode.rc turns it into ro.sys.safemode for that boot: Android's
 * own safe mode. Every launcher that offers the start sets it itself, so a
 * release's command line may not carry it. */
inline constexpr std::string_view safeModePrefix{
	"androidboot.kernarium.safe_mode="};

/* The argument a boot carries for a safe start, or nothing. The start is
 * one-shot: only the first boot of a run (`bootIndex` zero) carries it, so that
 * Android's own Restart, or a reboot from a root manager, leaves safe mode as it
 * does on a phone; and a recovery boot (`recovery`, which no launcher of this
 * host's folder storage boots) never does. `requested` is the launcher's
 * request for the run. */
[[nodiscard]] constexpr std::string_view safeModeArgument(
	bool requested, unsigned bootIndex, bool recovery) noexcept
{
	return requested && bootIndex == 0U && !recovery
		       ? std::string_view{"androidboot.kernarium.safe_mode=1"}
		       : std::string_view{};
}

/* The argument every release published before the launchers set the
 * multiplier carries. readKernelCommandLine() drops it for a launcher that
 * sets the multiplier, so older releases keep booting. */
inline constexpr std::string_view legacyHwTimeoutMultiplierArgument{
	"androidboot.hw_timeout_multiplier=5"};

} // namespace uml::android

#endif
