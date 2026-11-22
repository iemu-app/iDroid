// SPDX-License-Identifier: GPL-2.0-or-later

/* The decoded-picture index (video/video_picture_index.hpp): a picture is
 * found by the address it was recorded under until the buffer is written
 * again or its stream ends, a full index lets the entry recorded longest ago
 * go, the decoder's images stay only with the pictures a display may still
 * show, and the decoder's thread and the GPU device's may use it at once. */

#include "require.hpp"
#include "video/video_picture_index.hpp"

#include <atomic>
#include <cstdint>
#include <memory>
#include <thread>

namespace {

using uml::testing::require;
using uml::video::DecodedPicture;
using uml::video::VideoPictureIndex;

constexpr std::uint64_t page = 4096;

DecodedPicture picture(std::uint32_t stream, std::uint64_t sequence)
{
    return {
        .stream = stream,
        .sequence = sequence,
        .timestamp = sequence * 1000U,
        .width = 1920,
        .height = 1080,
        .format = 0x1006,
    };
}

void aPictureIsFoundWhereItWasWritten()
{
    VideoPictureIndex index;
    require(!index.find(page), "an empty index found a picture");
    index.record(page, picture(1, 1));
    index.record(3 * page, picture(1, 2));
    require(index.find(page) == picture(1, 1) &&
            index.find(3 * page) == picture(1, 2),
        "a recorded picture was not found where it was written");
    require(!index.find(2 * page) && !index.find(page + 1),
        "an address nothing was written at found a picture");

    /* The decoder writing the buffer again replaces what it held. */
    index.record(page, picture(1, 3));
    require(index.find(page) == picture(1, 3),
        "a buffer written again kept its older picture");
    require(index.size() == 2, "rewriting a buffer added an entry");
}

void aStreamThatEndsTakesItsPictures()
{
    VideoPictureIndex index;
    index.record(page, picture(1, 1));
    index.record(2 * page, picture(1, 2));
    index.record(3 * page, picture(2, 1));
    index.forgetStream(1);
    require(!index.find(page) && !index.find(2 * page),
        "an ended stream's pictures were kept");
    require(index.find(3 * page) == picture(2, 1),
        "another stream's picture went with an ended one");
    index.forgetStream(7);
    require(index.size() == 1, "forgetting an unknown stream dropped entries");
}

void aFullIndexLetsTheOldestEntryGo()
{
    VideoPictureIndex index;
    for (std::uint64_t entry = 0; entry < VideoPictureIndex::capacity; ++entry)
        index.record(entry * page, picture(1, entry + 1));
    require(index.size() == VideoPictureIndex::capacity,
        "the index did not hold its capacity");

    /* Writing the first buffer again makes the second the oldest. */
    index.record(0, picture(1, 1000));
    const auto beyond = VideoPictureIndex::capacity * page;
    index.record(beyond, picture(1, 1001));
    require(index.size() == VideoPictureIndex::capacity,
        "a full index grew past its capacity");
    require(index.find(beyond) == picture(1, 1001),
        "a full index refused a new picture");
    require(!index.find(page), "the oldest entry was not the one let go");
    require(index.find(0) == picture(1, 1000) &&
            index.find(2 * page) == picture(1, 3),
        "a full index let a newer entry go");
}

/* A picture keeps its image until the stream decodes `imageDepth` pictures
 * past it or a display shows a later one; either lets go of that stream's
 * images alone, and the pictures stay found without them. */
void imagesStayOnlyWithPicturesStillToShow()
{
    require(!VideoPictureIndex {}.hostShows() &&
            VideoPictureIndex {true}.hostShows(),
        "the index did not keep whether the host shows its pictures");
    VideoPictureIndex index;
    const auto withImage = [](std::uint32_t stream, std::uint64_t sequence) {
        auto held = picture(stream, sequence);
        held.image = std::make_shared<const std::uint64_t>(sequence);
        return held;
    };
    const auto imageAt = [&](std::uint64_t buffer) {
        return index.find(buffer * page)->image != nullptr;
    };
    /* Stream 1 writes a buffer for each picture of the depth in turn;
     * stream 2 holds buffer 20. */
    index.record(20 * page, withImage(2, 1));
    for (std::uint64_t sequence = 1; sequence <= VideoPictureIndex::imageDepth;
         ++sequence)
        index.record((sequence - 1) * page, withImage(1, sequence));
    for (std::uint64_t buffer = 0; buffer < VideoPictureIndex::imageDepth;
         ++buffer)
        require(imageAt(buffer), "a picture within the depth lost its image");

    /* One picture past the depth lets the oldest image go. */
    index.record(VideoPictureIndex::imageDepth * page,
        withImage(1, VideoPictureIndex::imageDepth + 1));
    require(!imageAt(0) && imageAt(1) && imageAt(VideoPictureIndex::imageDepth),
        "the picture past the depth did not let only the oldest image go");
    require(index.find(0)->sequence == 1,
        "a picture without its image was not found");

    /* A display showing the fifth picture lets the ones before it go. */
    index.releaseShown(1, 5);
    for (std::uint64_t buffer = 1; buffer < 4; ++buffer)
        require(!imageAt(buffer), "a picture before the shown one kept its image");
    require(imageAt(4) && imageAt(5) && imageAt(VideoPictureIndex::imageDepth),
        "the shown picture or a later one lost its image");
    require(imageAt(20), "another stream's image went");

    /* A picture without an image lets nothing go. */
    index.record(7 * page, picture(1, 100));
    require(imageAt(4), "a picture without an image let images go");
}

void theDecoderAndTheGpuDeviceUseItAtOnce()
{
    VideoPictureIndex index;
    std::atomic_bool stop {};
    std::thread reader([&] {
        while (!stop.load()) {
            for (std::uint64_t buffer = 0; buffer < 8; ++buffer) {
                const auto found = index.find(buffer * page);
                require(!found || found->stream == 1,
                    "a lookup saw a picture no one recorded");
            }
        }
    });
    for (std::uint64_t sequence = 1; sequence <= 20'000; ++sequence)
        index.record((sequence % 8) * page, picture(1, sequence));
    index.forgetStream(1);
    stop.store(true);
    reader.join();
    require(index.size() == 0, "the index kept a forgotten stream's pictures");
}

} // namespace

int main()
{
    aPictureIsFoundWhereItWasWritten();
    aStreamThatEndsTakesItsPictures();
    aFullIndexLetsTheOldestEntryGo();
    imagesStayOnlyWithPicturesStillToShow();
    theDecoderAndTheGpuDeviceUseItAtOnce();
    return 0;
}
