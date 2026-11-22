// SPDX-License-Identifier: GPL-2.0-or-later
#include "video/video_picture_index.hpp"

#include <algorithm>
#include <new>

namespace uml::video {

VideoPictureIndex::VideoPictureIndex(bool hostShows) : hostShows_(hostShows)
{
    entries_.reserve(capacity);
}

void VideoPictureIndex::record(
    std::uint64_t address, const DecodedPicture& picture) noexcept
{
    std::lock_guard lock(mutex_);
    const auto recorded = ++records_;
    /* A picture the stream decoded this long before the newest is shown or
     * skipped already, whatever displays it: its surface goes back to the
     * decoder, so a stream nobody shows holds few. */
    if (picture.image && picture.sequence > imageDepth) {
        for (auto& [held, entry] : entries_) {
            if (entry.picture.stream == picture.stream &&
                entry.picture.sequence + imageDepth <= picture.sequence)
                entry.picture.image.reset();
        }
    }
    if (const auto found = entries_.find(address); found != entries_.end()) {
        found->second = {picture, recorded};
        return;
    }
    /* Only a new address can overflow the index, and a full index is rare
     * enough that finding its oldest entry by a scan costs nothing that
     * matters. */
    if (entries_.size() >= capacity) {
        entries_.erase(std::min_element(entries_.begin(), entries_.end(),
            [](const auto& left, const auto& right) {
                return left.second.recorded < right.second.recorded;
            }));
    }
    try {
        entries_.emplace(address, Entry {picture, recorded});
    } catch (const std::bad_alloc&) {
    }
}

std::optional<DecodedPicture> VideoPictureIndex::find(
    std::uint64_t address) const noexcept
{
    std::lock_guard lock(mutex_);
    const auto found = entries_.find(address);
    if (found == entries_.end())
        return std::nullopt;
    return found->second.picture;
}

void VideoPictureIndex::releaseShown(
    std::uint32_t stream, std::uint64_t sequence) const noexcept
{
    std::lock_guard lock(mutex_);
    for (auto& [address, entry] : entries_) {
        if (entry.picture.stream == stream &&
            entry.picture.sequence < sequence)
            entry.picture.image.reset();
    }
}

void VideoPictureIndex::forgetStream(std::uint32_t stream) noexcept
{
    std::lock_guard lock(mutex_);
    std::erase_if(entries_, [stream](const auto& entry) {
        return entry.second.picture.stream == stream;
    });
}

void VideoPictureIndex::noteBacking(std::uint32_t resourceId,
    std::optional<std::uint64_t> address) const noexcept
{
    std::lock_guard lock(mutex_);
    if (!address) {
        backings_.erase(resourceId);
        return;
    }
    try {
        backings_.insert_or_assign(resourceId, *address);
    } catch (const std::bad_alloc&) {
        /* A note that cannot be kept leaves none: a lookup misses rather
         * than finds a stale address. */
        backings_.erase(resourceId);
    }
}

std::optional<std::uint64_t> VideoPictureIndex::backingOf(
    std::uint32_t resourceId) const noexcept
{
    std::lock_guard lock(mutex_);
    if (const auto found = backings_.find(resourceId); found != backings_.end())
        return found->second;
    return std::nullopt;
}

void VideoPictureIndex::forgetBackings() const noexcept
{
    std::lock_guard lock(mutex_);
    backings_.clear();
}

std::size_t VideoPictureIndex::size() const noexcept
{
    std::lock_guard lock(mutex_);
    return entries_.size();
}

} // namespace uml::video
