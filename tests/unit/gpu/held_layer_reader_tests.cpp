// SPDX-License-Identifier: GPL-2.0-or-later

/* The reader of a held display's video layers (held_layer_reader.hpp): the
 * lists a guest's composer sends on a stream, framed by a little-endian
 * length, give the host video layers resolved by the backing the GPU device
 * noted for their resources; regions and shadow layers stay out, a frame
 * arrives whole whatever the pieces, a list that does not parse is skipped,
 * and a stream that loses its framing or ends ends the reader. */

#include "held_layer_reader.hpp"
#include "protocol.hpp"
#include "require.hpp"
#include "video/video_picture_index.hpp"

#include <chrono>
#include <condition_variable>
#include <cstring>
#include <mutex>
#include <thread>
#include <vector>

#include <sys/socket.h>
#include <unistd.h>

namespace {

using uml::gpu::DisplayLayer;
using uml::gpu::HeldLayerReader;
using uml::testing::require;
namespace protocol = uml::gpu::protocol;

constexpr std::uint64_t page = 4096;

struct Delivered {
    std::mutex mutex;
    std::condition_variable changed;
    std::vector<std::vector<DisplayLayer>> lists;

    void take(std::vector<DisplayLayer> layers)
    {
        std::lock_guard lock(mutex);
        lists.push_back(std::move(layers));
        changed.notify_all();
    }

    std::vector<std::vector<DisplayLayer>> waitFor(std::size_t count)
    {
        std::unique_lock lock(mutex);
        changed.wait_for(lock, std::chrono::seconds(5),
            [&] { return lists.size() >= count; });
        return lists;
    }
};

protocol::DisplayLayerRecordV2 record(
    std::uint32_t id, std::uint32_t flags, std::uint32_t resource)
{
    return {
        .id = id,
        .x = 0,
        .y = 8,
        .width = 64,
        .height = 36,
        .z = id,
        .alpha = protocol::maximumDisplayLayerAlpha,
        .flags = flags,
        .resourceId = resource,
        .cropX = 0,
        .cropY = 0,
        .cropWidth = 0,
        .cropHeight = 0,
        .transform = 0,
    };
}

std::vector<std::uint8_t> frame(
    const std::vector<protocol::DisplayLayerRecordV2>& records,
    std::uint32_t magic = protocol::displayLayersMagicV2)
{
    const protocol::DisplayLayersHeader header {
        .magic = magic,
        .scanoutId = protocol::primaryScanoutId,
        .layerCount = static_cast<std::uint32_t>(records.size()),
    };
    const auto length = static_cast<std::uint32_t>(
        sizeof(header) + records.size() * sizeof(records[0]));
    std::vector<std::uint8_t> bytes(sizeof(length) + length);
    std::memcpy(bytes.data(), &length, sizeof(length));
    std::memcpy(bytes.data() + sizeof(length), &header, sizeof(header));
    if (!records.empty()) {
        std::memcpy(bytes.data() + sizeof(length) + sizeof(header),
            records.data(), records.size() * sizeof(records[0]));
    }
    return bytes;
}

void send(int socket, std::span<const std::uint8_t> bytes)
{
    require(::write(socket, bytes.data(), bytes.size()) ==
            static_cast<ssize_t>(bytes.size()),
        "a frame was not written");
}

void aHeldDisplaysVideoLayersArriveResolved()
{
    int pair[2];
    require(::socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0, "no socket pair");
    auto pictures = std::make_shared<uml::video::VideoPictureIndex>(true);
    pictures->noteBacking(5, 3 * page);
    auto image = std::make_shared<const int>(7);
    pictures->record(3 * page, {.stream = 1, .sequence = 4, .timestamp = 0,
                                   .width = 64, .height = 36, .format = 0x1006,
                                   .image = image, .imageX = 0, .imageY = 0});
    Delivered delivered;
    HeldLayerReader reader {uml::platform::UniqueDescriptor(pair[0]), pictures,
        [&](std::vector<DisplayLayer> layers) { delivered.take(std::move(layers)); }};

    const auto video = protocol::displayLayerFlagVideo;
    const auto shadow = protocol::displayLayerFlagVideo | protocol::displayLayerFlagShadow;
    send(pair[1], frame({record(1, 0, 0), record(2, video, 5), record(3, shadow, 5)}));
    auto lists = delivered.waitFor(1);
    require(lists.size() == 1 && lists[0].size() == 1,
        "the list did not give its one video layer alone");
    const auto& layer = lists[0][0];
    require(layer.id == 2 && layer.video && layer.videoImage == image &&
            layer.videoWidth == 64 && layer.videoHeight == 36,
        "the video layer did not carry its picture's image");

    /* A frame in two pieces arrives whole; a malformed list is skipped. */
    auto malformed = record(4, video, 0);
    const auto bad = frame({malformed});
    const auto split = frame({record(2, video, 6)});
    std::vector<std::uint8_t> bytes(bad);
    bytes.insert(bytes.end(), split.begin(), split.begin() + 10);
    send(pair[1], bytes);
    std::this_thread::sleep_for(std::chrono::milliseconds(50));
    send(pair[1], std::span(split).subspan(10));
    lists = delivered.waitFor(2);
    require(lists.size() == 2 && lists[1].size() == 1 &&
            lists[1][0].videoImage == image,
        "a layer whose resource has no noted backing did not keep its last picture");

    /* An empty list arrives too: the video went away. */
    send(pair[1], frame({}));
    lists = delivered.waitFor(3);
    require(lists.size() == 3 && lists[2].empty(), "an empty list did not arrive");

    /* A length past the limit ends the reader. */
    const std::uint32_t huge = HeldLayerReader::maximumFrame + 1;
    send(pair[1], std::span(reinterpret_cast<const std::uint8_t*>(&huge), sizeof(huge)));
    for (int wait = 0; wait < 100 && !reader.ended(); ++wait)
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    require(reader.ended(), "a stream that lost its framing did not end the reader");
    ::close(pair[1]);
}

void aStreamThatEndsEndsTheReader()
{
    int pair[2];
    require(::socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0, "no socket pair");
    HeldLayerReader reader {uml::platform::UniqueDescriptor(pair[0]), nullptr, {}};
    ::close(pair[1]);
    for (int wait = 0; wait < 100 && !reader.ended(); ++wait)
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    require(reader.ended(), "the end of the stream did not end the reader");

    /* stop() of a reader still reading returns. */
    require(::socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0, "no socket pair");
    HeldLayerReader open {uml::platform::UniqueDescriptor(pair[0]), nullptr, {}};
    open.stop();
    require(!open.ended(), "a stopped reader said its stream ended");
    ::close(pair[1]);
}

} // namespace

int main()
{
    aHeldDisplaysVideoLayersArriveResolved();
    aStreamThatEndsEndsTheReader();
    return 0;
}
