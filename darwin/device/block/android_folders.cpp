// SPDX-License-Identifier: GPL-2.0-or-later

#include "android_folders.hpp"
#include "android_gpt.hpp"
#include "android_seeds.hpp"

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstddef>
#include <optional>
#include <span>
#include <stdexcept>
#include <string>
#include <string_view>
#include <system_error>

#include <fcntl.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

namespace uml::android {
namespace {

/* struct bootloader_message in AOSP's bootloader_message.h. */
constexpr std::size_t messageSize = 2048;
constexpr std::size_t commandSize = 32;
constexpr std::size_t recoveryOffset = 64;
constexpr std::size_t recoverySize = 768;
constexpr std::string_view recoveryCommand{"boot-recovery"};
constexpr std::string_view bootloaderCommand{"bootonce-bootloader"};
constexpr std::string_view wipeDataArgument{"--wipe_data"};
constexpr std::string_view promptAndWipeDataArgument{"--prompt_and_wipe_data"};

/* darwinfs keeps the guest's owner, mode and labels of a shared folder itself
 * in attributes of the folder, under this prefix
 * (darwin/device/files/host_directories.hpp). */
constexpr std::string_view guestAttributePrefix{"com.kernarium.guest."};

using Message = std::array<std::byte, messageSize>;

[[noreturn]] void failWith(int error, const std::string &what)
{
	throw std::system_error(error, std::generic_category(), what);
}

class Descriptor final {
public:
	explicit Descriptor(int descriptor) noexcept : descriptor_(descriptor) {}
	~Descriptor()
	{
		if (descriptor_ >= 0)
			(void)close(descriptor_);
	}
	Descriptor(Descriptor &&other) noexcept : descriptor_(other.descriptor_)
	{
		other.descriptor_ = -1;
	}
	Descriptor(const Descriptor &) = delete;
	Descriptor &operator=(const Descriptor &) = delete;
	Descriptor &operator=(Descriptor &&) = delete;

	int get() const noexcept { return descriptor_; }

	void closeChecked(const std::string &what)
	{
		const int result = close(descriptor_);
		descriptor_ = -1;
		if (result != 0)
			failWith(errno, what);
	}

private:
	int descriptor_;
};

/* The path without a trailing separator, its `.` and `..` resolved as text. */
std::filesystem::path normalPath(const std::filesystem::path &path)
{
	auto normal = path.lexically_normal();
	if (!normal.has_filename() && normal.has_relative_path())
		normal = normal.parent_path();
	return normal;
}

/* Whether `inner` is `outer` or lies inside it. */
bool within(const std::filesystem::path &inner, const std::filesystem::path &outer)
{
	auto innerPart = inner.begin();
	for (const auto &part : outer) {
		if (innerPart == inner.end() || *innerPart != part)
			return false;
		++innerPart;
	}
	return true;
}

void requireApart(const std::filesystem::path &data,
		  const std::filesystem::path &metadata)
{
	if (within(data, metadata) || within(metadata, data))
		throw std::invalid_argument(
			"the Android data and metadata folders must be two folders, "
			"neither inside the other");
}

void flushDirectory(const std::filesystem::path &directory)
{
	const Descriptor descriptor{
		open(directory.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC)};
	if (descriptor.get() >= 0)
		(void)fsync(descriptor.get());
}

/* Makes `path` when it is absent; true when it did. */
bool makeFolder(const std::filesystem::path &path, const char *label)
{
	if (mkdir(path.c_str(), 0755) == 0) {
		flushDirectory(path.parent_path());
		return true;
	}
	const int error = errno;
	struct stat details {};
	if (error == EEXIST && lstat(path.c_str(), &details) == 0) {
		if (S_ISDIR(details.st_mode))
			return false;
		throw std::invalid_argument(std::string{"the Android "} + label +
					    " folder is not a directory: " +
					    path.string());
	}
	failWith(error, std::string{"cannot make the Android "} + label +
				" folder " + path.string());
}

/* Gives the metadata folder a misc file of zeros when it has none, or one of
 * another size, or a link in its place: a new file beside it renamed over it,
 * so a link is replaced and never followed. True when it did. */
bool ensureMiscFile(const InstanceFolders &folders)
{
	const auto misc = miscFile(folders);
	struct stat details {};
	if (lstat(misc.c_str(), &details) == 0) {
		if (S_ISREG(details.st_mode) &&
		    static_cast<std::uint64_t>(details.st_size) == miscFileBytes)
			return false;
		if (!S_ISREG(details.st_mode) && !S_ISLNK(details.st_mode))
			throw std::invalid_argument(
				"the Android misc file is not a regular file: " +
				misc.string());
	} else if (errno != ENOENT) {
		failWith(errno, "cannot inspect " + misc.string());
	}
	const auto temporary = folders.metadata /
		("." + std::string{miscFileName} + ".new-" +
		 std::to_string(getpid()));
	(void)unlink(temporary.c_str());
	try {
		Descriptor descriptor{open(temporary.c_str(),
			O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600)};
		if (descriptor.get() < 0)
			failWith(errno, "cannot make " + temporary.string());
		if (ftruncate(descriptor.get(),
			      static_cast<off_t>(miscFileBytes)) != 0)
			failWith(errno, "cannot size " + temporary.string());
		if (fsync(descriptor.get()) != 0)
			failWith(errno, "cannot flush " + temporary.string());
		descriptor.closeChecked("cannot close " + temporary.string());
		if (rename(temporary.c_str(), misc.c_str()) != 0)
			failWith(errno, "cannot replace " + misc.string());
	} catch (...) {
		(void)unlink(temporary.c_str());
		throw;
	}
	flushDirectory(folders.metadata);
	return true;
}

/* The misc file, opened without following a link and checked on the
 * descriptor. */
Descriptor openMisc(const InstanceFolders &folders, int flags)
{
	const auto misc = miscFile(folders);
	Descriptor descriptor{open(misc.c_str(), flags | O_NOFOLLOW | O_CLOEXEC)};
	if (descriptor.get() < 0) {
		if (errno == ELOOP)
			throw std::invalid_argument(
				"the Android misc file is a symbolic link: " +
				misc.string());
		failWith(errno, "cannot open " + misc.string());
	}
	struct stat details {};
	if (fstat(descriptor.get(), &details) != 0)
		failWith(errno, "cannot inspect " + misc.string());
	if (!S_ISREG(details.st_mode) ||
	    static_cast<std::uint64_t>(details.st_size) != miscFileBytes)
		throw std::invalid_argument(
			"the Android misc file is not a regular file of 1 MiB: " +
			misc.string());
	return descriptor;
}

Message readMessage(const InstanceFolders &folders)
{
	const auto descriptor = openMisc(folders, O_RDONLY);
	Message message {};
	std::size_t done = 0;
	while (done < message.size()) {
		const auto count = pread(descriptor.get(), message.data() + done,
					 message.size() - done,
					 static_cast<off_t>(done));
		if (count < 0 && errno == EINTR)
			continue;
		if (count <= 0)
			failWith(count < 0 ? errno : EIO,
				 "cannot read the Android bootloader message");
		done += static_cast<std::size_t>(count);
	}
	return message;
}

/* Zeroes the first `bytes` of the message and flushes them. */
void zeroMessage(const InstanceFolders &folders, std::size_t bytes)
{
	auto descriptor = openMisc(folders, O_WRONLY);
	const Message zeros {};
	writeAll(descriptor.get(), 0, std::span{zeros}.first(bytes));
	if (fsync(descriptor.get()) != 0)
		failWith(errno, "cannot flush the Android bootloader message");
	descriptor.closeChecked("cannot close the Android bootloader message");
}

/* The text of a field: its bytes up to the first zero. */
std::optional<std::string_view> fieldText(const Message &message,
					  std::size_t offset, std::size_t size)
{
	const auto begin = message.begin() + static_cast<std::ptrdiff_t>(offset);
	const auto end = begin + static_cast<std::ptrdiff_t>(size);
	const auto terminator = std::find(begin, end, std::byte{});
	if (terminator == end)
		return std::nullopt;
	return std::string_view{reinterpret_cast<const char *>(&*begin),
				static_cast<std::size_t>(terminator - begin)};
}

bool hasLine(std::string_view text, std::string_view line)
{
	while (!text.empty()) {
		const auto end = std::min(text.find('\n'), text.size());
		if (text.substr(0, end) == line)
			return true;
		text.remove_prefix(std::min(end + 1U, text.size()));
	}
	return false;
}

BootloaderRequest classify(const Message &message)
{
	const auto command = fieldText(message, 0, commandSize);
	if (command == bootloaderCommand)
		return BootloaderRequest::bootloader;
	if (command != recoveryCommand)
		return BootloaderRequest::none;
	/* Recovery's arguments fill their field when no terminator ends them. */
	const auto arguments = fieldText(message, recoveryOffset, recoverySize)
		.value_or(std::string_view{
			reinterpret_cast<const char *>(message.data() + recoveryOffset),
			recoverySize});
	if (hasLine(arguments, wipeDataArgument))
		return BootloaderRequest::wipeData;
	if (hasLine(arguments, promptAndWipeDataArgument))
		return BootloaderRequest::promptAndWipeData;
	return BootloaderRequest::recovery;
}

/* Removes the guest's attributes of a folder, and the seeds' record, which
 * goes with the guest's data. */
void removeGuestAttributes(const std::filesystem::path &directory)
{
	const auto size = listxattr(directory.c_str(), nullptr, 0, XATTR_NOFOLLOW);
	if (size <= 0)
		return;
	std::string names(static_cast<std::size_t>(size), '\0');
	const auto listed = listxattr(directory.c_str(), names.data(), names.size(),
				      XATTR_NOFOLLOW);
	if (listed <= 0)
		return;
	names.resize(static_cast<std::size_t>(listed));
	for (std::size_t start = 0; start < names.size();) {
		const auto end = names.find('\0', start);
		const std::string name = names.substr(start, end - start);
		start = end == std::string::npos ? names.size() : end + 1;
		if ((std::string_view{name}.starts_with(guestAttributePrefix) ||
		     name == seedRecordAttribute) &&
		    removexattr(directory.c_str(), name.c_str(), XATTR_NOFOLLOW) != 0)
			throw std::filesystem::filesystem_error(
				"cannot remove " + name, directory,
				std::error_code(errno, std::generic_category()));
	}
}

/* Removes every entry of `directory` but `kept` (none when empty), and the
 * guest's attributes of the directory itself. */
void emptyFolder(const std::filesystem::path &directory, std::string_view kept)
{
	for (const auto &entry : std::filesystem::directory_iterator(directory))
		if (kept.empty() || entry.path().filename() != kept)
			std::filesystem::remove_all(entry.path());
	removeGuestAttributes(directory);
	flushDirectory(directory);
}

void requireFolder(const std::filesystem::path &path, const char *label)
{
	struct stat details {};
	if (lstat(path.c_str(), &details) != 0 || !S_ISDIR(details.st_mode))
		throw std::invalid_argument(std::string{"the Android "} + label +
					    " folder is not a directory: " +
					    path.string());
	if (access(path.c_str(), R_OK | W_OK | X_OK) != 0)
		throw std::invalid_argument(std::string{"the Android "} + label +
					    " folder is not writable: " +
					    path.string());
}

} // namespace

std::filesystem::path miscFile(const InstanceFolders &folders)
{
	return folders.metadata / miscFileName;
}

void checkFolderPaths(const InstanceFolders &folders)
{
	if (!folders.data.is_absolute() || !folders.metadata.is_absolute())
		throw std::invalid_argument(
			"the Android data and metadata folder paths must be absolute");
	requireApart(normalPath(folders.data), normalPath(folders.metadata));
}

PreparedFolders prepareFolders(const InstanceFolders &folders)
{
	checkFolderPaths(folders);
	PreparedFolders prepared;
	prepared.dataCreated = makeFolder(folders.data, "data");
	prepared.metadataCreated = makeFolder(folders.metadata, "metadata");
	prepared.miscCreated = ensureMiscFile(folders);
	return prepared;
}

void validateFolders(const InstanceFolders &folders)
{
	checkFolderPaths(folders);
	requireFolder(folders.data, "data");
	requireFolder(folders.metadata, "metadata");
	/* Resolved, the two are still apart: a link above either folder may lead
	 * one into the other. */
	std::error_code error;
	const auto data = std::filesystem::canonical(folders.data, error);
	const auto metadata = error ? std::filesystem::path{}
		: std::filesystem::canonical(folders.metadata, error);
	if (error)
		throw std::invalid_argument(
			"the Android data and metadata folders cannot be resolved");
	requireApart(data, metadata);
	(void)openMisc(folders, O_RDWR);
}

BootloaderRequest readBootloaderRequest(const InstanceFolders &folders)
{
	return classify(readMessage(folders));
}

void clearBootloaderMessage(const InstanceFolders &folders)
{
	zeroMessage(folders, messageSize);
}

void eraseFolders(const InstanceFolders &folders)
{
	validateFolders(folders);
	emptyFolder(folders.data, {});
	emptyFolder(folders.metadata, miscFileName);
	clearBootloaderMessage(folders);
}

BootloaderAction takeBootloaderRequest(const InstanceFolders &folders,
				       FactoryReset reset)
{
	if (reset != FactoryReset::erase && reset != FactoryReset::leave)
		throw std::invalid_argument("unknown factory reset handling");
	(void)ensureMiscFile(folders);
	validateFolders(folders);
	switch (readBootloaderRequest(folders)) {
	case BootloaderRequest::none:
		break;
	case BootloaderRequest::bootloader:
		/* Only the command: the rest of the message is Android's. */
		zeroMessage(folders, commandSize);
		return BootloaderAction::bootloaderCleared;
	case BootloaderRequest::recovery:
		clearBootloaderMessage(folders);
		return BootloaderAction::recoveryCleared;
	case BootloaderRequest::wipeData:
		if (reset == FactoryReset::leave)
			return BootloaderAction::factoryReset;
		eraseFolders(folders);
		return BootloaderAction::wiped;
	case BootloaderRequest::promptAndWipeData:
		return BootloaderAction::rescuePrompt;
	}
	return BootloaderAction::none;
}

void answerRescuePrompt(const InstanceFolders &folders, RescueAnswer answer)
{
	if (answer != RescueAnswer::tryAgain && answer != RescueAnswer::erase)
		throw std::invalid_argument("unknown answer to the rescue prompt");
	(void)ensureMiscFile(folders);
	validateFolders(folders);
	if (answer == RescueAnswer::erase)
		eraseFolders(folders);
	else
		clearBootloaderMessage(folders);
}

} // namespace uml::android
