// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "directory_watch.hpp"
#include "host_form.hpp"
#include "uml_darwin_files.h"
#include "platform/descriptor.hpp"

#include <array>
#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <span>
#include <string>
#include <string_view>
#include <unordered_map>
#include <vector>

namespace uml::files {

/*
 * The host side of the guest's host directories (uml_darwin_files.h). Each
 * share is a host directory opened once; every operation resolves its path
 * beneath it without following a host symbolic link, so the guest reaches
 * nothing outside the share. Methods return a non-negative value or a negated
 * Linux errno and may run on several threads at once: the guest kernel's host
 * workers make the calls that reach the file system, and its vCPU carriers
 * read and close directory snapshots on the guest kernel's stack, so none
 * keeps a large buffer on its own.
 *
 * A coherent mount (DARWIN_UML_HFS_MOUNT_COHERENT) hears what the host's own
 * applications change in its share: the system's reports of the directory
 * once such a mount exists (DirectoryWatch), and whatever else an
 * application learns, through file coordination for one, become events
 * (note_changes), which the guest kernel moves (events) once the notification
 * descriptor (irq_fd) says some wait.
 */
class HostDirectories final {
public:
	HostDirectories() = default;
	~HostDirectories();
	HostDirectories(const HostDirectories &) = delete;
	HostDirectories &operator=(const HostDirectories &) = delete;

	/* Shares `directory` under `tag` before a run starts. Its volume, as
	 * it is now, chooses the escaping form of every mount that asks for
	 * one: NameForm::utf8 on a case-sensitive volume, otherwise
	 * NameForm::caseless. Returns 0 or a negated Linux errno; `reason` says
	 * why a share was refused. */
	int add_share(std::string tag, const std::filesystem::path &directory,
		      bool read_only, std::string &reason);

	int mount(std::string_view tag, std::uint32_t &flags) noexcept;
	int unmount(int share) noexcept;
	int statfs(int share, struct darwin_uml_hfs_volume &statfs) noexcept;
	int getattr(int share, std::string_view path,
		    darwin_uml_hfs_attributes &attributes) noexcept;
	int create(int share, std::string_view path, std::uint32_t mode,
		   std::uint32_t uid, std::uint32_t gid, std::uint32_t rdev,
		   const void *target, std::size_t target_length,
		   darwin_uml_hfs_attributes &attributes) noexcept;
	int change(int share, std::string_view path,
		   const struct darwin_uml_hfs_change &change) noexcept;
	int unlink(int share, std::string_view path, bool directory) noexcept;
	int link(int share, std::string_view existing,
		 std::string_view path) noexcept;
	int rename(int share, std::string_view from, std::string_view to,
		   unsigned int flags) noexcept;

	int open(int share, std::string_view path) noexcept;
	int close(int file) noexcept;
	long read(int file, void *buffer, std::size_t length,
		  std::uint64_t offset) noexcept;
	long write(int file, const void *buffer, std::size_t length,
		   std::uint64_t offset) noexcept;
	int truncate(int file, std::uint64_t size) noexcept;
	int sync(int file) noexcept;
	int allocate(int file, unsigned int mode, std::uint64_t offset,
		     std::uint64_t length) noexcept;
	int map(int file, void *address, std::size_t length, std::uint64_t offset,
		unsigned int flags) noexcept;
	int resident(int file, const void *address, std::size_t length,
		     std::uint64_t offset) noexcept;
	long load(int file, std::size_t length, std::uint64_t offset) noexcept;
	int advise(int file, std::size_t length, std::uint64_t offset) noexcept;
	int fgetattr(int file, darwin_uml_hfs_attributes &attributes) noexcept;

	int opendir(int share, std::string_view path) noexcept;
	long readdir(int directory, std::uint64_t position, void *buffer,
		     std::size_t capacity) noexcept;
	int closedir(int directory) noexcept;

	long getxattr(int share, std::string_view path, std::string_view name,
		      void *value, std::size_t size) noexcept;
	int setxattr(int share, std::string_view path, std::string_view name,
		     const void *value, std::size_t size,
		     unsigned int flags) noexcept;
	long listxattr(int share, std::string_view path, char *list,
		       std::size_t size) noexcept;
	int removexattr(int share, std::string_view path,
			std::string_view name) noexcept;

	/* The host changed `paths`, each a host path relative to the directory
	 * shared as `tag`, '/'-separated, the empty path naming the directory
	 * itself. Each coherent mount of the share gets an event of each, in
	 * its own form of the names; a mount that would hold more than
	 * max_pending_events paths, or that is given a path the guest cannot
	 * name, gets one event of the whole share instead. Returns the number
	 * of mounts that got events, -ENOENT when nothing is shared as `tag`,
	 * or another negated Linux errno. With `whole`, each gets one event of
	 * the whole share. */
	int note_changes(std::string_view tag,
			 std::span<const std::string_view> paths,
			 bool whole = false) noexcept;
	/* The notification descriptor: readable while events wait. */
	int irq_fd() noexcept;
	long events(void *buffer, std::size_t capacity) noexcept;

	static constexpr std::size_t max_pending_events = 4096;

	[[nodiscard]] std::size_t open_handles() const noexcept;

private:
	/* A shared directory, as added and, once mounted, as one mount sees
	 * it: each mount has its own root descriptor and options. */
	struct Share final {
		std::string tag;
		std::filesystem::path directory;
		uml::platform::UniqueDescriptor root;
		bool read_only{};
		/* The escaping form the volume needs, and the one this mount
		 * uses: that or NameForm::as_is. */
		NameForm escaped{NameForm::utf8};
		NameForm names{NameForm::as_is};
		/* The mount hears the host's changes. */
		bool coherent{};
		/* An added share's watch, once a coherent mount of it exists. */
		std::unique_ptr<DirectoryWatch> watch;
	};
	struct File final {
		uml::platform::UniqueDescriptor descriptor;
		bool writable{};
	};
	struct Entry final {
		std::string name;
		std::uint64_t inode{};
		std::uint8_t type{};
	};
	struct Directory final {
		std::vector<Entry> entries;
	};
	/* A coherent mount's events not yet moved: its changed paths, or the
	 * whole share. */
	struct Pending final {
		bool all{};
		std::set<std::string> paths;
	};

	[[nodiscard]] std::shared_ptr<Share> share(int identifier) const noexcept;
	[[nodiscard]] std::shared_ptr<File> file(int identifier) const noexcept;
	[[nodiscard]] std::shared_ptr<Directory> directory(int identifier) const noexcept;
	int next_identifier() noexcept;
	/* The caller holds mutex_. */
	void signal() noexcept;
	void quiet() noexcept;

	mutable std::mutex mutex_;
	std::vector<std::shared_ptr<Share>> shares_;
	std::unordered_map<int, std::shared_ptr<Share>> mounts_;
	std::unordered_map<int, std::shared_ptr<File>> files_;
	std::unordered_map<int, std::shared_ptr<Directory>> directories_;
	std::map<int, Pending> pending_;
	uml::platform::UniqueDescriptor notify_read_;
	uml::platform::UniqueDescriptor notify_write_;
	bool unread_{};
	int next_{1};
};

} // namespace uml::files
