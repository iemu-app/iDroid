// SPDX-License-Identifier: GPL-2.0-or-later

#include "launcher.hpp"
#include "block/android_boot.hpp"
#include "block/android_identity.hpp"
#include "block/boot_readahead.hpp"
#include "block/unpacked_files.hpp"
#include "camera/camera_layout.hpp"
#include "options.hpp"
#include "runtime/session_record.hpp"

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <optional>
#include <set>
#include <span>
#include <stdexcept>
#include <string>
#include <string_view>
#include <system_error>
#include <vector>

#include <sys/stat.h>
#include <unistd.h>

namespace {

/* The guest RAM when the launch states no memory limit; with one, the shared
 * default for that limit (main.cpp). */
constexpr std::string_view android_default_guest_memory{"mem=4G"};
constexpr std::string_view release_option{"--android-release="};
constexpr std::string_view data_folder_option{"--android-data-folder="};
constexpr std::string_view metadata_folder_option{"--android-metadata-folder="};
constexpr std::string_view media_folder_option{"--android-media-folder="};
/* A bare flag: RescueParty's request to wipe the data after the guest failed
 * to boot several times is carried out, where without it the launcher, which
 * has no person to ask, boots the guest again with its data. */
constexpr std::string_view rescue_erase_option{"--android-rescue-erase"};
/* Options of the data disk and of the recovery boot, which are gone. */
constexpr std::array<std::string_view, 4> data_disk_options{
	"--android-disk=", "--android-data-disk=", "--android-data-gib=",
	"--android-boot-mode="};
/* A bare flag: the normal boot's ramdisk is the release's own Magisk-patched
 * one, which only a release that carries root has. */
constexpr std::string_view root_option{"--android-root"};
/* A bare flag: the run's first boot carries the one-shot safe-mode argument
 * (uml::android::safeModeArgument), which a release whose image has the init
 * file for it turns into Android's own safe mode. */
constexpr std::string_view safe_mode_option{"--android-safe-mode"};
constexpr std::string_view identity_option{"--android-identity="};
constexpr std::string_view unpacked_folder_option{"--android-unpacked-folder="};
constexpr std::string_view unpacked_digests_option{"--android-unpacked-digests="};
constexpr std::string_view readahead_off_option{"--android-readahead=off"};
constexpr std::string_view readahead_record_off_option{
	"--android-readahead-record=off"};
constexpr std::string_view serial_option{"--android-serialno="};
constexpr std::string_view net_mac_option{"--net-mac="};
constexpr std::string_view dpi_option{"--gpu-dpi="};
constexpr std::string_view adb_authorization_prefix{
	"androidboot.kernarium.adb_auth="};
/* The network mode the launch states, which Android reads as
 * ro.boot.kernarium.net_mode. */
constexpr std::string_view network_mode_prefix{
	"androidboot.kernarium.net_mode="};
/* The hardware SKU that tells the guest what the host has (the iOS runtime's
 * KernariumHostFeatures.hpp states it from the boot request). A Mac has no
 * Taptic Engine, so this launcher states none itself; a run that wants the
 * guest's vibrator for a CTS, VTS or protocol check passes the argument, which
 * is forwarded as given. A release's own command line may not carry it, nor
 * the camera layout (the vendor SKU), which a run passes itself or has
 * composed (--camera-layout=auto). */
constexpr std::string_view hardware_sku_prefix{
	"androidboot.product.hardware.sku="};
/* Makes the guest list a device-orientation sensor, which Android's window
 * manager then follows in place of the accelerometer (the iOS runtime's
 * KernariumHostFeatures.hpp states it too). Only a run that feeds the sensor
 * passes it, as the orientation check does; a release's own command line may
 * not carry it. */
constexpr std::string_view orientation_prefix{
	"androidboot.kernarium.orientation="};
/* Makes the guest list a magnetometer and declare the compass feature (the iOS
 * runtime's KernariumHostFeatures.hpp states it too). Only a run that feeds
 * the field passes it; a release's own command line may not carry it. */
constexpr std::string_view compass_prefix{
	"androidboot.kernarium.compass="};
/* Tells the guest its host offers Bluetooth: init starts the Bluetooth HAL, the
 * framework declares the Low Energy features and the stack comes up. Only a run
 * that serves the HAL's stream passes it; a release's own command line may not
 * carry it, or a host with no controller would start the stack. */
constexpr std::string_view bluetooth_prefix{
	"androidboot.kernarium.bluetooth="};
/* Tells the guest its display is a 120 Hz one (the iOS runtime's
 * KernariumHostFeatures.hpp states it too). This launcher's display keeps its
 * 60 Hz mode and passes none; a release's own command line may not carry it. */
constexpr std::string_view high_refresh_prefix{
	"androidboot.kernarium.high_refresh="};

/* The colour test launcher's `--wide-colour-boot-arg` makes the guest
 * argument the Android side reads to select its wide-colour configuration.
 * The property is the launcher's own, as the others are: no argument and no
 * release command line sets it, and no product launcher has the option. */
constexpr std::string_view wide_colour_option{"--wide-colour-boot-arg"};
using uml::app::wide_colour_prefix;
#if UML_APP_COLOUR_TEST
using uml::app::wide_colour_argument;
#endif

struct AndroidOptions {
	std::filesystem::path release;
	/* The instance's folders, made when absent, and the optional shared
	 * storage folder. */
	std::filesystem::path data_folder;
	std::filesystem::path metadata_folder;
	std::filesystem::path media_folder;
	bool rescue_erase = false;
	/* --android-root: boot the release's root ramdisk. */
	uml::android::RootMode root = uml::android::RootMode::off;
	/* --android-safe-mode: the run's first boot is a safe start. */
	bool safe_mode = false;
	/* The EDID density the GPU device advertises; 0 advertises none. */
	std::uint32_t dots_per_inch = 0;
	/* --android-identity=: the file that holds this installation's serial
	 * number and eth0 address, made when absent. Empty keeps the guest's
	 * fixed values. */
	std::filesystem::path identity_file;
	/* --android-readahead=off and --android-readahead-record=off: a start
	 * without reading ahead what the last one used, and one that is not
	 * recorded for the next (boot_readahead.hpp). */
	bool readahead = true;
	bool readahead_record = true;
	/* --android-unpacked-folder=: where the pieces of the system disk's
	 * compressed files that guests use are kept (block/unpacked_files.hpp). */
	std::filesystem::path unpacked_folder;
	/* --android-unpacked-digests=: what stands for the release's own digests of
	 * them, which a published release does not carry. */
	std::filesystem::path unpacked_digests;
	/* --android-serialno= and --net-mac=: values a run states for itself, which
	 * exclude the identity file. */
	std::optional<std::string> serial;
	bool net_mac_stated = false;
	std::vector<std::string> forwarded;
};

/* The path of a folder option given once. */
void set_folder(std::filesystem::path &folder, std::string_view argument,
		std::string_view option)
{
	const std::string name{option.substr(0, option.size() - 1U)};
	if (!folder.empty())
		throw std::invalid_argument(name + " may be specified only once");
	folder = argument.substr(option.size());
	if (!folder.is_absolute())
		throw std::invalid_argument(name + " must be an absolute path");
}

std::string environment_value(const char *name)
{
	const char *value = std::getenv(name);
	return value == nullptr ? std::string{} : std::string{value};
}

AndroidOptions parse_options(int argc, char *const argv[])
{
	AndroidOptions options;
	options.forwarded.reserve(static_cast<std::size_t>(argc) + 32U);
	options.forwarded.emplace_back(argv[0] == nullptr ? "uml-darwin-android17" :
							 argv[0]);
	bool has_gpu = false;
	bool has_gpu_display = false;
	bool has_audio = false;
	bool has_battery = false;
	bool has_gnss = false;
	bool has_video = false;
	bool has_video_encoder = false;
	bool no_network = false;
	for (int index = 1; index < argc; ++index) {
		const std::string_view argument =
			argv[index] == nullptr ? std::string_view{} : argv[index];
		no_network |= uml::app::parse_no_network_option(argument);
		/* UML joins its arguments with spaces, so one that holds several
		 * words, or quotes, carries each of them to Android. */
		if (uml::android::carriesPrefix(argument, adb_authorization_prefix))
			throw std::invalid_argument(
				"macOS fixes Android ADB authorization at boot");
		if (uml::android::carriesPrefix(argument,
						uml::android::lcdDensityPrefix))
			throw std::invalid_argument(
				"the Android density follows --gpu-dpi");
		if (uml::android::carriesPrefix(
			    argument, uml::android::hwTimeoutMultiplierPrefix))
			throw std::invalid_argument(
				"the Android timeout multiplier follows ncpus=");
		if (uml::android::carriesPrefix(argument,
						uml::android::safeModePrefix))
			throw std::invalid_argument(
				"the Android safe start follows --android-safe-mode");
		if (uml::android::carriesPrefix(argument,
						uml::android::serialPrefix))
			throw std::invalid_argument(
				"the Android serial number follows --android-serialno or "
				"--android-identity");
		if (uml::android::carriesPrefix(argument, wide_colour_prefix))
			throw std::invalid_argument(
				"the Android wide-colour mode follows the colour test "
				"launcher's --wide-colour-boot-arg");
#if !UML_APP_COLOUR_TEST
		if (argument == wide_colour_option)
			throw std::invalid_argument(
				"--wide-colour-boot-arg belongs to the colour test "
				"launcher; this launcher's display is the sRGB one");
#endif
		if (argument.starts_with(identity_option)) {
			if (!options.identity_file.empty())
				throw std::invalid_argument(
					"--android-identity may be specified only once");
			options.identity_file = argument.substr(identity_option.size());
			if (!options.identity_file.is_absolute())
				throw std::invalid_argument(
					"--android-identity must be an absolute path");
			continue;
		}
		if (argument.starts_with(serial_option)) {
			if (options.serial)
				throw std::invalid_argument(
					"--android-serialno may be specified only once");
			options.serial = std::string{argument.substr(serial_option.size())};
			if (!uml::android::validSerial(*options.serial))
				throw std::invalid_argument(
					"--android-serialno must be 6 to 20 letters and digits");
			continue;
		}
		options.net_mac_stated |= argument.starts_with(net_mac_option);
		if (argument.starts_with(dpi_option))
			options.dots_per_inch = uml::android::parseDotsPerInch(
				argument.substr(dpi_option.size()));
		if (argument.starts_with(release_option)) {
			if (!options.release.empty())
				throw std::invalid_argument(
					"--android-release may be specified only once");
			options.release = argument.substr(release_option.size());
			if (options.release.empty())
				throw std::invalid_argument(
					"--android-release requires a path");
			continue;
		}
		if (std::ranges::any_of(data_disk_options,
					[argument](std::string_view option) {
						return argument.starts_with(option);
					}))
			throw std::invalid_argument(
				"there is no data disk and no recovery boot: the "
				"instance's /data and /metadata are the folders "
				"--android-data-folder and --android-metadata-folder "
				"name, and the guest always boots normally");
		if (argument.starts_with(data_folder_option)) {
			set_folder(options.data_folder, argument, data_folder_option);
			continue;
		}
		if (argument.starts_with(metadata_folder_option)) {
			set_folder(options.metadata_folder, argument,
				   metadata_folder_option);
			continue;
		}
		if (argument.starts_with(media_folder_option)) {
			set_folder(options.media_folder, argument,
				   media_folder_option);
			continue;
		}
		if (argument == readahead_off_option) {
			options.readahead = false;
			continue;
		}
		if (argument.starts_with(unpacked_folder_option)) {
			options.unpacked_folder =
				argument.substr(unpacked_folder_option.size());
			if (!options.unpacked_folder.is_absolute())
				throw std::invalid_argument(
					"the folder for unpacked files must be absolute");
			continue;
		}
		if (argument.starts_with(unpacked_digests_option)) {
			options.unpacked_digests =
				argument.substr(unpacked_digests_option.size());
			continue;
		}
		if (argument == readahead_record_off_option) {
			options.readahead_record = false;
			continue;
		}
		if (argument == rescue_erase_option) {
			if (options.rescue_erase)
				throw std::invalid_argument(
					"--android-rescue-erase may be specified only once");
			options.rescue_erase = true;
			continue;
		}
		if (argument == root_option) {
			if (options.root == uml::android::RootMode::on)
				throw std::invalid_argument(
					"--android-root may be specified only once");
			options.root = uml::android::RootMode::on;
			continue;
		}
		if (argument == safe_mode_option) {
			if (options.safe_mode)
				throw std::invalid_argument(
					"--android-safe-mode may be specified only once");
			options.safe_mode = true;
			continue;
		}
		has_gpu |= argument == "--gpu";
		has_gpu_display |= argument.starts_with("--gpu-display=");
		has_audio |= argument == "--audio" ||
			     argument.starts_with("--audio-output=") ||
			     argument.starts_with("--audio-input=");
		has_battery |= argument == "--battery";
		has_gnss |= argument == "--gnss" || argument.starts_with("--location=");
		has_video |= argument == "--video";
		has_video_encoder |= argument == "--video-encoder";
#if UML_APP_COLOUR_TEST
		/* The colour test launcher's boot argument that makes the guest
		 * select its wide-colour configuration (the first of the run's
		 * guest arguments; a release's own command line may not carry
		 * it). */
		if (argument == wide_colour_option) {
			options.forwarded.emplace_back(wide_colour_argument);
			continue;
		}
#endif
		options.forwarded.emplace_back(argument);
	}
	if (options.release.empty())
		options.release = environment_value("UML_ANDROID17_RELEASE");
	for (const char *gone : {"UML_ANDROID17_DISK", "UML_ANDROID17_DATA_DISK",
				 "UML_ANDROID17_BOOT_MODE"})
		if (!environment_value(gone).empty())
			throw std::invalid_argument(
				std::string{gone} +
				" is gone: there is no data disk and no recovery "
				"boot; pass --android-data-folder and "
				"--android-metadata-folder");
	if (!options.identity_file.empty() &&
	    (options.serial || options.net_mac_stated))
		throw std::invalid_argument(
			"--android-identity excludes --android-serialno and --net-mac: "
			"a run states its values or reads them from the file");
	if (no_network) {
		if (!options.identity_file.empty())
			throw std::invalid_argument(
				"--no-network excludes --android-identity");
		for (const std::string_view option :
		     {"--net-forward", "--app-net-forward", "--net-mac"}) {
			const std::string prefix = std::string{option} + "=";
			if (std::ranges::any_of(options.forwarded, [&](const auto &argument) {
				    return argument.starts_with(prefix);
			    }))
				throw std::invalid_argument(
					std::string{option} + " requires the user network");
		}
	}
	if (!has_gpu)
		options.forwarded.emplace_back("--gpu");
	if (!has_gpu_display)
		options.forwarded.emplace_back("--gpu-display=native");
	if (!has_audio)
		options.forwarded.emplace_back("--audio");
	if (!has_battery)
		options.forwarded.emplace_back("--battery");
	if (!has_gnss)
		options.forwarded.emplace_back("--gnss");
	if (!has_video)
		options.forwarded.emplace_back("--video");
	if (!has_video_encoder)
		options.forwarded.emplace_back("--video-encoder");
	return options;
}

/* Throws when a directory this launch would write in is not one of a guest
 * this launcher may start: the one that holds the data folder, and the
 * identity file's when the launch names one (without one, the identity file is
 * neither read nor written, and nothing is made of where it would lie). Each is
 * looked at as named and where its link leads, as the kernel resolves them when
 * they are opened. A directory with a key store file belongs to Andarium, which
 * locked the guest with the host's keys, and so does one whose record is
 * anything but a record of the tools' own schemas (or none): a later schema is
 * Andarium's. */
void refuse_locked_folders(const std::filesystem::path &data_folder,
			   const std::filesystem::path &identity_file)
{
	std::set<std::filesystem::path> files{data_folder.lexically_normal()};
	if (!identity_file.empty())
		files.insert(identity_file);
	for (const auto &file : std::vector(files.begin(), files.end())) {
		std::error_code error;
		const auto resolved = std::filesystem::weakly_canonical(file, error);
		if (!error)
			files.insert(resolved);
	}
	for (const auto &file : files) {
		const auto folder = uml::android::inspectGuestFolder(file);
		if (folder.keyStoreFile ||
		    folder.record ==
			    uml::android::GuestFolder::Record::unrecognised)
			throw std::invalid_argument(
				"this folder holds a guest locked with Andarium's key "
				"store; start it from Andarium");
	}
}

std::filesystem::path validated_release_root(
	const std::filesystem::path &candidate)
{
	if (!candidate.is_absolute())
		throw std::invalid_argument("--android-release must be absolute");
	struct stat candidate_details {};
	if (lstat(candidate.c_str(), &candidate_details) != 0 ||
	    !S_ISDIR(candidate_details.st_mode))
		throw std::invalid_argument(
			"Android release must be a real local directory");
	std::error_code error;
	auto release = std::filesystem::canonical(candidate, error);
	if (error)
		throw std::invalid_argument("Android release cannot be resolved");
	return release;
}

void print_usage()
{
	std::fputs(
		"Android 17 options:\n"
			"  --android-release=/absolute/release (system disk, layout, command line)\n"
			"  --android-data-folder=/absolute/data and\n"
			"  --android-metadata-folder=/absolute/metadata (the instance's /data and\n"
			"      /metadata, made when absent; the metadata folder holds the\n"
			"      bootloader message, misc)\n"
			"  --android-media-folder=/absolute/media (the guest's shared storage,\n"
			"      /sdcard, in a folder of its own)\n"
			"  --android-rescue-erase (when the guest asks to wipe its data after\n"
			"      failing to boot several times, wipe it; without it the request is\n"
			"      printed and cleared and the guest boots again with its data)\n"
			"  --android-root (the ramdisk is the release's own with Magisk patched\n"
			"      in, which only a release that carries root has)\n"
			"  --android-safe-mode (the first boot of the run, never a restart,\n"
			"      starts in Android's safe mode; a release whose image has the init\n"
			"      file for it)\n"
			"  --android-unpacked-folder=PATH (keep what guests decompress of the system disk)\n"
			"  --android-unpacked-digests=FILE (the digests that decide what is kept)\n"
			"  --android-readahead=off (do not read ahead what the last start used)\n"
			"  --android-readahead-record=off (do not record what this start uses for\n"
			"      the next)\n"
			"  --android-identity=/absolute/identity.json (this installation's serial\n"
			"      number and eth0 address, made when absent or when the data folder\n"
			"      is new; without it, or --android-serialno and --net-mac, the guest\n"
			"      keeps its fixed values)\n"
			"  --android-serialno=S (6 to 20 letters and digits, for a run that states\n"
			"      its own; excludes --android-identity)\n"
			"  --net-mac=aa:bb:cc:dd:ee:ff (eth0's unicast address; excludes\n"
			"      --android-identity)\n"
			"  --no-network (disable the host network provider, leaving guest\n"
			"      eth0 without carrier or a default route; excludes --android-identity)\n"
			"  --gpu-dpi=N (also the guest density; 213 without it)\n"
			"  ncpus=N (also the guest's timeout multiplier: 3 from six vCPUs,\n"
			"      5 below)\n"
			"  --virtio-console-socket=/absolute/console.sock\n"
			"  --aot=auto|on|off (ahead-of-time code for the image's libraries, "
			"which a\n"
			"      build that carries it runs unless DARWIN_UML_AOT=0 or "
			"--aot=off)\n"
			"The release may also be supplied through UML_ANDROID17_RELEASE.\n"
			"The guest has exactly the release's system disk and these folders; "
			"ubd, initrd, root, boot-device, fstab and their --host-directory "
			"arguments are refused.\n"
			"Before every boot, and every restart in the same process, the "
			"launcher acts on the guest's bootloader message: a factory reset "
			"empties both folders.\n",
		stderr);
}

/* The arguments that attach the guest's storage and give it `boot`'s ramdisk,
 * appended to the host's arguments. */
std::vector<std::string> boot_command_line(
	const std::vector<std::string> &host_arguments,
	const uml::android::Storage &storage, const uml::android::BootSelection &boot,
	std::uint32_t dots_per_inch, const std::optional<std::string> &serial,
	bool safe_mode, unsigned boot_index)
{
	auto forwarded = host_arguments;
	uml::android::addFilesWindow(forwarded);
	for (auto &argument : storage.launchArguments(boot))
		forwarded.push_back(std::move(argument));
	/* The release the guest boots, as its files state it: the ahead-of-time
	 * component runs only with the release it was made from. A release that
	 * states none gets no such code. */
	if (const auto identity = storage.releaseIdentity())
		if (auto argument = uml::emulator::aot_release_argument(
			    identity->id, identity->manifestSha256,
			    identity->systemSha256, identity->asBuiltManifestSha256);
		    !argument.empty())
			forwarded.push_back(std::move(argument));
	std::vector<std::string_view> launcher_prefixes{
		adb_authorization_prefix,
		hardware_sku_prefix,
		uml::camera::layoutArgumentPrefix,
		orientation_prefix,
		compass_prefix,
		bluetooth_prefix,
		high_refresh_prefix,
		uml::android::lcdDensityPrefix,
		uml::android::hwTimeoutMultiplierPrefix,
		uml::android::displayCutoutPrefix,
		network_mode_prefix,
		uml::android::safeModePrefix,
		wide_colour_prefix};
	/* A run that has a serial number of its own drops the release's fixed
	 * one; a run with none leaves the release's command line as it is. */
	if (serial)
		launcher_prefixes.push_back(uml::android::serialPrefix);
	for (auto &argument : uml::android::readKernelCommandLine(
		     storage.release() / uml::android::releaseCommandLine,
		     launcher_prefixes))
		forwarded.push_back(std::move(argument));
	/* Android init imports this as ro.boot.lcd_density, which the vendor
	 * init script publishes as ro.sf.lcd_density: a guest without it has an
	 * empty property. */
	forwarded.emplace_back(uml::android::lcdDensityArgument(dots_per_inch));
	/* The framework scales its ANR, watchdog and input timeouts by this: the
	 * vendor init script publishes it as ro.hw_timeout_multiplier. It follows
	 * the vCPU count the launch boots with, which main.cpp defaults when the
	 * host states none. */
	forwarded.emplace_back(uml::android::hwTimeoutMultiplierArgument(
		uml::emulator::launch_guest_cpu_count(host_arguments)));
	/* The kernel skips the calibration of its delay loop. */
	forwarded.emplace_back(uml::android::presetLoopsPerJiffyArgument);
	forwarded.emplace_back(std::string{adb_authorization_prefix} + "0");
	if (const auto mode = uml::emulator::network_mode_name(
		    uml::emulator::stated_network_mode(host_arguments));
	    !mode.empty())
		forwarded.emplace_back(std::string{network_mode_prefix} +
				       std::string{mode});
	/* Android init imports this as ro.boot.serialno and ro.serialno. */
	if (serial)
		forwarded.emplace_back(uml::android::serialArgument(*serial));
	/* The safe start is the run's first boot alone: a restart boots without
	 * it. */
	if (const auto safe = uml::android::safeModeArgument(
		    safe_mode, boot_index, false);
	    !safe.empty()) {
		forwarded.emplace_back(safe);
		std::fputs("Android: the first boot starts in safe mode\n", stderr);
	}
	std::fprintf(
		stderr,
			"Android release %s, %s boot, system disk %s, data folder %s, "
			"metadata folder %s\n",
			storage.release().c_str(),
			boot.ramdiskFile.empty() ? "normal" : "normal (root)",
			storage.systemDisk().c_str(),
			storage.folders().data.c_str(),
			storage.folders().metadata.c_str());
	return forwarded;
}

/* What the identity file did, without the values: they are the installation's
 * own and this host message carries neither. */
void announce_identity(const uml::android::ResolvedIdentity &resolved)
{
	/* The Bluetooth values are the application's controller's: the launcher
	 * has none and says only what became of them. */
	if (resolved.outcome == uml::android::IdentityOutcome::kept &&
	    resolved.bluetoothOutcome == uml::android::BluetoothOutcome::created)
		std::fputs("Android: made the installation's Bluetooth values\n",
			   stderr);
	else if (resolved.outcome != uml::android::IdentityOutcome::unsaved &&
		 resolved.bluetoothOutcome ==
			 uml::android::BluetoothOutcome::unsaved)
		std::fputs("Android: the Bluetooth values cannot be kept; this "
			   "start uses values it will not keep\n",
			   stderr);
	switch (resolved.outcome) {
	case uml::android::IdentityOutcome::created:
		std::fputs("Android: made the installation's identity\n", stderr);
		break;
	case uml::android::IdentityOutcome::replaced:
		std::fputs("Android: replaced an identity file that was not valid\n",
			   stderr);
		break;
	case uml::android::IdentityOutcome::unsaved:
		std::fputs("Android: the identity file cannot be kept; this start "
			   "uses values it will not keep\n",
			   stderr);
		break;
	case uml::android::IdentityOutcome::fixed:
	case uml::android::IdentityOutcome::stated:
	case uml::android::IdentityOutcome::kept:
		break;
	}
}

void announce_folders(const uml::android::PreparedFolders &prepared)
{
	if (prepared.dataCreated)
		std::fputs("Android: made the instance's data folder\n", stderr);
	if (prepared.metadataCreated)
		std::fputs("Android: made the instance's metadata folder\n", stderr);
	else if (prepared.miscCreated)
		std::fputs("Android: made the bootloader message file again\n",
			   stderr);
}

/* Acts on the guest's bootloader message before a boot. Android's factory
 * reset erases the folders in place. RescueParty's request has no person to ask
 * here: it is printed, then cleared, and the guest boots again with its data,
 * unless the launch says to erase it. */
void take_bootloader_request(const uml::android::Storage &storage,
			     bool rescue_erase)
{
	using uml::android::BootloaderAction;
	switch (storage.takeBootloaderRequest(uml::android::FactoryReset::erase)) {
	case BootloaderAction::none:
	/* Only a launcher that leaves the reset to its caller gets it. */
	case BootloaderAction::factoryReset:
		break;
	case BootloaderAction::bootloaderCleared:
		std::fputs("Android: the guest asked for the bootloader; there is "
			   "none, so the request is cleared and the guest boots "
			   "normally\n",
			   stderr);
		break;
	case BootloaderAction::recoveryCleared:
		std::fputs("Android: the guest asked for recovery; there is none, "
			   "so the request is cleared and the guest boots normally\n",
			   stderr);
		break;
	case BootloaderAction::wiped:
		std::fputs("Android: the guest asked for its data to be wiped; its "
			   "data and metadata folders are empty again\n",
			   stderr);
		break;
	case BootloaderAction::rescuePrompt:
		std::fputs("Android: the guest failed to boot several times and asks "
			   "whether to try again or wipe its data (RescueParty)\n",
			   stderr);
		uml::android::answerRescuePrompt(
			storage.folders(), rescue_erase
				? uml::android::RescueAnswer::erase
				: uml::android::RescueAnswer::tryAgain);
		std::fputs(rescue_erase
				   ? "Android: wiping its data, as "
				     "--android-rescue-erase says\n"
				   : "Android: trying again with its data; "
				     "--android-rescue-erase wipes it instead\n",
			   stderr);
		break;
	}
}

/* Whether the arguments for the emulator state KernelSU on or in safe mode:
 * the last --root= wins, as the emulator takes it. */
bool kernelsu_on(const std::vector<std::string> &arguments)
{
	bool on = false;
	for (const auto &argument : arguments)
		if (argument.starts_with("--root="))
			on = argument != "--root=off";
	return on;
}

/* Places the release's seeds in the data folder before the guest mounts it,
 * after the bootloader message has been acted on, and says what changed.
 * `root` is whether this start has KernelSU on. This launcher is a
 * development tool, so it places the development seeds too. */
void place_seeds(const uml::android::Storage &storage, bool root)
{
	const auto placement = storage.placeSeeds(root, true);
	if (placement.recordReplaced)
		std::fputs("Android: the seeds record could not be read and is "
			   "written anew\n",
			   stderr);
	for (const auto &seed : placement.seeds)
		if (seed.outcome != uml::android::SeedOutcome::current)
			std::fprintf(stderr, "Android: seed %s %s\n",
				     seed.name.c_str(),
				     std::string{uml::android::seedOutcomeText(
						 seed.outcome)}
					     .c_str());
}

} // namespace

int main(int argc, char *argv[], char *envp[])
{
	try {
		const bool information_only = uml::app::informational(argc, argv);
		if (uml::app::has_argument(argc, argv, "--help"))
			print_usage();
		auto options = parse_options(argc, argv);
		bool normal_boot = false;
		std::optional<uml::android::BootReadahead> readahead;
		std::optional<uml::android::UnpackedFiles> unpacked;
		uml::app::LaunchConfiguration configuration{
			.rootfs_path = nullptr,
			.default_guest_memory = android_default_guest_memory,
			.top_byte_ignore = true,
			.input_mode = uml::app::DisplayInput::touchscreen,
			.console_reports_boot_completion = true,
			.states_aot_release = true,
			.states_wide_colour = UML_APP_COLOUR_TEST != 0,
			.normal_android_boot = [&normal_boot] { return normal_boot; },
		};
		if (!information_only) {
			if (options.release.empty() || options.data_folder.empty() ||
			    options.metadata_folder.empty())
				throw std::invalid_argument(
					"Android launch requires the release and the data and "
					"metadata folders");
			/* A guest locked with Andarium's key store is Andarium's to
			 * start: nothing is prepared, read or written for it. */
			refuse_locked_folders(options.data_folder,
					      options.identity_file);
			const auto release = validated_release_root(options.release);
			const uml::android::InstanceFolders folders{
				options.data_folder, options.metadata_folder};
			uml::android::checkFolderPaths(folders);
			/* The host's own arguments follow argv[0]; none may attach
			 * storage. */
			uml::android::rejectStorageArguments(
				std::span{options.forwarded}.subspan(1));
			/* A release this host cannot start is refused before the
			 * folders are touched. */
			(void)uml::android::readLayout(
				release / uml::android::releaseLayout);
			/* The installation is locked from the folders' preparation
			 * to the identity's resolution, so that a start that makes
			 * them and a start that finds them do not interleave, and
			 * the tools' reset waits for both. A new data folder is a new
			 * installation, whatever file lies beside it. */
			const auto installation = uml::android::prepareInstallation(
				folders,
				{.file = options.identity_file,
				 .stated = {options.serial, std::nullopt},
				 .images = {release / uml::android::releaseSystemDisk,
					    release / uml::android::releaseRootBootImage}});
			const auto &resolved = installation.identity;
			announce_folders(installation.folders);
			announce_identity(resolved);
			/* The address is the user network's eth0, which a run
			 * that states a network mode does not have. */
			if (resolved.identity.ethernetMac &&
			    uml::emulator::stated_network_mode(options.forwarded) ==
				    uml::emulator::NetworkMode::unstated)
				options.forwarded.emplace_back(
					std::string{net_mac_option} +
					uml::android::formatMac(
						*resolved.identity.ethernetMac));
			const auto serial = resolved.identity.serial;
			const uml::android::Storage storage{release, folders,
							     options.media_folder};
			if (!options.unpacked_folder.empty()) {
				auto pieces = uml::android::unpackedRequest(
					storage, options.unpacked_folder);
				if (!options.unpacked_digests.empty())
					pieces.digests = options.unpacked_digests;
				unpacked.emplace(pieces);
				for (auto &argument : unpacked->launchArguments())
					options.forwarded.push_back(std::move(argument));
			}
			/* As early as the paths are known: the storage has the rest of
			 * the preparation and the kernel's start to get ahead. */
			if (!options.identity_file.empty() &&
			    (options.readahead || options.readahead_record)) {
				auto request = uml::android::readaheadRequest(
					storage, options.identity_file);
				request.prefetch = options.readahead;
				request.record = options.readahead_record;
				if (unpacked)
					request.unpackedPieces = unpacked->piecesFile();
				request.unfinished = [] {
					return uml::runtime::console_init_observed() &&
						!uml::runtime::console_boot_completed();
				};
				readahead.emplace(std::move(request));
			}
			take_bootloader_request(storage, options.rescue_erase);
			const bool root_on = kernelsu_on(options.forwarded);
			place_seeds(storage, root_on);
			const auto boot = storage.selectBoot(options.root);
			/* Every boot is a normal one: there is no recovery. */
			normal_boot = true;
			const auto host_arguments = options.forwarded;
			options.forwarded =
				boot_command_line(
					host_arguments, storage, boot, options.dots_per_inch,
					serial, options.safe_mode, 0U);
			/* A guest that restarts has said what it wants in its
			 * bootloader message, which is acted on again. A restart is
			 * never a safe start. */
			configuration.restart_command_line =
				[host_arguments, storage, serial,
				 dots_per_inch = options.dots_per_inch,
				 root = options.root, root_on,
				 rescue_erase = options.rescue_erase] {
					take_bootloader_request(storage, rescue_erase);
					place_seeds(storage, root_on);
					return boot_command_line(
						host_arguments, storage,
						storage.selectBoot(root), dots_per_inch,
						serial, false, 1U);
				};
		}
		return uml::app::runEmbeddedKernel(
			options.forwarded, envp, configuration);
	} catch (const std::exception &error) {
		std::fprintf(stderr, "Unable to configure Android guest: %s\n",
			     error.what());
		return 1;
	}
}
