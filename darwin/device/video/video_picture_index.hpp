// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <cstddef>
#include <cstdint>
#include <memory>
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
    /* The platform's own image of the picture (a CVPixelBuffer) and where
     * the picture starts in it, while the decoder keeps images
     * (uml::platform::keepVideoFrameImages); null otherwise. */
    std::shared_ptr<const void> image;
    std::uint32_t imageX {};
    std::uint32_t imageY {};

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
    /* The pictures of a stream, the newest included, that keep their image
     * while no display shows past them (releaseShown): a display shows a
     * picture some frames after it is decoded, and a held display, which
     * hands its buffers back at once, lets the decoder run further ahead. */
    static constexpr std::uint64_t imageDepth = 16;

    /* `hostShows`: the host shows the pictures of the guest's video layers
     * itself, from the images the decoder keeps, and the GPU tells the guest
     * so. Fixed for the index's life, since the guest learns it once. */
    explicit VideoPictureIndex(bool hostShows = false);

    [[nodiscard]] bool hostShows() const noexcept { return hostShows_; }

    VideoPictureIndex(const VideoPictureIndex&) = delete;
    VideoPictureIndex& operator=(const VideoPictureIndex&) = delete;

    /* The picture now in the buffer at `address`. An index that cannot make
     * room for a new entry drops the record: it only observes. */
    void record(std::uint64_t address, const DecodedPicture& picture) noexcept;
    [[nodiscard]] std::optional<DecodedPicture> find(
        std::uint64_t address) const noexcept;
    /* Drops every entry of the stream. */
    void forgetStream(std::uint32_t stream) noexcept;
    /* Lets go of the images of the stream's pictures before `sequence`,
     * which a display has shown past: only the pictures the guest may still
     * show hold the decoder's surfaces. */
    void releaseShown(std::uint32_t stream, std::uint64_t sequence) const noexcept;
    [[nodiscard]] std::size_t size() const noexcept;

    /* Where each GPU resource's backing starts: the GPU device notes the
     * guest-physical address of the first byte of a resource's backing as it
     * is attached, and none as it is detached or the resource released, so a
     * video layer named by its resource can be matched from any thread, the
     * device's own held or not. A reset of the device forgets them all. */
    void noteBacking(std::uint32_t resourceId,
        std::optional<std::uint64_t> address) const noexcept;
    [[nodiscard]] std::optional<std::uint64_t> backingOf(
        std::uint32_t resourceId) const noexcept;
    void forgetBackings() const noexcept;

private:
    struct Entry {
        DecodedPicture picture;
        /* When the entry was recorded, in records made. */
        std::uint64_t recorded {};
    };

    const bool hostShows_;
    mutable std::mutex mutex_;
    /* A reader lets go of images, which changes no picture it reports. */
    mutable std::unordered_map<std::uint64_t, Entry> entries_;
    std::uint64_t records_ {};
    /* The device notes backings, which change no picture the index reports. */
    mutable std::unordered_map<std::uint32_t, std::uint64_t> backings_;
};

} // namespace uml::video
