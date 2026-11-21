// SPDX-License-Identifier: GPL-2.0-or-later

/* The decoded-picture index (video/video_picture_index.hpp): a picture is
 * found by the address it was recorded under until the buffer is written
 * again or its stream ends, a full index lets the entry recorded longest ago
 * go, and the decoder's thread and the GPU device's may use it at once. */

#include "require.hpp"
#include "video/video_picture_index.hpp"

#include <atomic>
#include <cstdint>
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
    theDecoderAndTheGpuDeviceUseItAtOnce();
    return 0;
}
