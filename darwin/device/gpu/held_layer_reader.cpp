// SPDX-License-Identifier: GPL-2.0-or-later
#include "held_layer_reader.hpp"

#include "display_layer_list.hpp"
#include "video/video_picture_index.hpp"

#include <cerrno>
#include <cstring>
#include <new>
#include <span>
#include <stdexcept>
#include <utility>

#include <fcntl.h>
#include <poll.h>
#include <unistd.h>

namespace uml::gpu {

HeldLayerReader::HeldLayerReader(uml::platform::UniqueDescriptor stream,
    std::shared_ptr<const uml::video::VideoPictureIndex> pictures,
    Deliver deliver)
    : stream_(std::move(stream))
    , pictures_(std::move(pictures))
    , deliver_(std::move(deliver))
{
    int wake[2] {-1, -1};
    if (::pipe(wake) != 0)
        throw std::runtime_error("held layer reader: no wake pipe");
    wakeRead_.reset(wake[0]);
    wakeWrite_.reset(wake[1]);
    for (const int descriptor : wake)
        (void)::fcntl(descriptor, F_SETFD, FD_CLOEXEC);
    thread_ = std::thread([this] { run(); });
}

HeldLayerReader::~HeldLayerReader()
{
    stop();
}

void HeldLayerReader::stop() noexcept
{
    if (!thread_.joinable())
        return;
    const char byte = 1;
    (void)::write(wakeWrite_.get(), &byte, 1);
    thread_.join();
}

void HeldLayerReader::run() noexcept
{
    HostVideoLayers layers;
    std::vector<std::uint8_t> pending;
    std::uint8_t chunk[2048];
    for (;;) {
        pollfd descriptors[2] {
            {.fd = stream_.get(), .events = POLLIN, .revents = 0},
            {.fd = wakeRead_.get(), .events = POLLIN, .revents = 0},
        };
        const int ready = ::poll(descriptors, 2, -1);
        if (ready < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        if (descriptors[1].revents != 0)
            return;
        const auto read = ::read(stream_.get(), chunk, sizeof(chunk));
        if (read < 0 && (errno == EINTR || errno == EAGAIN))
            continue;
        if (read <= 0)
            break;
        try {
            pending.insert(pending.end(), chunk, chunk + read);
        } catch (const std::bad_alloc&) {
            break;
        }
        std::size_t used = 0;
        while (pending.size() - used >= sizeof(std::uint32_t)) {
            /* Little-endian, as the host is. */
            std::uint32_t length = 0;
            std::memcpy(&length, pending.data() + used, sizeof(length));
            if (length > maximumFrame) {
                /* The stream lost its framing: nothing after this can be
                 * read as a list. */
                ended_.store(true);
                return;
            }
            if (pending.size() - used < sizeof(length) + length)
                break;
            const std::span frame(pending.data() + used + sizeof(length), length);
            used += sizeof(length) + length;
            const auto list = parseDisplayLayerList(frame, true);
            if (!list)
                continue;
            std::vector<DisplayLayer> videos;
            try {
                for (std::uint32_t index = 0; index < list->count; ++index) {
                    const auto& record = list->records[index];
                    if (record.flags != protocol::displayLayerFlagVideo)
                        continue;
                    videos.push_back(layers.resolve(record,
                        pictures_ ? pictures_->backingOf(record.resourceId)
                                  : std::nullopt,
                        pictures_.get()));
                }
            } catch (const std::bad_alloc&) {
                continue;
            }
            layers.keepOnly(videos);
            if (deliver_)
                deliver_(std::move(videos));
        }
        pending.erase(pending.begin(),
            pending.begin() + static_cast<std::ptrdiff_t>(used));
    }
    ended_.store(true);
}

} // namespace uml::gpu
