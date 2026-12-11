// SPDX-License-Identifier: GPL-2.0-or-later
#include "directory_watch.hpp"

#include <TargetConditionals.h>

#if TARGET_OS_OSX
#include <CoreServices/CoreServices.h>
#include <dispatch/dispatch.h>
#endif

#include <string>
#include <utility>
#include <vector>

namespace uml::files {

#if TARGET_OS_OSX

struct DirectoryWatch::State final {
	/* The directory as FSEvents names it: its real path. */
	std::string root;
	Changed changed;
	dispatch_queue_t queue{};
	FSEventStreamRef stream{};
};

namespace {

/* Reports of one directory's changes reach the guest this much later at
 * most, gathered: the same order as an application's file coordination. */
constexpr CFTimeInterval watch_latency = 0.1;

constexpr FSEventStreamEventFlags lost_track =
	kFSEventStreamEventFlagMustScanSubDirs |
	kFSEventStreamEventFlagUserDropped |
	kFSEventStreamEventFlagKernelDropped |
	kFSEventStreamEventFlagRootChanged;

void deliver(ConstFSEventStreamRef, void *context, size_t count,
	     void *event_paths, const FSEventStreamEventFlags flags[],
	     const FSEventStreamEventId[])
{
	auto &state = *static_cast<DirectoryWatch::State *>(context);
	const auto *const *paths = static_cast<const char *const *>(event_paths);
	try {
		std::vector<std::string_view> changed;
		bool whole = false;
		for (size_t index = 0; index < count; ++index) {
			if ((flags[index] & lost_track) != 0)
				whole = true;
			const std::string_view path{paths[index]};
			if (path == state.root)
				changed.emplace_back();
			else if (path.size() > state.root.size() &&
				 path.starts_with(state.root) &&
				 path[state.root.size()] == '/')
				changed.push_back(path.substr(state.root.size() + 1));
		}
		if (whole || !changed.empty())
			state.changed(changed, whole);
	} catch (...) {
		state.changed({}, true);
	}
}

} // namespace

std::unique_ptr<DirectoryWatch> DirectoryWatch::start(
	const std::filesystem::path &directory, Changed changed) noexcept
{
	try {
		auto state = std::make_unique<State>();
		state->root = std::filesystem::canonical(directory).string();
		state->changed = std::move(changed);
		CFStringRef path = CFStringCreateWithFileSystemRepresentation(
			kCFAllocatorDefault, state->root.c_str());
		if (path == nullptr)
			return nullptr;
		CFArrayRef paths = CFArrayCreate(kCFAllocatorDefault,
			reinterpret_cast<const void **>(&path), 1,
			&kCFTypeArrayCallBacks);
		CFRelease(path);
		if (paths == nullptr)
			return nullptr;
		FSEventStreamContext context{};
		context.info = state.get();
		state->stream = FSEventStreamCreate(kCFAllocatorDefault, deliver,
			&context, paths, kFSEventStreamEventIdSinceNow, watch_latency,
			kFSEventStreamCreateFlagFileEvents |
			kFSEventStreamCreateFlagIgnoreSelf |
			kFSEventStreamCreateFlagNoDefer);
		CFRelease(paths);
		if (state->stream == nullptr)
			return nullptr;
		state->queue = dispatch_queue_create("kernarium.host-directory-watch",
						     DISPATCH_QUEUE_SERIAL);
		FSEventStreamSetDispatchQueue(state->stream, state->queue);
		if (!FSEventStreamStart(state->stream)) {
			FSEventStreamInvalidate(state->stream);
			FSEventStreamRelease(state->stream);
			dispatch_release(state->queue);
			return nullptr;
		}
		return std::unique_ptr<DirectoryWatch>{
			new DirectoryWatch{std::move(state)}};
	} catch (...) {
		return nullptr;
	}
}

DirectoryWatch::~DirectoryWatch()
{
	FSEventStreamStop(state_->stream);
	FSEventStreamInvalidate(state_->stream);
	FSEventStreamRelease(state_->stream);
	/* A report already on the queue ends before the state goes. */
	dispatch_sync(state_->queue, ^{
	});
	dispatch_release(state_->queue);
}

#else

struct DirectoryWatch::State final {};

std::unique_ptr<DirectoryWatch> DirectoryWatch::start(
	const std::filesystem::path &, Changed) noexcept
{
	return nullptr;
}

DirectoryWatch::~DirectoryWatch() = default;

#endif

DirectoryWatch::DirectoryWatch(std::unique_ptr<State> state) noexcept
	: state_{std::move(state)}
{
}

} // namespace uml::files
