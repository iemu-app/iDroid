// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * The host's side of an Android guest's storage, for the integration runner.
 *
 *   check RELEASE DATA METADATA   makes the instance's folders where they are
 *                                 absent (prepareFolders), as both launchers
 *                                 do, then checks the system disk and them
 *
 * It prints `system-disk=PATH`, the one disk a launcher attaches, and exits
 * with status 1 and the reason on standard error when the library refuses the
 * storage. The runner boots a guest on the disk and then asks again, so a
 * guest that disturbed the partition table is found by the library's own
 * check.
 */
#include "android_boot.hpp"

#include <exception>
#include <filesystem>
#include <iostream>
#include <string_view>

namespace {

namespace android = uml::android;

std::filesystem::path absolutePath(const char *text)
{
	return std::filesystem::absolute(std::filesystem::path(text));
}

int run(int argc, char **argv)
{
	const std::string_view command = argc > 1 ? argv[1] : "";
	if (command != "check" || argc != 5) {
		std::cerr << "usage: android_disk_tool check RELEASE DATA METADATA\n";
		return 2;
	}
	const android::InstanceFolders folders{absolutePath(argv[3]),
					       absolutePath(argv[4])};
	(void)android::prepareFolders(folders);
	const android::Storage storage(absolutePath(argv[2]), folders);
	std::cout << "system-disk=" << storage.systemDisk().string() << '\n';
	return 0;
}

} // namespace

int main(int argc, char **argv)
{
	try {
		return run(argc, argv);
	} catch (const std::exception &error) {
		std::cerr << "android_disk_tool: " << error.what() << '\n';
		return 1;
	}
}
