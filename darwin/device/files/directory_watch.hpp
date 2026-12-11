// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <filesystem>
#include <functional>
#include <memory>
#include <span>
#include <string_view>

namespace uml::files {

/*
 * What other processes change beneath a host directory, as the system
 * reports it: FSEvents on macOS, nothing elsewhere, where an application
 * reports what it learns through file coordination instead. The process's
 * own changes are left out, so the guest never hears its own writes.
 */
class DirectoryWatch final {
public:
	/* Called on the watch's own queue with the changed paths relative to
	 * the directory ('/'-separated, the empty path for the directory
	 * itself), or with `whole` when the system lost track of which. */
	using Changed = std::function<void(
		std::span<const std::string_view> paths, bool whole)>;

	/* Starts watching `directory`; null where the host has no such reports
	 * or the system refused. */
	[[nodiscard]] static std::unique_ptr<DirectoryWatch> start(
		const std::filesystem::path &directory, Changed changed) noexcept;

	/* Returns once no report is being delivered and none will be. */
	~DirectoryWatch();
	DirectoryWatch(const DirectoryWatch &) = delete;
	DirectoryWatch &operator=(const DirectoryWatch &) = delete;

	struct State;

private:
	explicit DirectoryWatch(std::unique_ptr<State> state) noexcept;
	std::unique_ptr<State> state_;
};

} // namespace uml::files
