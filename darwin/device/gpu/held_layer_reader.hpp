// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "display.hpp"
#include "platform/descriptor.hpp"

#include <atomic>
#include <cstdint>
#include <functional>
#include <memory>
#include <thread>
#include <vector>

namespace uml::video {
class VideoPictureIndex;
}

namespace uml::gpu {

/* The video layers of a guest whose display the application holds, which its
 * composer sends on a stream instead of the GPU: each frame is a
 * little-endian u32 length and that many bytes of a display-layers list
 * (display_layer_list.hpp), at most `maximumFrame`. Every valid list's video
 * layers, the host's to show, are resolved against the picture index by the
 * backing its GPU device noted for their resources, and handed to `deliver`
 * on the reader's thread, an empty list included; regions and shadow layers
 * are left out, since no frame shows them. A list that does not parse is
 * skipped. The reader ends when the stream does, or at stop(). */
class HeldLayerReader final {
public:
    static constexpr std::uint32_t maximumFrame = 4096;
    using Deliver = std::function<void(std::vector<DisplayLayer>)>;

    HeldLayerReader(uml::platform::UniqueDescriptor stream,
        std::shared_ptr<const uml::video::VideoPictureIndex> pictures,
        Deliver deliver);
    ~HeldLayerReader();

    HeldLayerReader(const HeldLayerReader&) = delete;
    HeldLayerReader& operator=(const HeldLayerReader&) = delete;

    /* Ends the reader and waits for its thread. */
    void stop() noexcept;
    /* Whether the stream ended or failed. */
    [[nodiscard]] bool ended() const noexcept { return ended_.load(); }

private:
    void run() noexcept;

    uml::platform::UniqueDescriptor stream_;
    uml::platform::UniqueDescriptor wakeRead_;
    uml::platform::UniqueDescriptor wakeWrite_;
    std::shared_ptr<const uml::video::VideoPictureIndex> pictures_;
    Deliver deliver_;
    std::atomic<bool> ended_ {};
    std::thread thread_;
};

} // namespace uml::gpu
