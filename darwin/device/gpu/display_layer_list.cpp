// SPDX-License-Identifier: GPL-2.0-or-later
#include "display_layer_list.hpp"

#include "display_activity_log.hpp"
#include "video/video_picture_index.hpp"

#include <algorithm>
#include <cstring>
#include <new>

namespace uml::gpu {

bool validDisplayLayer(const protocol::DisplayLayerRecordV2& record,
    bool version2, bool hostVideo) noexcept
{
    if (record.width == 0 || record.height == 0 ||
        record.alpha > protocol::maximumDisplayLayerAlpha) {
        return false;
    }
    if (!version2)
        return record.flags == 0;
    switch (record.flags) {
    case 0:
        return record.resourceId == protocol::invalidResourceId &&
            record.cropX == 0 && record.cropY == 0 && record.cropWidth == 0 &&
            record.cropHeight == 0 && record.transform == 0;
    case protocol::displayLayerFlagVideo:
        if (!hostVideo)
            return false;
        [[fallthrough]];
    case protocol::displayLayerFlagVideo | protocol::displayLayerFlagShadow:
        return record.resourceId != protocol::invalidResourceId &&
            (record.transform & ~protocol::displayLayerTransformMask) == 0;
    default:
        return false;
    }
}

std::optional<DisplayLayerList> parseDisplayLayerList(
    std::span<const std::uint8_t> commands, bool hostVideo) noexcept
{
    protocol::DisplayLayersHeader header {};
    if (commands.size() < sizeof(header))
        return std::nullopt;
    std::memcpy(&header, commands.data(), sizeof(header));
    DisplayLayerList list;
    list.version2 = header.magic == protocol::displayLayersMagicV2;
    const std::size_t recordSize = list.version2
        ? sizeof(protocol::DisplayLayerRecordV2)
        : sizeof(protocol::DisplayLayerRecord);
    /* The primary scanout is the device's one scanout. */
    if ((!list.version2 && header.magic != protocol::displayLayersMagic) ||
        header.scanoutId != protocol::primaryScanoutId ||
        header.layerCount > protocol::maximumDisplayLayers ||
        commands.size() != sizeof(header) +
                static_cast<std::size_t>(header.layerCount) * recordSize) {
        return std::nullopt;
    }
    list.scanoutId = header.scanoutId;
    list.count = header.layerCount;
    for (std::uint32_t index = 0; index < list.count; ++index) {
        /* A version 1 record fills a version 2 record's first fields. */
        auto& record = list.records[index];
        std::memcpy(&record,
            commands.data() + sizeof(header) +
                static_cast<std::size_t>(index) * recordSize,
            recordSize);
        if (!validDisplayLayer(record, list.version2, hostVideo))
            return std::nullopt;
    }
    return list;
}

DisplayLayer regionLayer(const protocol::DisplayLayerRecordV2& record) noexcept
{
    return DisplayLayer {
        .id = record.id,
        .x = record.x,
        .y = record.y,
        .width = record.width,
        .height = record.height,
        .z = record.z,
        .alpha = static_cast<float>(record.alpha) /
            static_cast<float>(protocol::maximumDisplayLayerAlpha),
    };
}

DisplayLayer HostVideoLayers::resolve(
    const protocol::DisplayLayerRecordV2& record,
    std::optional<std::uint64_t> address,
    const uml::video::VideoPictureIndex* pictures) noexcept
{
    auto layer = regionLayer(record);
    layer.video = true;
    layer.videoTransform = record.transform;
    const auto picture = address && pictures ? pictures->find(*address)
                                             : std::nullopt;
    if (!picture || !picture->image) {
        /* The picture is not known yet, or gone: the layer keeps showing its
         * last one, as a plane keeps scanning out its last buffer. */
        displayActivityLog().record(
            "host video layer=%u resource=%u miss", record.id,
            record.resourceId);
        if (const auto last = last_.find(record.id); last != last_.end()) {
            auto kept = last->second;
            kept.x = layer.x;
            kept.y = layer.y;
            kept.width = layer.width;
            kept.height = layer.height;
            kept.z = layer.z;
            kept.alpha = layer.alpha;
            kept.videoTransform = layer.videoTransform;
            return kept;
        }
        return layer;
    }
    /* The record's crop is in the guest buffer's pixels, which are the
     * picture's; the picture starts at (imageX, imageY) in the image. */
    const bool cropped = record.cropWidth != 0 && record.cropHeight != 0;
    layer.videoImage = picture->image;
    layer.videoX = picture->imageX + (cropped ? record.cropX : 0);
    layer.videoY = picture->imageY + (cropped ? record.cropY : 0);
    layer.videoWidth = cropped ? record.cropWidth : picture->width;
    layer.videoHeight = cropped ? record.cropHeight : picture->height;
    pictures->releaseShown(picture->stream, picture->sequence);
    try {
        last_.insert_or_assign(record.id, layer);
    } catch (const std::bad_alloc&) {
    }
    return layer;
}

void HostVideoLayers::keepOnly(std::span<const DisplayLayer> layers) noexcept
{
    std::erase_if(last_, [&](const auto& entry) {
        return std::none_of(layers.begin(), layers.end(),
            [&](const DisplayLayer& layer) {
                return layer.video && layer.id == entry.first;
            });
    });
}

} // namespace uml::gpu
