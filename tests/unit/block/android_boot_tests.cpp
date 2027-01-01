// SPDX-License-Identifier: GPL-2.0-or-later

#include "android_boot.hpp"
#include "require.hpp"
#include "scratch_directory.hpp"

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <future>
#include <iterator>
#include <map>
#include <memory>
#include <span>
#include <stdexcept>
#include <string>
#include <string_view>
#include <system_error>
#include <thread>
#include <vector>

#include <fcntl.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

namespace {

namespace android = uml::android;
namespace fs = std::filesystem;
using uml::testing::require;
using uml::testing::requireThrows;

constexpr std::uint64_t sectorSize = android::sectorSize;
constexpr std::uint64_t mebibyte = android::mebibyte;
constexpr std::uint64_t pageSize = 4096;
/* The ramdisks the fixture's boot images carry (android_release_fixture.py). */
constexpr std::uint64_t normalRamdiskSize = 8192;

std::string readText(const fs::path &path)
{
	std::FILE *file = std::fopen(path.c_str(), "rb");
	require(file != nullptr);
	std::string text(static_cast<std::size_t>(fs::file_size(path)), '\0');
	require(std::fread(text.data(), 1, text.size(), file) == text.size());
	require(std::fclose(file) == 0);
	return text;
}

void writeText(const fs::path &path, std::string_view text)
{
	std::FILE *file = std::fopen(path.c_str(), "wb");
	require(file != nullptr);
	require(std::fwrite(text.data(), 1, text.size(), file) == text.size());
	require(std::fclose(file) == 0);
}

std::string replaceOnce(std::string text, std::string_view from,
			std::string_view to)
{
	const auto first = text.find(from);
	require(first != std::string::npos, "the mutation target is absent");
	require(text.find(from, first + 1U) == std::string::npos,
		"the mutation target is not unique");
	text.replace(first, from.size(), to);
	return text;
}

std::vector<std::byte> readRange(const fs::path &path, std::uint64_t offset,
				 std::size_t size)
{
	const int descriptor = open(path.c_str(), O_RDONLY);
	require(descriptor >= 0);
	std::vector<std::byte> bytes(size);
	std::size_t done = 0;
	while (done < size) {
		const auto count = pread(descriptor, bytes.data() + done, size - done,
					 static_cast<off_t>(offset + done));
		require(count > 0);
		done += static_cast<std::size_t>(count);
	}
	require(close(descriptor) == 0);
	return bytes;
}

void writeAt(const fs::path &path, std::uint64_t offset,
	     std::span<const std::byte> bytes)
{
	const int descriptor = open(path.c_str(), O_RDWR);
	require(descriptor >= 0);
	android::writeAll(descriptor, offset, bytes);
	require(close(descriptor) == 0);
}

void flipByte(const fs::path &path, std::uint64_t offset)
{
	auto byte = readRange(path, offset, 1);
	byte[0] ^= std::byte{0x80};
	writeAt(path, offset, byte);
}

std::vector<std::byte> bytesOf(std::string_view text)
{
	const auto span = std::as_bytes(std::span{text.data(), text.size()});
	return {span.begin(), span.end()};
}

std::size_t entryCount(const fs::path &directory)
{
	return static_cast<std::size_t>(std::distance(
		fs::directory_iterator(directory), fs::directory_iterator{}));
}

struct Fixture {
	fs::path root;
	fs::path release;
	android::Layout layout;
};

Fixture openFixture(const fs::path &root)
{
	Fixture fixture;
	fixture.root = root;
	fixture.release = root / "release";
	fixture.layout =
		android::readLayout(fixture.release / android::releaseLayout);
	return fixture;
}

/* A private copy of the release that a test may damage. */
fs::path copyRelease(const Fixture &fixture, const fs::path &directory,
		     const std::string &name)
{
	const auto copy = directory / name;
	fs::copy(fixture.release, copy, fs::copy_options::recursive);
	return copy;
}

/* An instance's folders below `directory`, made as a start makes them. */
android::InstanceFolders newFolders(const fs::path &directory)
{
	const android::InstanceFolders folders{directory / "data",
					       directory / "metadata"};
	(void)android::prepareFolders(folders);
	return folders;
}

/* Leaves `command` and its terminator in the command field and `recovery` in
 * the recovery field, after zeroing the 2 KiB message so an earlier command
 * leaves nothing behind. */
void requestCommand(const android::InstanceFolders &folders,
		    const std::string &command, const std::string &recovery = {})
{
	const auto misc = android::miscFile(folders);
	const std::array<std::byte, 2048> cleared {};
	writeAt(misc, 0, cleared);
	writeAt(misc, 0, std::as_bytes(std::span{command.data(), command.size() + 1U}));
	if (!recovery.empty())
		writeAt(misc, 64, bytesOf(recovery));
}

std::string miscCommand(const android::InstanceFolders &folders)
{
	const auto bytes = readRange(android::miscFile(folders), 0, 32);
	std::string command;
	for (const auto value : bytes) {
		if (value == std::byte{})
			break;
		command.push_back(static_cast<char>(value));
	}
	return command;
}

/* The whole misc file, which the tests compare. */
std::vector<std::byte> miscBytes(const android::InstanceFolders &folders)
{
	return readRange(android::miscFile(folders), 0,
			 static_cast<std::size_t>(android::miscFileBytes));
}

bool allZero(std::span<const std::byte> bytes)
{
	return std::all_of(bytes.begin(), bytes.end(),
			   [](std::byte value) { return value == std::byte{}; });
}

/* Whether the 2048-byte bootloader message is all zero. */
bool messageCleared(const android::InstanceFolders &folders)
{
	return allZero(readRange(android::miscFile(folders), 0, 2048));
}

/* ------------------------------------------------------------ layout */

void testGuid()
{
	const auto guid = android::parseGuid("0fc63daf-8483-4772-8e79-3d69d8477de4");
	const std::array<std::uint8_t, 16> expected {
		0xaf, 0x3d, 0xc6, 0x0f, 0x83, 0x84, 0x72, 0x47,
		0x8e, 0x79, 0x3d, 0x69, 0xd8, 0x47, 0x7d, 0xe4};
	require(guid.bytes == expected);
	for (const std::string_view bad :
	     {"", "0fc63daf-8483-4772-8e79-3d69d8477de",
	      "0FC63DAF-8483-4772-8E79-3D69D8477DE4",
	      "0fc63daf84834772-8e79-3d69d8477de4-",
	      "0fc63daf-8483-4772-8e79-3d69d8477deg",
	      "{0fc63daf-8483-4772-8e79-3d69d8477de4}"})
		requireThrows([&] { (void)android::parseGuid(bad); });
}

void testLayoutParsing(const Fixture &fixture)
{
	const auto &layout = fixture.layout;
	const std::array<std::string_view, 6> order {
		"init_boot", "system", "system_ext", "vendor", "product", "odm"};
	require(layout.systemPartitions.size() == order.size());
	/* The 17 KiB of tables round up to LBA 40; every partition follows its
	 * predecessor and wastes under a page. */
	std::uint64_t cursor = 40U * sectorSize;
	for (std::size_t index = 0; index < order.size(); ++index) {
		const auto &partition = layout.systemPartitions[index];
		require(partition.name == order[index]);
		require(partition.offset == cursor);
		require(partition.offset % pageSize == 0 && partition.size % pageSize == 0);
		require(partition.size >= partition.imageBytes &&
			partition.size - partition.imageBytes < pageSize);
		cursor += partition.size;
	}
	require(layout.systemPartition("init_boot").imageBytes == pageSize + normalRamdiskSize);
	require(layout.systemPartition("odm").imageBytes == 4097);
	require(layout.systemDiskBytes ==
		fs::file_size(fixture.release / android::releaseSystemDisk));
	require(layout.systemDiskBytes % pageSize == 0);
	require(layout.systemDiskSha256.size() == 64);
	requireThrows([&] { (void)layout.systemPartition("userdata"); });
	requireThrows([&] { (void)layout.systemPartition("recovery"); });
}

void testLayoutRefusals(const Fixture &fixture)
{
	const auto text = readText(fixture.release / android::releaseLayout);
	(void)android::parseLayout(text);
	const auto &layout = fixture.layout;
	const auto start = [&](std::size_t index, std::uint64_t offset) {
		return std::pair{
			"\"start_bytes\": " + std::to_string(layout.systemPartitions[index].offset),
			"\"start_bytes\": " + std::to_string(offset)};
	};
	const auto misaligned = start(0, layout.systemPartitions[0].offset + 512U);
	const auto gap = start(1, layout.systemPartitions[1].offset + pageSize);
	const auto digestWithCapital = [&] {
		auto digest = layout.systemPartitions[2].sha256;
		const auto letter = digest.find_first_of("abcdef");
		require(letter != std::string::npos);
		digest[letter] = static_cast<char>(digest[letter] - 32);
		return digest;
	}();

	struct Mutation {
		const char *label;
		std::string document;
	};
	const std::vector<Mutation> mutations {
		{"version", replaceOnce(text, "\"schema_version\": 3", "\"schema_version\": 4")},
		{"sector size", replaceOnce(text, "\"sector_size\": 512", "\"sector_size\": 4096")},
		{"duplicate key", replaceOnce(text, "\"sector_size\": 512,",
					      "\"sector_size\": 512,\n  \"sector_size\": 512,")},
		{"unknown key", replaceOnce(text, "\"sector_size\": 512,",
					    "\"sector_size\": 512,\n  \"extra\": 1,")},
		{"fraction", replaceOnce(text, "\"sector_size\": 512", "\"sector_size\": 512.0")},
		{"negative", replaceOnce(text, "\"sector_size\": 512", "\"sector_size\": -512")},
		{"leading zero", replaceOnce(text, "\"sector_size\": 512", "\"sector_size\": 0512")},
		{"huge integer", replaceOnce(text, "\"sector_size\": 512",
					     "\"sector_size\": 99999999999999999999999")},
		{"name case", replaceOnce(text, "\"name\": \"odm\"", "\"name\": \"Odm\"")},
		{"name repeats", replaceOnce(text, "\"name\": \"odm\"", "\"name\": \"vendor\"")},
		{"no init_boot", replaceOnce(text, "\"name\": \"init_boot\"", "\"name\": \"init_boox\"")},
		{"misaligned start", replaceOnce(text, misaligned.first, misaligned.second)},
		{"gap before a partition", replaceOnce(text, gap.first, gap.second)},
		{"not exact fit",
		 replaceOnce(text, "\"size_bytes\": " + std::to_string(layout.systemPartitions[0].size),
			     "\"size_bytes\": " + std::to_string(layout.systemPartitions[0].size + pageSize))},
		{"upper-case digest",
		 replaceOnce(text, layout.systemPartitions[2].sha256, digestWithCapital)},
		{"truncated", text.substr(0, text.size() / 2)},
		{"trailing text", text + "x"},
		{"unicode escape", replaceOnce(text, "\"sector_size\"", "\"sector\\u005fsize\"")},
		{"non-ASCII", replaceOnce(text, "\"sector_size\"", "\"sector_size\xc3\xa9\"")},
	};
	for (const auto &mutation : mutations) {
		bool thrown = false;
		try {
			(void)android::parseLayout(mutation.document);
		} catch (const std::invalid_argument &) {
			thrown = true;
		}
		if (!thrown)
			uml::testing::fail(std::string{"layout accepted: "} + mutation.label);
	}
	requireThrows([] { (void)android::parseLayout(""); });
	requireThrows([] { (void)android::parseLayout("[]"); });
	requireThrows([] { (void)android::parseLayout(std::string(2U * mebibyte, ' ')); });
	/* Deep nesting stops at a bound instead of the stack. */
	requireThrows([] {
		(void)android::parseLayout(std::string(200, '[') + std::string(200, ']'));
	});

	/* A release from before the folders, whose layout has a data disk, is
	 * refused as such, whatever else its layout says. */
	const auto older = [](const std::string &document) {
		try {
			(void)android::parseLayout(document);
		} catch (const std::invalid_argument &error) {
			return std::string_view{error.what()}.find(
				       "older than this host") != std::string_view::npos;
		}
		return false;
	};
	require(older(replaceOnce(text, "\"schema_version\": 3", "\"schema_version\": 2")));
	require(older(replaceOnce(text, "\"sector_size\": 512,",
				  "\"sector_size\": 512,\n  \"data_disk\": {},")));
	require(older(replaceOnce(replaceOnce(text, "\"schema_version\": 3",
					      "\"schema_version\": 2"),
				  "\"sector_size\": 512,",
				  "\"sector_size\": 512,\n  \"data_disk\": {},")));
	require(!older(replaceOnce(text, "\"schema_version\": 3", "\"schema_version\": 4")));
}

/* -------------------------------------------------------- system disk */

void testSystemDisk(const Fixture &fixture, const fs::path &directory)
{
	const auto folders = newFolders(directory);
	const auto release = copyRelease(fixture, directory, "tampered");
	const auto system = release / android::releaseSystemDisk;
	const android::Storage storage{release, folders};
	require(storage.systemDisk() == system);

	const auto &layout = fixture.layout;
	const auto backupEntries = layout.systemGpt().backupEntriesLba() * sectorSize;
	const auto last = layout.systemDiskBytes - sectorSize;
	/* Every region of the metadata is compared, not only the fields the
	 * kernel reads. */
	for (const auto offset : {std::uint64_t{450}, sectorSize + 20U,
				  sectorSize + 40U, 2U * sectorSize + 5U,
				  2U * sectorSize + 128U + 56U, backupEntries + 3U,
				  last + 24U, last + 88U}) {
		flipByte(system, offset);
		requireThrows([&] { storage.validate(); });
		requireThrows([&] { (void)storage.takeBootloaderRequest(); });
		requireThrows([&] { (void)android::Storage{release, folders}; });
		flipByte(system, offset);
		storage.validate();
	}

	/* Payload bytes are not read at boot; the installer verified them. */
	flipByte(system, layout.systemPartition("odm").offset + 5U);
	storage.validate();
	flipByte(system, layout.systemPartition("odm").offset + 5U);

	/* The size is exact. */
	for (const std::uint64_t size : {layout.systemDiskBytes + pageSize,
					 layout.systemDiskBytes - pageSize,
					 std::uint64_t{3'274'702'848ULL}}) {
		const auto sized = copyRelease(fixture, directory, "sized");
		fs::resize_file(sized / android::releaseSystemDisk, size);
		requireThrows([&] { (void)android::Storage{sized, folders}; });
		fs::remove_all(sized);
	}

	/* A link is not a disk. */
	const auto moved = release / "guest/system.moved";
	fs::rename(system, moved);
	fs::create_symlink(moved, system);
	requireThrows([&] { storage.validate(); });
	fs::remove(system);
	fs::rename(moved, system);
	storage.validate();

	/* Neither is a missing layout, a layout of another schema, or a layout
	 * that is not a file. */
	const auto layoutPath = release / android::releaseLayout;
	const auto layoutText = readText(layoutPath);
	writeText(layoutPath,
		  replaceOnce(layoutText, "\"schema_version\": 3", "\"schema_version\": 2"));
	requireThrows([&] { (void)android::Storage{release, folders}; });
	fs::remove(layoutPath);
	requireThrows([&] { (void)android::Storage{release, folders}; });
	fs::create_directory(layoutPath);
	requireThrows([&] { (void)android::Storage{release, folders}; });
	fs::remove(layoutPath);
	writeText(layoutPath, layoutText);
	(void)android::Storage{release, folders};
}

/* ------------------------------------------------------------ folders */

/* A start makes what is absent and keeps what is there: two folders, and a
 * misc file of a mebibyte of zeros that is made again when it is missing, of
 * another size or a link, never written through the link. */
void testFolders(const fs::path &directory)
{
	const android::InstanceFolders folders{directory / "data",
					       directory / "metadata"};
	auto prepared = android::prepareFolders(folders);
	require(prepared.dataCreated && prepared.metadataCreated && prepared.miscCreated);
	require(fs::is_directory(folders.data) && fs::is_empty(folders.data));
	require(fs::is_regular_file(android::miscFile(folders)));
	require(fs::file_size(android::miscFile(folders)) == android::miscFileBytes);
	require(allZero(miscBytes(folders)));
	require(entryCount(folders.metadata) == 1, "the metadata folder holds misc alone");
	android::validateFolders(folders);

	/* What exists is kept, the data and the message included. */
	writeText(folders.data / "kept", "kept");
	requestCommand(folders, "boot-recovery");
	prepared = android::prepareFolders(folders);
	require(!prepared.dataCreated && !prepared.metadataCreated && !prepared.miscCreated);
	require(readText(folders.data / "kept") == "kept");
	require(miscCommand(folders) == "boot-recovery");

	/* A data folder that is gone is a new one; the metadata folder too. */
	fs::remove_all(folders.data);
	prepared = android::prepareFolders(folders);
	require(prepared.dataCreated && !prepared.metadataCreated && !prepared.miscCreated);

	/* The misc file is made again when it is missing, of another size or a
	 * link, and the link's target is not touched. */
	const auto misc = android::miscFile(folders);
	fs::remove(misc);
	require(android::prepareFolders(folders).miscCreated);
	fs::resize_file(misc, android::miscFileBytes + 1U);
	require(android::prepareFolders(folders).miscCreated);
	require(fs::file_size(misc) == android::miscFileBytes && allZero(miscBytes(folders)));
	const auto target = directory / "target";
	writeText(target, std::string(android::miscFileBytes, 'x'));
	fs::remove(misc);
	fs::create_symlink(target, misc);
	requireThrows([&] { android::validateFolders(folders); });
	require(android::prepareFolders(folders).miscCreated);
	require(!fs::is_symlink(misc) && fs::is_regular_file(misc));
	require(readText(target) == std::string(android::miscFileBytes, 'x'));
	/* A directory in its place is an error, not something to remove. */
	fs::remove(misc);
	fs::create_directory(misc);
	requireThrows([&] { (void)android::prepareFolders(folders); });
	requireThrows([&] { android::validateFolders(folders); });
	fs::remove(misc);
	(void)android::prepareFolders(folders);

	/* A folder that is a file or a link, a folder whose parent is missing,
	 * relative paths and folders that are one or nest are refused. */
	const auto file = directory / "file";
	writeText(file, "");
	const auto link = directory / "link";
	fs::create_directory_symlink(folders.data, link);
	for (const auto &bad : std::vector<android::InstanceFolders>{
		     {file, folders.metadata},
		     {link, folders.metadata},
		     {directory / "missing" / "data", folders.metadata},
		     {"data", folders.metadata},
		     {folders.data, "metadata"},
		     {folders.data, folders.data},
		     {folders.data, folders.data / "metadata"},
		     {folders.metadata / "data", folders.metadata},
		     {directory / "data/", directory / "data/./"},
		     {directory / "metadata/../data", folders.data / "x"}}) {
		requireThrows([&] { (void)android::prepareFolders(bad); });
		requireThrows([&] { android::validateFolders(bad); });
	}
	require(!fs::exists(directory / "missing"));
	/* A link above a folder that leads one into the other is found once the
	 * paths are resolved. */
	const auto nested = directory / "nested";
	fs::create_directory(nested);
	fs::create_directory_symlink(folders.data, directory / "into-data");
	const android::InstanceFolders throughLink{
		folders.data, directory / "into-data" / "metadata"};
	(void)android::prepareFolders(throughLink);
	requireThrows([&] { android::validateFolders(throughLink); });
	android::checkFolderPaths(throughLink);
	/* Sibling folders that share a prefix of their names are two folders. */
	android::checkFolderPaths({directory / "data", directory / "data-old"});
}

/* ------------------------------------------------------------- boot */

void testStorageBoot(const Fixture &fixture, const fs::path &directory)
{
	const auto &layout = fixture.layout;
	const auto folders = newFolders(directory);
	const android::Storage storage{fixture.release, folders};
	const auto &initBoot = layout.systemPartition("init_boot");
	require(storage.folders().data == folders.data &&
		storage.folders().metadata == folders.metadata && storage.media().empty());

	const auto boot = storage.selectBoot();
	require(boot.kind() == android::RamdiskKind::stock && boot.ramdiskFile.empty());
	require(boot.ramdisk.offset == initBoot.offset + pageSize);
	require(boot.ramdisk.size == normalRamdiskSize);
	requireThrows([&] { (void)storage.selectBoot(static_cast<android::RootMode>(9)); });

	/* The arguments attach the system disk read-only as the only disk and
	 * share the two folders under the tags the release's fstab mounts. */
	const auto system = (fixture.release / android::releaseSystemDisk).string();
	const auto arguments = storage.launchArguments(boot);
	/* and maps it once more behind the guest's memory, in whole 4 MiB. */
	const auto window = "image_window=" +
		std::to_string((fs::file_size(system) + (4U << 20U) - 1U) /
			       (4U << 20U) * (4U << 20U)) + "," + system;
	require((arguments == std::vector<std::string>{
		"ubd0r=" + system,
		window,
		"--host-directory=hostmeta=" + folders.metadata.string(),
		"--host-directory=hostdata=" + folders.data.string(),
		"initrd=" + system,
		"initrd_offset=" + std::to_string(initBoot.offset + pageSize),
		"initrd_size=" + std::to_string(normalRamdiskSize),
		"root=/dev/ram0",
		"rootfstype=ramfs"}));
	/* The data folder's files get a window, or the caller's own. */
	std::vector<std::string> windows{"a"};
	android::addFilesWindow(windows);
	android::addFilesWindow(windows);
	require((windows == std::vector<std::string>{"a", "files_window=512M"}));
	windows = {"files_window=0", "a"};
	android::addFilesWindow(windows);
	require(windows.size() == 2);
	/* A shared storage folder adds its share and the property vold reads. */
	const auto media = directory / "media";
	fs::create_directory(media);
	const android::Storage withMedia{fixture.release, folders, media};
	auto withMediaArguments = arguments;
	withMediaArguments.push_back("--host-directory=media=" + media.string());
	withMediaArguments.emplace_back("androidboot.kernarium.host_media=1");
	require(withMedia.launchArguments(boot) == withMediaArguments);
	requireThrows([&] { (void)android::Storage{fixture.release, folders, "media"}; });
	requireThrows([&] {
		(void)android::Storage{fixture.release, folders, folders.data / "media"};
	});
	requireThrows([&] {
		(void)android::Storage{fixture.release, folders, folders.metadata};
	});

	/* Folders that are gone, or a misc file that is not one, stop the next
	 * boot; the bootloader request's step makes misc again. */
	fs::remove(android::miscFile(folders));
	requireThrows([&] { (void)storage.selectBoot(); });
	require(storage.takeBootloaderRequest() == android::BootloaderAction::none);
	(void)storage.selectBoot();
	fs::rename(folders.data, directory / "moved");
	requireThrows([&] { (void)storage.selectBoot(); });
	requireThrows([&] { (void)storage.takeBootloaderRequest(); });
	fs::rename(directory / "moved", folders.data);
	(void)storage.selectBoot();

	/* A boot partition that is not a kernelless v4 image, or whose ramdisk
	 * does not fit the image, is refused. */
	const auto release = copyRelease(fixture, directory, "boot-images");
	const android::Storage damaged{release, folders};
	const auto disk = release / android::releaseSystemDisk;
	flipByte(disk, initBoot.offset);
	requireThrows([&] { (void)damaged.selectBoot(); });
	flipByte(disk, initBoot.offset);
	(void)damaged.selectBoot();
	writeAt(disk, initBoot.offset + 12U + 3U, bytesOf(std::string(1, '\x7f')));
	requireThrows([&] { (void)damaged.selectBoot(); });
	fs::remove_all(release);
}

/* The host acts on the bootloader message before every boot, as a bootloader
 * would: there is no bootloader and no recovery, so their requests are
 * cleared, Android's factory reset empties the folders, and RescueParty's
 * request is left for the person to answer. */
void testBootloaderMessage(const Fixture &fixture, const fs::path &directory)
{
	using android::BootloaderAction;
	using android::BootloaderRequest;
	const auto folders = newFolders(directory);
	const android::Storage storage{fixture.release, folders};

	/* Nothing to do leaves the file alone. */
	const auto pristine = miscBytes(folders);
	require(android::readBootloaderRequest(folders) == BootloaderRequest::none);
	require(storage.takeBootloaderRequest() == BootloaderAction::none);
	require(miscBytes(folders) == pristine);

	/* A bootloader request: only the 32-byte command field changes. A
	 * status, recovery and stage that follow it in the message stay, and so
	 * does what lies past the message. */
	requestCommand(folders, "bootonce-bootloader", "recovery-field-stays");
	writeAt(android::miscFile(folders), 4096, bytesOf("past-the-message"));
	const auto requested = miscBytes(folders);
	require(android::readBootloaderRequest(folders) == BootloaderRequest::bootloader);
	require(storage.takeBootloaderRequest() == BootloaderAction::bootloaderCleared);
	auto expected = requested;
	std::fill_n(expected.begin(), 32, std::byte{});
	require(miscBytes(folders) == expected);
	require(storage.takeBootloaderRequest() == BootloaderAction::none);

	/* Only the exact commands: a longer or shorter name, and a field with no
	 * terminator, are none, and stay. */
	for (const std::string other : {"bootonce-bootloader2", "bootonce-bootload",
					"boot-bootloader", "boot-fastboot",
					"boot-recoveryx", "boot-recover"}) {
		requestCommand(folders, other, "recovery\n--wipe_data\n");
		require(android::readBootloaderRequest(folders) == BootloaderRequest::none);
		require(storage.takeBootloaderRequest() == BootloaderAction::none);
		require(miscCommand(folders) == other);
	}
	requestCommand(folders, "");
	writeAt(android::miscFile(folders), 0, bytesOf(std::string(32, 'b')));
	require(storage.takeBootloaderRequest() == BootloaderAction::none);
	(void)storage.selectBoot();

	/* Any recovery request that is not a wipe: the whole message is
	 * cleared, and the rest of the file stays. */
	const std::string reason{"--reason=test\n--locale=en-US\n"};
	for (const std::string &arguments : std::vector<std::string>{
		     "", "recovery\n", "recovery\n--update_package=/x\n",
		     "recovery\n--wipe_data_x\n", "recovery\n --wipe_data\n",
		     "recovery\n--wipe_data \n", "recovery\n--wipe_cache\n" + reason,
		     "recovery\n--prompt_and_wipe_datax\n"}) {
		requestCommand(folders, "boot-recovery", arguments);
		require(android::readBootloaderRequest(folders) == BootloaderRequest::recovery);
		require(storage.takeBootloaderRequest() == BootloaderAction::recoveryCleared);
		require(messageCleared(folders));
		require(readRange(android::miscFile(folders), 4096, 16) ==
			bytesOf("past-the-message"));
	}

	/* The factory reset's arguments, on a line of their own anywhere among
	 * the others, even when no terminator ends the field. */
	for (const std::string &arguments : std::vector<std::string>{
		     "recovery\n--wipe_data\n" + reason,
		     "recovery\n" + reason + "--wipe_data",
		     "--wipe_data\n",
		     "recovery\n--prompt_and_wipe_data\n--wipe_data\n"})
	{
		requestCommand(folders, "boot-recovery", arguments);
		require(android::readBootloaderRequest(folders) == BootloaderRequest::wipeData);
	}
	std::string full(768, 'x');
	full.replace(0, 12, "--wipe_data\n");
	requestCommand(folders, "boot-recovery", full);
	require(android::readBootloaderRequest(folders) == BootloaderRequest::wipeData);
	for (const std::string &arguments : std::vector<std::string>{
		     "recovery\n--prompt_and_wipe_data\n" + reason,
		     "recovery\n--prompt_and_wipe_data"}) {
		requestCommand(folders, "boot-recovery", arguments);
		require(android::readBootloaderRequest(folders) ==
			BootloaderRequest::promptAndWipeData);
	}

	/* A request the host cannot clear is an error, not a silent boot. */
	requestCommand(folders, "bootonce-bootloader");
	const auto misc = android::miscFile(folders);
	require(chmod(misc.c_str(), S_IRUSR) == 0);
	requireThrows([&] { (void)storage.takeBootloaderRequest(); });
	require(chmod(misc.c_str(), S_IRUSR | S_IWUSR) == 0);
	require(miscCommand(folders) == "bootonce-bootloader");
	require(storage.takeBootloaderRequest() == BootloaderAction::bootloaderCleared);
}

/* Android's factory reset empties both folders, but for misc, and the guest
 * metadata darwinfs keeps on the folders themselves; the folders, the
 * installation's identity beside them and the host's own attributes stay. */
void testFactoryReset(const Fixture &fixture, const fs::path &directory)
{
	const auto folders = newFolders(directory);
	const android::Storage storage{fixture.release, folders};
	const auto identity = android::identityFile(folders.data);
	writeText(identity, "identity");
	fs::create_directories(folders.data / "system" / "users");
	writeText(folders.data / "system" / "users" / "0.xml", "users");
	fs::create_symlink("system", folders.data / "link");
	fs::create_symlink(identity, folders.data / "outside");
	fs::create_directories(folders.metadata / "vold" / "metadata_encryption");
	writeText(folders.metadata / "apex", "apex");
	for (const auto &folder : {folders.data, folders.metadata}) {
		require(setxattr(folder.c_str(), "com.kernarium.guest.stat", "s", 1, 0,
				 XATTR_NOFOLLOW) == 0);
		require(setxattr(folder.c_str(), "user.kept", "k", 1, 0, XATTR_NOFOLLOW) == 0);
	}
	const auto misc = android::miscFile(folders);
	require(setxattr(misc.c_str(), "com.kernarium.guest.x.security.selinux", "l", 1,
			 0, XATTR_NOFOLLOW) == 0);
	writeAt(misc, 4096, bytesOf("past-the-message"));
	requestCommand(folders, "boot-recovery",
		       "recovery\n--wipe_data\n--reason=test\n");

	require(storage.takeBootloaderRequest() == android::BootloaderAction::wiped);
	require(fs::is_directory(folders.data) && fs::is_empty(folders.data));
	require(entryCount(folders.metadata) == 1 && fs::is_regular_file(misc));
	for (const auto &folder : {folders.data, folders.metadata}) {
		require(getxattr(folder.c_str(), "com.kernarium.guest.stat", nullptr, 0, 0,
				 XATTR_NOFOLLOW) < 0);
		require(getxattr(folder.c_str(), "user.kept", nullptr, 0, 0,
				 XATTR_NOFOLLOW) == 1);
	}
	require(readText(identity) == "identity", "the wipe reached outside the folder");
	require(messageCleared(folders));
	require(readRange(misc, 4096, 16) == bytesOf("past-the-message"));
	require(fs::file_size(misc) == android::miscFileBytes);
	require(storage.takeBootloaderRequest() == android::BootloaderAction::none);
	(void)storage.selectBoot();
}

/* A launcher that erases the instance itself is left Android's factory reset:
 * the request and the data stay, at every look, until the instance is erased,
 * which the rescue prompt's erase does as well. */
void testFactoryResetLeft(const Fixture &fixture, const fs::path &directory)
{
	using android::BootloaderAction;
	using android::FactoryReset;
	const auto folders = newFolders(directory);
	const android::Storage storage{fixture.release, folders};
	writeText(folders.data / "kept", "kept");
	writeText(folders.metadata / "kept", "kept");
	requestCommand(folders, "boot-recovery",
		       "recovery\n--wipe_data\n--reason=test\n");
	const auto requested = miscBytes(folders);

	require(storage.takeBootloaderRequest(FactoryReset::leave) ==
		BootloaderAction::factoryReset);
	require(storage.takeBootloaderRequest(FactoryReset::leave) ==
		BootloaderAction::factoryReset);
	require(miscBytes(folders) == requested, "the reset did not stay for the caller");
	require(readText(folders.data / "kept") == "kept", "the data was erased");
	require(readText(folders.metadata / "kept") == "kept");

	android::answerRescuePrompt(folders, android::RescueAnswer::erase);
	require(fs::is_empty(folders.data) && entryCount(folders.metadata) == 1);
	require(messageCleared(folders));
	require(storage.takeBootloaderRequest(FactoryReset::leave) ==
		BootloaderAction::none);

	/* Every other request is acted on as an erasing launcher does. */
	requestCommand(folders, "bootonce-bootloader", "");
	require(storage.takeBootloaderRequest(FactoryReset::leave) ==
		BootloaderAction::bootloaderCleared);
	requestCommand(folders, "boot-recovery",
		       "recovery\n--prompt_and_wipe_data\n");
	require(storage.takeBootloaderRequest(FactoryReset::leave) ==
		BootloaderAction::rescuePrompt);
	requireThrows([&] {
		(void)android::takeBootloaderRequest(folders,
						     static_cast<FactoryReset>(7));
	});
}

/* RescueParty's request stops the boot until it is answered: trying again
 * clears it and keeps the data, erasing is the factory reset. */
void testRescuePrompt(const Fixture &fixture, const fs::path &directory)
{
	const auto folders = newFolders(directory);
	const android::Storage storage{fixture.release, folders};
	const std::string prompt{"recovery\n--prompt_and_wipe_data\n--reason=test\n"};
	writeText(folders.data / "kept", "kept");

	requestCommand(folders, "boot-recovery", prompt);
	const auto requested = miscBytes(folders);
	require(storage.takeBootloaderRequest() == android::BootloaderAction::rescuePrompt);
	require(storage.takeBootloaderRequest() == android::BootloaderAction::rescuePrompt);
	require(miscBytes(folders) == requested, "the request did not stay for the answer");
	require(fs::exists(folders.data / "kept"));

	android::answerRescuePrompt(folders, android::RescueAnswer::tryAgain);
	require(messageCleared(folders));
	require(readText(folders.data / "kept") == "kept");
	require(storage.takeBootloaderRequest() == android::BootloaderAction::none);

	requestCommand(folders, "boot-recovery", prompt);
	writeText(folders.metadata / "gone", "gone");
	android::answerRescuePrompt(folders, android::RescueAnswer::erase);
	require(fs::is_empty(folders.data) && entryCount(folders.metadata) == 1);
	require(messageCleared(folders));
	require(storage.takeBootloaderRequest() == android::BootloaderAction::none);

	/* An answer needs the folders, makes a missing misc again, and is one of
	 * the two. */
	fs::remove(android::miscFile(folders));
	android::answerRescuePrompt(folders, android::RescueAnswer::tryAgain);
	require(fs::file_size(android::miscFile(folders)) == android::miscFileBytes);
	requireThrows([&] {
		android::answerRescuePrompt(folders, static_cast<android::RescueAnswer>(7));
	});
	requireThrows([&] {
		android::answerRescuePrompt({directory / "none", directory / "nometa"},
					    android::RescueAnswer::erase);
	});
}

/* Runs `body` on a thread of its own and fails, instead of hanging, when it
 * has not returned within `limit`. */
template <typename Body>
void requireReturns(std::chrono::seconds limit, const char *what, Body body)
{
	auto finished = std::make_shared<std::promise<void>>();
	auto done = finished->get_future();
	std::thread([finished, &body] {
		body();
		finished->set_value();
	}).detach();
	require(done.wait_for(limit) == std::future_status::ready, what);
}

/* The release's own root image (the Magisk-patched copy of init_boot, beside
 * the system disk) replaces the ramdisk on every boot and restart when the
 * guest is asked for root. Only its ramdisk is used, and anything malformed,
 * absent or linked is refused. */
void testRootBootImage(const Fixture &fixture, const fs::path &directory)
{
	const auto &layout = fixture.layout;
	const auto folders = newFolders(directory);
	const auto &initBoot = layout.systemPartition("init_boot");
	const auto release = copyRelease(fixture, directory, "root-release");
	const android::Storage storage{release, folders};
	const auto system = (release / android::releaseSystemDisk).string();
	const auto image = release / android::releaseRootBootImage;

	/* A release with no root image boots as before and refuses the option. */
	require(!storage.carriesRoot());
	require(storage.selectBoot().ramdiskFile.empty());
	requireThrows([&] { (void)storage.selectBoot(android::RootMode::on); });
	requireThrows([&] {
		(void)storage.selectBoot(static_cast<android::RootMode>(7));
	});

	/* The release's init_boot as the root image, its ramdisk made a newc
	 * archive by its first bytes. */
	fs::create_directory(release / "root");
	{
		const auto whole = readRange(release / android::releaseSystemDisk,
					     initBoot.offset, initBoot.imageBytes);
		std::FILE *file = std::fopen(image.c_str(), "wb");
		require(file != nullptr);
		require(std::fwrite(whole.data(), 1, whole.size(), file) == whole.size());
		require(std::fclose(file) == 0);
	}
	writeAt(image, pageSize, bytesOf("070701"));
	require(storage.carriesRoot());

	const auto taken = storage.selectBoot(android::RootMode::on);
	require(taken.kind() == android::RamdiskKind::root);
	require(taken.ramdiskFile == image);
	require(taken.ramdisk.offset == pageSize);
	require(taken.ramdisk.size == normalRamdiskSize);
	require((storage.launchArguments(taken) == std::vector<std::string>{
		"ubd0r=" + system,
		"image_window=" +
			std::to_string((fs::file_size(system) + (4U << 20U) - 1U) /
				       (4U << 20U) * (4U << 20U)) + "," + system,
		"--host-directory=hostmeta=" + folders.metadata.string(),
		"--host-directory=hostdata=" + folders.data.string(),
		"initrd=" + image.string(),
		"initrd_offset=" + std::to_string(pageSize),
		"initrd_size=" + std::to_string(normalRamdiskSize),
		"root=/dev/ram0",
		"rootfstype=ramfs"}));
	/* Without the option the system disk's own ramdisk is still the one. */
	const auto stock = storage.selectBoot();
	require(stock.kind() == android::RamdiskKind::stock);
	require(stock.ramdiskFile.empty());
	require(stock.ramdisk.offset == initBoot.offset + pageSize);
	require(storage.launchArguments(stock)[4] == "initrd=" + system);

	const auto refuse = [&] {
		requireThrows([&] { (void)storage.selectBoot(android::RootMode::on); });
		/* The stock boot never reads the root image. */
		require(storage.selectBoot().ramdiskFile.empty());
	};
	/* An image that is not a regular file the release carries. */
	const auto original = release / "root" / "original.img";
	fs::rename(image, original);
	refuse();
	fs::create_symlink(original, image);
	require(!storage.carriesRoot());
	refuse();
	fs::remove(image);
	fs::create_directory(image);
	require(!storage.carriesRoot());
	refuse();
	fs::remove(image);
	/* A pipe with no writer is refused too, and opening it does not wait for
	 * one: the check of the type runs on the descriptor, after the open. */
	require(mkfifo(image.c_str(), 0600) == 0);
	requireReturns(std::chrono::seconds(10),
		"opening a pipe at the root image's name did not return", [&] {
			require(!storage.carriesRoot());
			refuse();
		});
	fs::remove(image);
	fs::rename(original, image);
	/* `root/` itself is a real directory, never a link to one, whatever the
	 * image inside is; and a file in its place is no directory. */
	const auto elsewhere = release / "elsewhere";
	fs::rename(release / "root", elsewhere);
	fs::create_directory_symlink(elsewhere, release / "root");
	require(!storage.carriesRoot());
	refuse();
	fs::remove(release / "root");
	{
		std::FILE *file = std::fopen((release / "root").c_str(), "wb");
		require(file != nullptr);
		require(std::fclose(file) == 0);
	}
	require(!storage.carriesRoot());
	refuse();
	fs::remove(release / "root");
	fs::rename(elsewhere, release / "root");
	require(storage.carriesRoot());

	/* The header: magic, kernel size, header size, version, reserved words
	 * and the signature size, as the release's own partitions are checked. */
	const auto mutate = [&](std::uint64_t offset, const char *replacement,
				std::size_t length) {
		fs::copy_file(image, original, fs::copy_options::overwrite_existing);
		writeAt(image, offset, bytesOf(std::string(replacement, length)));
		refuse();
		fs::rename(original, image);
	};
	mutate(0, "ANDROID?", 8);
	mutate(8, "\x01", 1);	 /* a kernel the host never starts */
	mutate(20, "\x00", 1);	 /* header size */
	mutate(40, "\x03", 1);	 /* header version 3 */
	mutate(24, "\x01", 1);	 /* reserved */
	mutate(1580, "\x01", 1); /* boot signature size */
	/* A ramdisk that is empty or does not fit the file. */
	mutate(12, "\x00\x00\x00\x00", 4);
	mutate(12, "\xff\xff\xff\x7f", 4);
	mutate(12, "\x01\x20\x00\x00", 4); /* one byte past the file */
	/* A ramdisk in no format the kernel unpacks. */
	mutate(pageSize, "junk", 4);
	/* The magic is the ramdisk's own, not the file's padding after it: a
	 * ramdisk of one byte followed by padding that completes gzip's. */
	fs::copy_file(image, original, fs::copy_options::overwrite_existing);
	writeAt(image, 12, bytesOf(std::string("\x01\x00\x00\x00", 4)));
	writeAt(image, pageSize, bytesOf(std::string("\x1f\x8b", 2)));
	refuse();
	fs::rename(original, image);
	/* Every format the kernel unpacks is taken. */
	using namespace std::string_view_literals;
	for (const auto magic : {"\x1f\x8b"sv, "BZh"sv, "\xfd" "7zXZ\x00"sv,
				 "\x5d\x00\x00"sv, "\x89LZO"sv, "\x02\x21\x4c\030"sv,
				 "\x28\xb5\x2f\xfd"sv, "070702"sv}) {
		fs::copy_file(image, original, fs::copy_options::overwrite_existing);
		writeAt(image, pageSize, bytesOf(magic));
		(void)storage.selectBoot(android::RootMode::on);
		fs::rename(original, image);
	}
	/* A file with no ramdisk page. */
	fs::copy_file(image, original, fs::copy_options::overwrite_existing);
	fs::resize_file(image, pageSize);
	refuse();
	fs::rename(original, image);
	/* The size bound, on the valid image grown past it: its header, ramdisk
	 * and format stay as they were, so only the bound can refuse it. 256 MiB
	 * is the most taken. */
	fs::copy_file(image, original, fs::copy_options::overwrite_existing);
	fs::resize_file(image, 256U * mebibyte);
	(void)storage.selectBoot(android::RootMode::on);
	fs::resize_file(image, 256U * mebibyte + 1U);
	refuse();
	fs::rename(original, image);
	(void)storage.selectBoot(android::RootMode::on);

	/* A misc file that is not one stops a rooted boot as it stops any other. */
	const auto misc = android::miscFile(folders);
	fs::resize_file(misc, android::miscFileBytes - 1U);
	requireThrows([&] { (void)storage.selectBoot(android::RootMode::on); });
	fs::resize_file(misc, android::miscFileBytes);
	(void)storage.selectBoot(android::RootMode::on);
	fs::remove_all(release);
}

/* The guest has exactly the one disk and the two folders: no argument asks for
 * another disk, a share of the folders or another fstab, and storage that is
 * not what the layout and the folders' rules say is not attached. */
void testStorageIsExact(const Fixture &fixture, const fs::path &directory)
{
	const auto folders = newFolders(directory);

	for (const char *argument : {"ubd1=/tmp/other.img", "ubd0=/tmp/other.img",
				     "ubda=/tmp/other.img", "ubd1r=/tmp/other.img", "ubd",
				     "initrd=/tmp/other.img", "initrd_offset=0",
				     "root=/dev/ubda", "rootfstype=erofs",
				     "androidboot.boot_devices=uml-blkdev.0,uml-blkdev.1",
				     "androidboot.boot_devices=uml-blkdev.0",
				     "androidboot.fstab_suffix=uml_hostdata",
				     "--host-directory=hostdata=/tmp/data",
				     "--host-directory=hostmeta=/tmp/metadata",
				     "--host-directory=media=/tmp/media",
				     "--host-directory-read-only=hostdata=/tmp/data",
				     "androidboot.kernarium.host_media=1"})
		requireThrows([&] {
			const std::vector<std::string> arguments{"mem=4G", argument};
			android::rejectStorageArguments(arguments);
		});
	android::rejectStorageArguments(std::vector<std::string>{
		"mem=4G", "ncpus=10", "console=ttyS0", "androidboot.hardware=kernarium",
		"--host-directory=test=/tmp/test"});
	android::rejectStorageArguments({});

	/* The release's own command line may not attach a disk or say that a
	 * shared storage folder is attached either, and must name the one disk
	 * it expects. It keeps its own fstab. */
	constexpr std::array<std::string_view, 1> launcherPrefixes{
		"androidboot.kernarium.adb_auth="};
	const auto arguments = android::readKernelCommandLine(
		fixture.release / android::releaseCommandLine, launcherPrefixes);
	require(std::find(arguments.begin(), arguments.end(),
			  std::string{android::bootDevicesArgument}) != arguments.end());
	const auto path = directory / "command-line.txt";
	const std::string good = "quiet androidboot.boot_devices=uml-blkdev.0\n";
	writeText(path, good);
	require(android::readKernelCommandLine(path, launcherPrefixes).size() == 2);
	writeText(path, "androidboot.fstab_suffix=uml " + good);
	require(android::readKernelCommandLine(path, launcherPrefixes).size() == 3);
	for (const std::string &bad : std::vector<std::string>{
	      "quiet\n",
	      "quiet androidboot.boot_devices=uml-blkdev.0,uml-blkdev.1\n",
	      "quiet androidboot.boot_devices=uml-blkdev.1\n",
	      "quiet androidboot.boot_devices=uml-blkdev.0 "
	      "androidboot.boot_devices=uml-blkdev.0\n",
	      good + "ubd1=/tmp/other.img\n", good + "initrd=/tmp/other\n",
	      good + "root=/dev/ubda\n", good + "rootfstype=erofs\n",
	      good + "androidboot.kernarium.host_media=1\n",
	      good + "androidboot.kernarium.adb_auth=0\n"}) {
		writeText(path, bad);
		requireThrows([&] {
			(void)android::readKernelCommandLine(path, launcherPrefixes);
		});
	}

	/* The folders must be two real folders apart, with their misc file, and
	 * the release a release root. */
	requireThrows([&] {
		(void)android::Storage{fixture.release, {folders.data, folders.data}};
	});
	requireThrows([&] {
		(void)android::Storage{fixture.release,
				       {folders.data, directory / "missing"}};
	});
	requireThrows([&] {
		(void)android::Storage{fixture.release, {"data", folders.metadata}};
	});
	requireThrows([&] {
		(void)android::Storage{fixture.release,
				       {fixture.release / android::releaseSystemDisk,
					folders.metadata}};
	});
	requireThrows([&] { (void)android::Storage{"release", folders}; });
	requireThrows([&] { (void)android::Storage{directory / "missing", folders}; });
	fs::remove(android::miscFile(folders));
	requireThrows([&] { (void)android::Storage{fixture.release, folders}; });
	(void)android::prepareFolders(folders);
	/* A folder path a UBD argument could not carry is no problem: it is
	 * shared, not named on the kernel command line. */
	const android::InstanceFolders spaced{directory / "a, b:c data",
					      directory / "a, b:c metadata"};
	(void)android::prepareFolders(spaced);
	(void)android::Storage{fixture.release, spaced};
	(void)android::Storage{fixture.release, folders};
}

/* The standalone launcher gives every guest a density: the EDID's, or the one
 * SurfaceFlinger falls back to. A release cannot set it. */
void testLcdDensity(const fs::path &directory)
{
	require(android::lcdDensityArgument(0) == "androidboot.lcd_density=213");
	require(android::lcdDensityArgument(320) == "androidboot.lcd_density=320");
	require(android::lcdDensityArgument(android::defaultLcdDensity) ==
		"androidboot.lcd_density=213");

	require(android::parseDotsPerInch("160") == 160U);
	for (const std::string_view bad : {"", "0", "-1", "12x", " 5", "5 ",
					   "4294967296", "dpi"})
		requireThrows([&] { (void)android::parseDotsPerInch(bad); });

	constexpr std::array<std::string_view, 2> launcherPrefixes{
		"androidboot.kernarium.adb_auth=", android::lcdDensityPrefix};
	const auto path = directory / "density-command-line.txt";
	const std::string devices = " androidboot.boot_devices=uml-blkdev.0\n";
	writeText(path, "quiet androidboot.lcd_density=240" + devices);
	requireThrows([&] { (void)android::readKernelCommandLine(path, launcherPrefixes); });
	/* A key that only begins like the prefix's is another key. */
	for (const char *other :
	     {"androidboot.lcd_densityx=240", "androidboot.lcd_densit=240",
	      "androidboot.hardware=kernarium"}) {
		writeText(path, std::string{"quiet "} + other + devices);
		require(android::readKernelCommandLine(path, launcherPrefixes) ==
			std::vector<std::string>{"quiet", other,
						 std::string{android::bootDevicesArgument}});
	}
	/* A launcher argument that carries the key, bare or not. */
	for (const char *carried :
	     {"androidboot.lcd_density", "quiet androidboot.lcd_density",
	      "'androidboot.lcd_density'", "androidboot.lcd_density=240"})
		require(android::carriesPrefix(carried, android::lcdDensityPrefix));
	for (const char *other : {"", "androidboot.lcd_densityx",
				  "androidboot.lcd_densit", "--gpu-dpi=240"})
		require(!android::carriesPrefix(other, android::lcdDensityPrefix));
}

/* A safe start is the run's first boot alone and never recovery's: Android's own
 * Restart leaves safe mode as it does on a phone. A release cannot set it. */
void testSafeModeArgument(const fs::path &directory)
{
	const std::string argument{"androidboot.kernarium.safe_mode=1"};
	require(argument == std::string{android::safeModePrefix} + "1");
	require(android::safeModeArgument(true, 0U, false) == argument);
	/* Nothing asked, nothing carried. */
	require(android::safeModeArgument(false, 0U, false).empty());
	/* A restart, and any boot after the first, boots as usual. */
	for (const unsigned later : {1U, 2U, 7U})
		require(android::safeModeArgument(true, later, false).empty());
	/* Recovery has its own ramdisk and no Magisk. */
	require(android::safeModeArgument(true, 0U, true).empty());

	constexpr std::array<std::string_view, 2> launcherPrefixes{
		"androidboot.kernarium.adb_auth=", android::safeModePrefix};
	const auto path = directory / "safe-mode-command-line.txt";
	const std::string devices = " androidboot.boot_devices=uml-blkdev.0\n";
	for (const char *bad : {"androidboot.kernarium.safe_mode=1",
				"androidboot.kernarium.safe_mode=0",
				"\"androidboot.kernarium.safe_mode=1\""}) {
		writeText(path, std::string{"quiet "} + bad + devices);
		requireThrows([&] {
			(void)android::readKernelCommandLine(path, launcherPrefixes);
		});
	}
	writeText(path, "quiet androidboot.hardware=kernarium" + devices);
	require(android::readKernelCommandLine(path, launcherPrefixes) ==
		std::vector<std::string>{"quiet", "androidboot.hardware=kernarium",
					 std::string{android::bootDevicesArgument}});
}

/* The display cutout is the host's to state at boot: a release cannot set it,
 * nor any other key a launcher sets, bare or quoted. */
void testDisplayCutoutArgument(const fs::path &directory)
{
	constexpr std::array<std::string_view, 2> launcherPrefixes{
		"androidboot.kernarium.adb_auth=", android::displayCutoutPrefix};
	const auto path = directory / "display-cutout-command-line.txt";
	const std::string devices = " androidboot.boot_devices=uml-blkdev.0\n";
	for (const char *bad :
	     {"androidboot.kernarium.display_cutout=10x10/C1,1,1,1",
	      "\"androidboot.kernarium.display_cutout=10x10/C1,1,1,1\"",
	      /* The bare key is an empty property in Android's init, and the
	       * first word of a key wins: it would shadow the launcher's. */
	      "androidboot.kernarium.display_cutout",
	      "\"androidboot.kernarium.display_cutout\"",
	      "androidboot.kernarium.display_cutout="}) {
		writeText(path, std::string{"quiet "} + bad + devices);
		requireThrows([&] {
			(void)android::readKernelCommandLine(path, launcherPrefixes);
		});
	}
	/* A NUL ends a word for the kernel and for what reads it afterwards, so a
	 * release's file carries none: the bare key would pass as a longer word. */
	for (const std::string_view bad :
	     {std::string_view{"androidboot.kernarium.display_cutout\0x", 38},
	      std::string_view{"androidboot.kernarium.display_cutout\0=1", 39},
	      std::string_view{"\0androidboot.kernarium.adb_auth", 31}}) {
		writeText(path, std::string{"quiet "} + std::string{bad} + devices);
		requireThrows([&] {
			(void)android::readKernelCommandLine(path, launcherPrefixes);
		});
	}
	writeText(path, "quiet androidboot.hardware=kernarium" + devices);
	require(android::readKernelCommandLine(path, launcherPrefixes) ==
		std::vector<std::string>{"quiet", "androidboot.hardware=kernarium",
					 std::string{android::bootDevicesArgument}});

	/* The display cutout is the launch's alone, in the value's alphabet. */
	constexpr std::array<std::string_view, 1> cutoutPrefixes{
		android::displayCutoutPrefix};
	writeText(path, "quiet androidboot.kernarium.display_cutout=10x10/C1,1,1,1" + devices);
	requireThrows([&] { (void)android::readKernelCommandLine(path, cutoutPrefixes); });
	require(android::validDisplayCutoutValue(
		"1206x2622/T460,0,746,186/B0,2520,1206,2622/H461,42,745,152,55/C186,186,186,186;10x20"));
	for (const std::string_view bad :
	     {"", "1206x2622 quiet", "1206x2622/T=1", "1206x2622\n", "10x10/Z1",
	      "10x10/c1,1,1,1"})
		require(!android::validDisplayCutoutValue(bad));
	require(!android::validDisplayCutoutValue(
		std::string(android::maximumDisplayCutoutLength + 1, '1')));
	require(android::validDisplayCutoutValue(
		std::string(android::maximumDisplayCutoutLength, '1')));

	/* A launch whose guest GPU has no Vulkan sets hwui's pipeline in place
	 * of the release's, which it drops rather than refuses. */
	constexpr std::array<std::string_view, 1> withoutVulkan{
		android::hwuiRendererPrefix};
	writeText(path, "quiet androidboot.hardware.guest_hwui_renderer=skiavk" + devices);
	require(android::readKernelCommandLine(path, launcherPrefixes, withoutVulkan) ==
		std::vector<std::string>{"quiet", std::string{android::bootDevicesArgument}});
	require(android::glesHwuiRendererArgument.starts_with(android::hwuiRendererPrefix));
}

/* Every launcher gives the guest a timeout multiplier from its vCPU count.
 * A release cannot set it, apart from the `=5` that the releases published
 * before the launchers set it carry, which a launcher that sets the value
 * drops. */
void testHwTimeoutMultiplier(const fs::path &directory)
{
	for (const unsigned vcpus : {0U, 1U, 2U, 4U, 5U})
		require(android::hwTimeoutMultiplier(vcpus) == 5U);
	for (const unsigned vcpus : {6U, 7U, 8U, 10U, 64U})
		require(android::hwTimeoutMultiplier(vcpus) == 3U);

	/* A preset loops_per_jiffy, so the kernel skips its delay calibration. */
	require(android::presetLoopsPerJiffyArgument == "lpj=67108864");
	require(android::hwTimeoutMultiplierArgument(8) ==
		"androidboot.hw_timeout_multiplier=3");
	require(android::hwTimeoutMultiplierArgument(4) ==
		"androidboot.hw_timeout_multiplier=5");
	require(android::legacyHwTimeoutMultiplierArgument ==
		std::string{android::hwTimeoutMultiplierPrefix} + "5");

	const std::string devices{android::bootDevicesArgument};
	const auto path = directory / "multiplier-command-line.txt";
	constexpr std::array<std::string_view, 2> setsMultiplier{
		"androidboot.kernarium.adb_auth=",
		android::hwTimeoutMultiplierPrefix};
	constexpr std::array<std::string_view, 1> leavesMultiplier{
		"androidboot.kernarium.adb_auth="};

	/* The launcher that sets the multiplier drops the legacy argument and
	 * keeps the others in order. */
	writeText(path, "quiet androidboot.hw_timeout_multiplier=5 " + devices +
			" console=ttyS0\n");
	require(android::readKernelCommandLine(path, setsMultiplier) ==
		std::vector<std::string>{"quiet", devices, "console=ttyS0"});
	/* A release without the argument reads the same. */
	writeText(path, "quiet " + devices + "\n");
	require(android::readKernelCommandLine(path, setsMultiplier) ==
		std::vector<std::string>{"quiet", devices});
	/* Any other multiplier is refused. */
	for (const char *bad : {"androidboot.hw_timeout_multiplier=3",
				"androidboot.hw_timeout_multiplier=50",
				"androidboot.hw_timeout_multiplier=05",
				"androidboot.hw_timeout_multiplier=",
				"androidboot.hw_timeout_multiplier=5x"}) {
		writeText(path, std::string{"quiet "} + bad + " " + devices + "\n");
		requireThrows([&] {
			(void)android::readKernelCommandLine(path, setsMultiplier);
		});
		/* A launcher that does not set it passes the argument through. */
		const auto arguments =
			android::readKernelCommandLine(path, leavesMultiplier);
		require(std::find(arguments.begin(), arguments.end(),
				  std::string{bad}) != arguments.end());
	}
	writeText(path, "quiet androidboot.hw_timeout_multiplier=5 " + devices + "\n");
	require(android::readKernelCommandLine(path, leavesMultiplier) ==
		std::vector<std::string>{
			"quiet", "androidboot.hw_timeout_multiplier=5", devices});
	/* Dropping the argument leaves the rest of the checks in force. */
	writeText(path, "quiet androidboot.hw_timeout_multiplier=5\n");
	requireThrows([&] {
		(void)android::readKernelCommandLine(path, setsMultiplier);
	});
	writeText(path, "androidboot.hw_timeout_multiplier=5\n");
	requireThrows([&] {
		(void)android::readKernelCommandLine(path, setsMultiplier);
	});
}

/* A launcher that has the installation's serial number sets it itself, and the
 * release's own `umlandroid17` that every release published before then
 * carries is dropped for it. Any other serial in a release is refused by such
 * a launcher; a launcher with no serial of its own passes the release's
 * command line through as it is. */
void testSerialNumber(const fs::path &directory)
{
	require(android::serialPrefix == "androidboot.serialno=");
	require(android::serialArgument("0123456789abcdef") ==
		"androidboot.serialno=0123456789abcdef");
	require(android::legacySerialArgument ==
		std::string{android::serialPrefix} + "umlandroid17");

	const std::string devices{android::bootDevicesArgument};
	const auto path = directory / "serial-command-line.txt";
	constexpr std::array<std::string_view, 2> setsSerial{
		"androidboot.kernarium.adb_auth=", android::serialPrefix};
	constexpr std::array<std::string_view, 1> leavesSerial{
		"androidboot.kernarium.adb_auth="};

	/* The legacy argument is dropped, in whatever place it stands, and the
	 * others keep their order. */
	writeText(path, "quiet androidboot.serialno=umlandroid17 " + devices +
			" console=ttyS0\n");
	require(android::readKernelCommandLine(path, setsSerial) ==
		std::vector<std::string>{"quiet", devices, "console=ttyS0"});
	writeText(path, "androidboot.serialno=umlandroid17 quiet " + devices + "\n");
	require(android::readKernelCommandLine(path, setsSerial) ==
		std::vector<std::string>{"quiet", devices});
	/* A release without it reads the same. */
	writeText(path, "quiet " + devices + "\n");
	require(android::readKernelCommandLine(path, setsSerial) ==
		std::vector<std::string>{"quiet", devices});
	/* Any other serial is refused: the launcher fixes it. */
	for (const char *bad : {"androidboot.serialno=0123456789abcdef",
				"androidboot.serialno=umlandroid18",
				"androidboot.serialno=umlandroid17x",
				"androidboot.serialno=",
				"androidboot.serialno=UMLANDROID17"}) {
		writeText(path, std::string{"quiet "} + bad + " " + devices + "\n");
		requireThrows([&] {
			(void)android::readKernelCommandLine(path, setsSerial);
		});
		/* A launcher with no serial of its own passes it through. */
		const auto arguments =
			android::readKernelCommandLine(path, leavesSerial);
		require(std::find(arguments.begin(), arguments.end(),
				  std::string{bad}) != arguments.end());
	}
	/* The release's command line is read as it is when the launcher has no
	 * serial: the legacy argument stays and boots the guest as before. */
	writeText(path, "quiet androidboot.serialno=umlandroid17 " + devices + "\n");
	require(android::readKernelCommandLine(path, leavesSerial) ==
		std::vector<std::string>{"quiet", "androidboot.serialno=umlandroid17",
					 devices});
	/* Dropping the argument leaves the rest of the checks in force. */
	writeText(path, "quiet androidboot.serialno=umlandroid17\n");
	requireThrows([&] {
		(void)android::readKernelCommandLine(path, setsSerial);
	});
	/* Android's reader removes quotes before it looks at an argument, so a
	 * quoted word sets a serial number like the plain one: the quoted legacy
	 * word is dropped and any other quoted serial is refused, whatever the
	 * quotes surround, and the guest gets exactly one serial. */
	for (const char *quotedLegacy :
	     {"\"androidboot.serialno=umlandroid17\"",
	      "androidboot.serialno=\"umlandroid17\"",
	      "'androidboot.serialno=umlandroid17'",
	      "androidboot.ser\"ial\"no=umlandroid17"}) {
		writeText(path, std::string{"quiet "} + quotedLegacy + " " + devices + "\n");
		require(android::readKernelCommandLine(path, setsSerial) ==
				std::vector<std::string>{"quiet", devices},
			std::string{"a quoted legacy serial stays: "} + quotedLegacy);
	}
	for (const char *quotedOther :
	     {"\"androidboot.serialno=0123456789abcdef\"",
	      "androidboot.serialno=\"0123456789abcdef\"",
	      "'androidboot.serialno=umlandroid18'",
	      "\"androidboot.serialno=umlandroid17x\""}) {
		writeText(path, std::string{"quiet "} + quotedOther + " " + devices + "\n");
		requireThrows([&] {
			(void)android::readKernelCommandLine(path, setsSerial);
		});
	}
	/* A quoted group that holds a serial spans words: refused (see
	 * testQuotedGroups). */
	writeText(path, "\"quiet androidboot.serialno=0123456789abcdef\" " + devices + "\n");
	requireThrows([&] {
		(void)android::readKernelCommandLine(path, setsSerial);
	});
	/* A launcher with no serial of its own leaves quoted words as they are. */
	writeText(path, "\"androidboot.serialno=umlandroid17\" " + devices + "\n");
	require(android::readKernelCommandLine(path, leavesSerial) ==
		std::vector<std::string>{"\"androidboot.serialno=umlandroid17\"", devices});

	/* The words of a launcher argument, quotes removed. */
	require(android::withoutQuotes("a\"b'c") == "abc");
	require(android::carriesPrefix("androidboot.serialno=x", android::serialPrefix));
	require(android::carriesPrefix("quiet androidboot.serialno=x", android::serialPrefix));
	require(android::carriesPrefix("\"androidboot.serialno=x\"", android::serialPrefix));
	require(android::carriesPrefix("a\tb\n'androidboot.serialno=x'", android::serialPrefix));
	require(android::carriesPrefix("androidboot.ser\"ialno=x", android::serialPrefix));
	require(!android::carriesPrefix("", android::serialPrefix));
	require(!android::carriesPrefix("quiet", android::serialPrefix));
	require(!android::carriesPrefix("--android-serialno=ABCDEF", android::serialPrefix));
	require(!android::carriesPrefix("xandroidboot.serialno=x", android::serialPrefix));
	require(!android::carriesPrefix("androidboot.serialnumber=x", android::serialPrefix));
	/* The bare key is the prefix's key with no value: one the launcher sets too. */
	require(android::carriesPrefix("androidboot.serialno", android::serialPrefix));
	require(android::carriesPrefix("quiet 'androidboot.serialno'", android::serialPrefix));

	/* The launchers' own multiplier rule is unaffected. */
	writeText(path, "androidboot.serialno=umlandroid17 "
			"androidboot.hw_timeout_multiplier=5 " + devices + "\n");
	constexpr std::array<std::string_view, 2> setsBoth{
		android::serialPrefix, android::hwTimeoutMultiplierPrefix};
	require(android::readKernelCommandLine(path, setsBoth) ==
		std::vector<std::string>{devices});
}

/* The loop of the pinned Android fs_mgr_boot_config.cpp
 * ImportKernelCmdlineFromString: a word ends at a space outside a `"` group, and
 * the quote characters are removed from it. */
std::map<std::string, std::string> importedProperties(const std::string &line)
{
	std::map<std::string, std::string> properties;
	std::size_t base = 0;
	while (true) {
		auto found = base;
		while ((found = line.find_first_of(" \"", found)) !=
			       std::string::npos &&
		       line[found] == '"') {
			if ((found = line.find('"', found + 1)) ==
			    std::string::npos)
				break;
			++found;
		}
		std::string piece = line.substr(base, found - base);
		piece.erase(std::remove(piece.begin(), piece.end(), '"'),
			    piece.end());
		const auto equals = piece.find('=');
		if (equals != std::string::npos)
			properties.emplace(piece.substr(0, equals),
					   piece.substr(equals + 1));
		if (found == std::string::npos)
			break;
		base = found + 1;
	}
	return properties;
}

/* The release's arguments as the launcher joins them with its own. */
std::map<std::string, std::string> importedAfterLauncher(
	const std::vector<std::string> &release)
{
	std::string line;
	for (const auto &argument : release)
		line += argument + ' ';
	line += android::lcdDensityArgument(240) + ' ' +
		android::hwTimeoutMultiplierArgument(8) + ' ' +
		android::serialArgument("0123456789abcdef");
	return importedProperties(line);
}

/* A quoted group of a release's command line is one argument to Android and
 * several words to the reader that drops the legacy serial and multiplier, and
 * the launcher's own arguments come after the release's: a group that spans
 * words, or a quote that never closes, is refused before anything is dropped,
 * and what is accepted reaches Android as the launcher wrote it. */
void testQuotedGroups(const fs::path &directory)
{
	const std::string devices{android::bootDevicesArgument};
	const auto path = directory / "quoted-groups.txt";
	constexpr std::array<std::string_view, 3> setsAll{
		"androidboot.kernarium.adb_auth=", android::serialPrefix,
		android::hwTimeoutMultiplierPrefix};
	constexpr std::array<std::string_view, 1> leavesAll{
		"androidboot.kernarium.adb_auth="};
	const std::string legacySerial{android::legacySerialArgument};
	const std::string legacyMultiplier{
		android::legacyHwTimeoutMultiplierArgument};

	for (const std::string &group : std::vector<std::string>{
		     "\"quiet " + legacySerial + "\"",
		     "\"" + legacySerial + " quiet\"",
		     "\"quiet " + legacyMultiplier + "\"",
		     "\"" + legacyMultiplier + " quiet\"",
		     "quiet \"" + legacySerial + " extra\"",
		     "androidboot.x=\"a b\"",
		     "\"quiet\tconsole=ttyS0\"",
		     "\"quiet\nconsole=ttyS0\"",
		     "\"quiet " + legacySerial,
		     "quiet " + legacySerial + "\"",
		     "androidboot.ser\"ialno=umlandroid17",
		     "\"a\" \"b"}) {
		writeText(path, group + " " + devices + "\n");
		/* Refused for every launcher: its own arguments follow the open quote. */
		requireThrows([&] {
			(void)android::readKernelCommandLine(path, setsAll);
		});
		requireThrows([&] {
			(void)android::readKernelCommandLine(path, leavesAll);
		});
	}

	/* The quote may be anywhere in the file, even after the arguments the
	 * launcher would have dropped, and the file need not end in a newline. */
	for (const std::string &tail : std::vector<std::string>{
		     " \"quiet\n", " \"quiet", " quiet\"", " a\"b\"c\"",
		     " androidboot.x=\"y"}) {
		writeText(path, legacySerial + " " + devices + tail);
		requireThrows([&] {
			(void)android::readKernelCommandLine(path, setsAll);
		});
	}

	/* A quote that opens and closes inside one word is a group of no words
	 * to span: the legacy arguments in it are dropped and Android reads the
	 * launcher's own as written, whatever the quotes surround. */
	for (const std::string &whole : std::vector<std::string>{
		     "\"" + legacySerial + "\"",
		     "androidboot.serialno=\"umlandroid17\"",
		     "androidboot.ser\"ial\"no=umlandroid17"}) {
		writeText(path, "quiet " + whole + " " + legacyMultiplier +
				" \"console=ttyS0\" " + devices + "\n");
		const auto arguments = android::readKernelCommandLine(path, setsAll);
		require(arguments ==
			std::vector<std::string>{"quiet", "\"console=ttyS0\"", devices});
		const auto properties = importedAfterLauncher(arguments);
		require(properties.at("androidboot.serialno") == "0123456789abcdef");
		require(properties.at("androidboot.lcd_density") == "240");
		require(properties.at("androidboot.hw_timeout_multiplier") == "3");
		require(properties.at("console") == "ttyS0");
	}
	/* A launcher that keeps the release's own multiplier passes it through
	 * whole, quotes included, and the guest gets it. */
	writeText(path, "\"" + legacyMultiplier + "\" " + devices + "\n");
	const auto kept = android::readKernelCommandLine(path, leavesAll);
	require(kept == std::vector<std::string>{"\"" + legacyMultiplier + "\"", devices});
	require(importedProperties(kept[0] + " " + kept[1]).at(
			"androidboot.hw_timeout_multiplier") == "5");
}

/* Both launchers reserve the hardware SKU that tells the guest what the host
 * has (the iOS runtime's KernariumHostFeatures.hpp, and the standalone
 * launcher, which passes a host's own argument through) and the vendor SKU
 * that names the camera layout the host composed
 * (camera/camera_layout.hpp), so a release cannot state either. The product
 * axis stays the release's. */
void testHostFeatureArguments(const fs::path &directory)
{
	constexpr std::array<std::string_view, 3> launcherPrefixes{
		"androidboot.kernarium.adb_auth=",
		"androidboot.product.hardware.sku=",
		"androidboot.product.vendor.sku="};
	const std::string devices{android::bootDevicesArgument};
	const auto path = directory / "feature-command-line.txt";
	for (const char *bad : {"androidboot.product.hardware.sku=haptics",
				"androidboot.product.hardware.sku=",
				"androidboot.product.hardware.sku=other",
				"androidboot.product.vendor.sku=camera",
				"androidboot.product.vendor.sku="}) {
		writeText(path, std::string{"quiet "} + bad + " " + devices + "\n");
		requireThrows([&] {
			(void)android::readKernelCommandLine(path, launcherPrefixes);
		});
	}
	writeText(path, "quiet androidboot.hardware.sku=camera "
			"androidboot.product.hardware.skus=1 " + devices + "\n");
	require(android::readKernelCommandLine(path, launcherPrefixes) ==
		std::vector<std::string>{"quiet", "androidboot.hardware.sku=camera",
					 "androidboot.product.hardware.skus=1", devices});
}

/* Both launchers read the release's kernel command line through one
 * tokenizer and refuse an argument that they set themselves. */
void testKernelCommandLine(const fs::path &directory)
{
	constexpr std::array<std::string_view, 1> launcherPrefixes{
		"androidboot.kernarium.adb_auth="};
	const std::string devices{android::bootDevicesArgument};
	const auto path = directory / "kernel-command-line.txt";
	writeText(path, "  console=ttyS0\tandroidboot.hardware=kernarium\n\nquiet \n" +
			devices + "\n");
	require(android::readKernelCommandLine(path, launcherPrefixes) ==
		std::vector<std::string>{"console=ttyS0", "androidboot.hardware=kernarium",
					 "quiet", devices});

	writeText(path, "quiet androidboot.kernarium.adb_auth=0 " + devices + "\n");
	requireThrows([&] { (void)android::readKernelCommandLine(path, launcherPrefixes); });
	writeText(path, " \n\t\n");
	requireThrows([&] { (void)android::readKernelCommandLine(path, launcherPrefixes); });
	const auto link = directory / "kernel-command-line-link.txt";
	writeText(path, "quiet " + devices + "\n");
	fs::create_symlink(path, link);
	requireThrows([&] { (void)android::readKernelCommandLine(link, launcherPrefixes); });
	requireThrows([&] {
		(void)android::readKernelCommandLine(directory / "missing.txt", launcherPrefixes);
	});
}

/* A disk is named in a UBD specification. */
void testUbdPath()
{
	requireThrows([] { android::validateUbdPath("", "disk"); });
	requireThrows([] { android::validateUbdPath("/a,b.img", "disk"); });
	requireThrows([] { android::validateUbdPath("/a:b.img", "disk"); });
	/* The kernel splits its command line at whitespace, byte 0xa0 included,
	 * and reads a double quote as quoting. */
	requireThrows([] { android::validateUbdPath("/My Disk.img", "disk"); });
	requireThrows([] { android::validateUbdPath("/a\tb.img", "disk"); });
	requireThrows([] { android::validateUbdPath("/a\nb.img", "disk"); });
	requireThrows([] { android::validateUbdPath("/a\"b.img", "disk"); });
	requireThrows([] { android::validateUbdPath("/\xe8\xa0\x80.img", "disk"); });
	android::validateUbdPath("/a/b.img", "disk");
	android::validateUbdPath("/a/\xe6\x97\xa5.img", "disk");
}

} // namespace

int main(int argc, char *argv[])
{
	if (argc != 2) {
		std::fprintf(stderr, "usage: %s FIXTURE_DIRECTORY\n", argv[0]);
		return 2;
	}
	const auto fixture = openFixture(argv[1]);
	/* An uncaught failure leaves the directory, which names this test. */
	const uml::testing::ScratchSubdirectory scratch{
		"uml-android-boot-tests.XXXXXX"};
	const auto &directory = scratch.path();
	const auto fresh = [&](const char *name) {
		const auto path = directory / name;
		fs::create_directory(path);
		return path;
	};

	testGuid();
	testLayoutParsing(fixture);
	testLayoutRefusals(fixture);
	testSystemDisk(fixture, fresh("system"));
	testFolders(fresh("folders"));
	testStorageBoot(fixture, fresh("boot"));
	testBootloaderMessage(fixture, fresh("message"));
	testFactoryReset(fixture, fresh("wipe"));
	testFactoryResetLeft(fixture, fresh("wipe-left"));
	testRescuePrompt(fixture, fresh("rescue"));
	testRootBootImage(fixture, fresh("root-image"));
	testStorageIsExact(fixture, fresh("exact"));
	testLcdDensity(fresh("density"));
	testSafeModeArgument(fresh("safe-mode"));
	testDisplayCutoutArgument(fresh("display-cutout"));
	testHwTimeoutMultiplier(fresh("multiplier"));
	testSerialNumber(fresh("serial"));
	testQuotedGroups(fresh("quoted-groups"));
	testHostFeatureArguments(fresh("feature-arguments"));
	testKernelCommandLine(fresh("command-line"));
	testUbdPath();
	return 0;
}
