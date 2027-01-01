// SPDX-License-Identifier: GPL-2.0-or-later
/* The host-directory entries the guest kernel imports (uml_darwin_files.h). */
#include "host_directories.hpp"

#include "device.hpp"
#include "uml_darwin_files.h"

#include <cstring>
#include <string_view>
#include <utility>

namespace {

constexpr int linux_efault = 14;
constexpr int linux_enosys = 38;
constexpr int linux_enametoolong = 36;

template <typename Call>
[[nodiscard]] auto with_directories(Call &&call) noexcept
	-> decltype(call(std::declval<uml::files::HostDirectories &>()))
{
	auto *directories = static_cast<uml::files::HostDirectories *>(
		uml::network::resolve_host_directories());
	if (directories == nullptr)
		return -linux_enosys;
	return call(*directories);
}

/* A NUL-terminated string from the guest kernel, bounded. */
[[nodiscard]] bool view(const char *text, std::string_view &out) noexcept
{
	if (text == nullptr)
		return false;
	const std::size_t length = ::strnlen(text, DARWIN_UML_HFS_PATH_MAX);
	if (length == DARWIN_UML_HFS_PATH_MAX)
		return false;
	out = std::string_view{text, length};
	return true;
}

} // namespace

extern "C" int darwin_uml_hfs_mount(const char *tag, uint32_t *flags)
{
	std::string_view name;
	if (!view(tag, name) || flags == nullptr)
		return -linux_efault;
	return with_directories([&](auto &d) { return d.mount(name, *flags); });
}

extern "C" int darwin_uml_hfs_unmount(int share)
{
	return with_directories([&](auto &d) { return d.unmount(share); });
}

extern "C" int darwin_uml_hfs_statfs(int share, struct darwin_uml_hfs_volume *statfs)
{
	if (statfs == nullptr)
		return -linux_efault;
	return with_directories([&](auto &d) { return d.statfs(share, *statfs); });
}

extern "C" int darwin_uml_hfs_getattr(int share, const char *path,
				      struct darwin_uml_hfs_attributes *attributes)
{
	std::string_view name;
	if (!view(path, name))
		return -linux_enametoolong;
	if (attributes == nullptr)
		return -linux_efault;
	return with_directories([&](auto &d) {
		return d.getattr(share, name, *attributes);
	});
}

extern "C" int darwin_uml_hfs_create(int share, const char *path, uint32_t mode,
				     uint32_t uid, uint32_t gid, uint32_t rdev,
				     const void *target, unsigned long target_length,
				     struct darwin_uml_hfs_attributes *attributes)
{
	std::string_view name;
	if (!view(path, name))
		return -linux_enametoolong;
	if (attributes == nullptr || (target == nullptr && target_length != 0))
		return -linux_efault;
	return with_directories([&](auto &d) {
		return d.create(share, name, mode, uid, gid, rdev, target,
				target_length, *attributes);
	});
}

extern "C" int darwin_uml_hfs_setattr(int share, const char *path,
				     const struct darwin_uml_hfs_change *change)
{
	std::string_view name;
	if (!view(path, name))
		return -linux_enametoolong;
	if (change == nullptr)
		return -linux_efault;
	return with_directories([&](auto &d) { return d.change(share, name, *change); });
}

extern "C" int darwin_uml_hfs_unlink(int share, const char *path, int directory)
{
	std::string_view name;
	if (!view(path, name))
		return -linux_enametoolong;
	return with_directories([&](auto &d) {
		return d.unlink(share, name, directory != 0);
	});
}

extern "C" int darwin_uml_hfs_link(int share, const char *existing, const char *path)
{
	std::string_view from;
	std::string_view to;
	if (!view(existing, from) || !view(path, to))
		return -linux_enametoolong;
	return with_directories([&](auto &d) { return d.link(share, from, to); });
}

extern "C" int darwin_uml_hfs_rename(int share, const char *from, const char *to,
				     unsigned int flags)
{
	std::string_view source;
	std::string_view target;
	if (!view(from, source) || !view(to, target))
		return -linux_enametoolong;
	return with_directories([&](auto &d) {
		return d.rename(share, source, target, flags);
	});
}

extern "C" int darwin_uml_hfs_open(int share, const char *path)
{
	std::string_view name;
	if (!view(path, name))
		return -linux_enametoolong;
	return with_directories([&](auto &d) { return d.open(share, name); });
}

extern "C" int darwin_uml_hfs_close(int file)
{
	return with_directories([&](auto &d) { return d.close(file); });
}

extern "C" long darwin_uml_hfs_read(int file, void *buffer, unsigned long length,
				    uint64_t offset)
{
	if (buffer == nullptr && length != 0)
		return -linux_efault;
	return with_directories([&](auto &d) {
		return d.read(file, buffer, length, offset);
	});
}

extern "C" long darwin_uml_hfs_write(int file, const void *buffer,
				     unsigned long length, uint64_t offset)
{
	if (buffer == nullptr && length != 0)
		return -linux_efault;
	return with_directories([&](auto &d) {
		return d.write(file, buffer, length, offset);
	});
}

extern "C" int darwin_uml_hfs_truncate(int file, uint64_t size)
{
	return with_directories([&](auto &d) { return d.truncate(file, size); });
}

extern "C" int darwin_uml_hfs_sync(int file)
{
	return with_directories([&](auto &d) { return d.sync(file); });
}

extern "C" int darwin_uml_hfs_allocate(int file, unsigned int mode, uint64_t offset,
				       uint64_t length)
{
	return with_directories([&](auto &d) {
		return d.allocate(file, mode, offset, length);
	});
}

extern "C" int darwin_uml_hfs_map(int file, void *address, unsigned long length,
				  uint64_t offset, unsigned int flags)
{
	if (address == nullptr)
		return -linux_efault;
	return with_directories([&](auto &d) {
		return d.map(file, address, length, offset, flags);
	});
}

extern "C" int darwin_uml_hfs_resident(int file, const void *address,
				       unsigned long length, uint64_t offset)
{
	return with_directories([&](auto &d) {
		return d.resident(file, address, length, offset);
	});
}

extern "C" long darwin_uml_hfs_load(int file, unsigned long length,
				    uint64_t offset)
{
	return with_directories([&](auto &d) {
		return d.load(file, length, offset);
	});
}

extern "C" int darwin_uml_hfs_advise(int file, unsigned long length,
				     uint64_t offset)
{
	return with_directories([&](auto &d) {
		return d.advise(file, length, offset);
	});
}

extern "C" int darwin_uml_hfs_fgetattr(int file,
				       struct darwin_uml_hfs_attributes *attributes)
{
	if (attributes == nullptr)
		return -linux_efault;
	return with_directories([&](auto &d) { return d.fgetattr(file, *attributes); });
}

extern "C" int darwin_uml_hfs_opendir(int share, const char *path)
{
	std::string_view name;
	if (!view(path, name))
		return -linux_enametoolong;
	return with_directories([&](auto &d) { return d.opendir(share, name); });
}

extern "C" long darwin_uml_hfs_readdir(int directory, uint64_t position,
				       void *buffer, unsigned long capacity)
{
	if (buffer == nullptr && capacity != 0)
		return -linux_efault;
	return with_directories([&](auto &d) {
		return d.readdir(directory, position, buffer, capacity);
	});
}

extern "C" int darwin_uml_hfs_closedir(int directory)
{
	return with_directories([&](auto &d) { return d.closedir(directory); });
}

extern "C" long darwin_uml_hfs_getxattr(int share, const char *path,
					const char *name, void *value,
					unsigned long size)
{
	std::string_view file;
	std::string_view attribute;
	if (!view(path, file) || !view(name, attribute))
		return -linux_enametoolong;
	if (value == nullptr && size != 0)
		return -linux_efault;
	return with_directories([&](auto &d) {
		return d.getxattr(share, file, attribute, value, size);
	});
}

extern "C" int darwin_uml_hfs_setxattr(int share, const char *path,
				       const char *name, const void *value,
				       unsigned long size, unsigned int flags)
{
	std::string_view file;
	std::string_view attribute;
	if (!view(path, file) || !view(name, attribute))
		return -linux_enametoolong;
	if (value == nullptr && size != 0)
		return -linux_efault;
	return with_directories([&](auto &d) {
		return d.setxattr(share, file, attribute, value, size, flags);
	});
}

extern "C" long darwin_uml_hfs_listxattr(int share, const char *path, char *list,
					 unsigned long size)
{
	std::string_view file;
	if (!view(path, file))
		return -linux_enametoolong;
	if (list == nullptr && size != 0)
		return -linux_efault;
	return with_directories([&](auto &d) {
		return d.listxattr(share, file, list, size);
	});
}

extern "C" int darwin_uml_hfs_removexattr(int share, const char *path,
					  const char *name)
{
	std::string_view file;
	std::string_view attribute;
	if (!view(path, file) || !view(name, attribute))
		return -linux_enametoolong;
	return with_directories([&](auto &d) {
		return d.removexattr(share, file, attribute);
	});
}

extern "C" int darwin_uml_hfs_irq_fd(void)
{
	return with_directories([](auto &d) { return d.irq_fd(); });
}

extern "C" long darwin_uml_hfs_events(void *buffer, unsigned long capacity)
{
	if (buffer == nullptr && capacity != 0)
		return -linux_efault;
	return with_directories([&](auto &d) { return d.events(buffer, capacity); });
}
