// SPDX-License-Identifier: GPL-2.0-or-later
#ifndef UML_DEVICE_BLOCK_ANDROID_FOLDERS_HPP
#define UML_DEVICE_BLOCK_ANDROID_FOLDERS_HPP

#include <cstdint>
#include <filesystem>
#include <string_view>

/* The writable storage of one Android guest instance: two host folders that the
 * guest mounts through darwinfs in data mode, the data folder at /data and the
 * metadata folder at /metadata, and in the metadata folder the file `misc`,
 * which the release's fstab names as /misc: the bootloader message that Android
 * reads and writes through libbootloader_message as it would a partition. The
 * host makes the folders and the file without SELinux labels, which the guest's
 * init gives them, and looks inside them only to read and clear the message and
 * to empty them when the guest asks for its data to be wiped. Nothing here may
 * run while a guest has the folders mounted. */
namespace uml::android {

/* The darwinfs tags under which the release's fstab mounts the two folders. */
inline constexpr std::string_view dataShareTag{"hostdata"};
inline constexpr std::string_view metadataShareTag{"hostmeta"};

/* The bootloader message's file in the metadata folder, and its size. */
inline constexpr std::string_view miscFileName{"misc"};
inline constexpr std::uint64_t miscFileBytes = 1'048'576ULL;

struct InstanceFolders {
	/* The host folders that hold the guest's /data and /metadata. */
	std::filesystem::path data;
	std::filesystem::path metadata;
};

/* `<metadata>/misc`. */
[[nodiscard]] std::filesystem::path miscFile(const InstanceFolders &folders);

/* Throws std::invalid_argument unless both paths are absolute and neither is,
 * holds or lies inside the other, as the text of the paths says. */
void checkFolderPaths(const InstanceFolders &folders);

struct PreparedFolders {
	/* The data folder was absent and is new: the guest starts with an empty
	 * /data, which is a new installation. */
	bool dataCreated = false;
	bool metadataCreated = false;
	/* The misc file was absent, or not a regular file of miscFileBytes, and
	 * is now a new one of zeros. */
	bool miscCreated = false;
};

/* What a start does before it attaches the folders: makes each folder that is
 * absent (its parent must exist), and makes the misc file when it is absent,
 * of another size or a symbolic link. A folder that exists must be a directory
 * and no link. Throws std::invalid_argument for a path or a file of the wrong
 * kind and std::system_error for an I/O failure. */
PreparedFolders prepareFolders(const InstanceFolders &folders);

/* Checks what prepareFolders makes: two directories, neither a link, readable
 * and writable by this process, neither the other or inside it once resolved,
 * and a misc file that is a regular file of miscFileBytes. Throws
 * std::invalid_argument. */
void validateFolders(const InstanceFolders &folders);

/* What the bootloader message asks the bootloader for (AOSP's struct
 * bootloader_message: a 32-byte command, a 32-byte status, 768 bytes of
 * newline-separated recovery arguments, then the stage). */
enum class BootloaderRequest {
	/* No command the host acts on, a command field without a terminator
	 * included. */
	none,
	/* `bootonce-bootloader`, which `reboot bootloader` leaves. */
	bootloader,
	/* `boot-recovery` with the argument `--wipe_data`: Android's own
	 * factory reset. */
	wipeData,
	/* `boot-recovery` with `--prompt_and_wipe_data` and not `--wipe_data`:
	 * RescueParty, after the guest failed to boot several times, asks the
	 * person whether to try again or wipe the data. */
	promptAndWipeData,
	/* Any other `boot-recovery`. */
	recovery,
};

/* The request in the misc file, which is read and not changed. Throws
 * std::invalid_argument for a misc file that is not a regular file of
 * miscFileBytes and std::system_error when it cannot be read. */
[[nodiscard]] BootloaderRequest readBootloaderRequest(
	const InstanceFolders &folders);

/* Zeroes the whole 2048-byte bootloader message and flushes it. */
void clearBootloaderMessage(const InstanceFolders &folders);

/* Empties the data folder and every entry of the metadata folder but the misc
 * file, with the guest metadata darwinfs keeps on both folders themselves and
 * the seeds' record (android_seeds.hpp), then zeroes the bootloader message: the next boot starts as a new instance's
 * first, on the same installation. The message is cleared last, so an erase
 * that a crash cuts short is made again at the next start. The folders stay.
 * Throws std::filesystem::filesystem_error or std::system_error. */
void eraseFolders(const InstanceFolders &folders);

/* What the host did, before a boot, with the request it found. */
enum class BootloaderAction {
	none,
	/* A bootloader request, which has no bootloader to take it: the command
	 * is cleared and the guest boots normally. */
	bootloaderCleared,
	/* A recovery request other than a wipe: there is no recovery, so the
	 * message is cleared and the guest boots normally. */
	recoveryCleared,
	/* Android's factory reset: the folders were erased (eraseFolders). */
	wiped,
	/* Android's factory reset, left in place (FactoryReset::leave): the guest
	 * must not boot until the caller has erased the instance, by removing its
	 * folders or through answerRescuePrompt's erase. */
	factoryReset,
	/* RescueParty's request, left in place: the guest must not boot until
	 * the person has answered it (answerRescuePrompt). */
	rescuePrompt,
};

/* What a launcher does with Android's factory reset. */
enum class FactoryReset {
	/* Erases the folders before the boot (eraseFolders): a launcher that
	 * erases the instance in place. */
	erase,
	/* Leaves the request for the caller, which erases the instance itself
	 * (BootloaderAction::factoryReset). */
	leave,
};

/* Makes the misc file again when it is missing or of another size, then acts
 * on the bootloader message: clears a bootloader or other recovery request,
 * erases the folders for a factory reset or leaves it for the caller, as
 * `reset` says, and leaves RescueParty's request for the caller to answer. */
BootloaderAction takeBootloaderRequest(
	const InstanceFolders &folders, FactoryReset reset = FactoryReset::erase);

/* The person's answer to RescueParty's request. */
enum class RescueAnswer {
	/* Boot again with the data as it is: the message is cleared. */
	tryAgain,
	/* Erase the data (eraseFolders). */
	erase,
};

/* Carries out `answer`. A host without a person to ask may answer for them.
 * The folders must exist; the request need not be pending, and erase also
 * carries out a factory reset that was left for the caller. */
void answerRescuePrompt(const InstanceFolders &folders, RescueAnswer answer);

} // namespace uml::android

#endif
