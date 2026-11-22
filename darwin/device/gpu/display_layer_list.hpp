// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "display.hpp"
#include "protocol.hpp"

#include <array>
#include <cstdint>
#include <optional>
#include <span>
#include <unordered_map>

namespace uml::video {
class VideoPictureIndex;
}

namespace uml::gpu {

/* A display-layers list (capset 24): the header and its records, a version 1
 * record widened to version 2 with the added fields zero. The GPU device
 * takes one per display-layers SUBMIT_3D; a guest whose display the
 * application holds sends the same bytes over vsock instead. */
struct DisplayLayerList final {
    std::uint32_t scanoutId {};
    bool version2 {};
    std::uint32_t count {};
    std::array<protocol::DisplayLayerRecordV2, protocol::maximumDisplayLayers>
        records {};
};

/* Whether a record is one the device takes. Every layer has a size and at
 * most full opacity. A version 1 layer has no flag. A version 2 layer is a
 * region, as in version 1, or a shadow video layer that names its resource,
 * or, when `hostVideo` (a host of version 3 told the guest so), a video layer
 * the host shows; no other flags are defined. */
[[nodiscard]] bool validDisplayLayer(const protocol::DisplayLayerRecordV2& record,
    bool version2, bool hostVideo) noexcept;

/* The list `commands` holds: a header with either magic, the primary
 * scanout, at most maximumDisplayLayers records and exactly that many bytes,
 * every record valid. Nothing otherwise. */
[[nodiscard]] std::optional<DisplayLayerList> parseDisplayLayerList(
    std::span<const std::uint8_t> commands, bool hostVideo) noexcept;

/* A region record as the application is given it. */
[[nodiscard]] DisplayLayer regionLayer(
    const protocol::DisplayLayerRecordV2& record) noexcept;

/* The video layers the host shows, as the application is given them: each
 * with the image of the picture the decoder last wrote into its resource,
 * or, while that is not known, the layer's last one. */
class HostVideoLayers final {
public:
    /* The layer `record` names. `address` is the guest-physical address of
     * the first byte of its resource's backing, which the decoder knows the
     * buffer by; none for a resource without guest backing. A picture found
     * lets the stream's older images go (VideoPictureIndex::releaseShown). */
    [[nodiscard]] DisplayLayer resolve(
        const protocol::DisplayLayerRecordV2& record,
        std::optional<std::uint64_t> address,
        const uml::video::VideoPictureIndex* pictures) noexcept;
    /* Forgets the last picture of every video layer `layers` does not name. */
    void keepOnly(std::span<const DisplayLayer> layers) noexcept;
    void clear() noexcept { last_.clear(); }

private:
    std::unordered_map<std::uint32_t, DisplayLayer> last_;
};

} // namespace uml::gpu
