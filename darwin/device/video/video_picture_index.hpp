// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <cstddef>
#include <cstdint>
#include <mutex>
#include <optional>
#include <unordered_map>

namespace uml::video {

/* A picture the decoder wrote into a guest capture buffer. */
struct DecodedPicture {
    std::uint32_t stream {};
    /* The stream's count of delivered pictures, this one included. */
    std::uint64_t sequence {};
    /* The timestamp the guest gave the coded buffer the picture came from. */
    std::uint64_t timestamp {};
    std::uint32_t width {};
    std::uint32_t height {};
    /* The capture format, a VIRTIO_VIDEO_FORMAT_* value. */
    std::uint32_t format {};

    [[nodiscard]] bool operator==(const DecodedPicture&) const = default;
};

/* The pictures the video decoder last wrote into guest memory, by the
 * guest-physical address of the first byte of the capture buffer's first
 * plane. The decoder records each picture it copies into a buffer of guest
 * pages; the GPU device looks up the first page of a resource's backing, so a
 * display layer that shows a decoder's buffer can be matched to the picture
 * in it. A buffer the decoder lets go of keeps its entry, because the guest
 * may still be showing the picture it holds; an entry is replaced when the
 * decoder writes the buffer again and dropped when its stream ends.
 *
 * One decoder records into an index, and any thread may use it. */
class VideoPictureIndex final {
public:
    /* The entries kept: as many as the capture buffers that the decoder's
     * streams can hold at once (16 streams of 32). When a new address finds
     * the index full, the entry recorded longest ago goes. */
    static constexpr std::size_t capacity = 512;

    VideoPictureIndex();

    VideoPictureIndex(const VideoPictureIndex&) = delete;
    VideoPictureIndex& operator=(const VideoPictureIndex&) = delete;

    /* The picture now in the buffer at `address`. An index that cannot make
     * room for a new entry drops the record: it only observes. */
    void record(std::uint64_t address, const DecodedPicture& picture) noexcept;
    [[nodiscard]] std::optional<DecodedPicture> find(
        std::uint64_t address) const noexcept;
    /* Drops every entry of the stream. */
    void forgetStream(std::uint32_t stream) noexcept;
    [[nodiscard]] std::size_t size() const noexcept;

private:
    struct Entry {
        DecodedPicture picture;
        /* When the entry was recorded, in records made. */
        std::uint64_t recorded {};
    };

    mutable std::mutex mutex_;
    std::unordered_map<std::uint64_t, Entry> entries_;
    std::uint64_t records_ {};
};

} // namespace uml::video
