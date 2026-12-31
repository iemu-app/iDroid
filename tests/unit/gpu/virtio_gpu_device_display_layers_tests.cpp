// SPDX-License-Identifier: GPL-2.0-or-later

/* The display-layers capset (protocol::displayLayersCapsetId): a guest
 * composer names, per frame, the regions of the scanout the host fills with
 * views of its own. The device offers the capset after the renderer's, keeps
 * the capset's contexts to itself, and every Metal presentation carries the
 * list of the last valid submit until another replaces it, and so does a
 * frame the display is given as CPU pixels; a malformed submit
 * changes nothing, and a reset ends the contexts and the list. A version 2
 * list may also name shadow video layers, which the guest draws itself: they
 * never reach the list, and each is looked up in the video decoder's picture
 * index through the first page of its resource's backing. A host that shows
 * decoded video itself offers version 3, whose video layers reach the list
 * with the decoder's image of their picture. The test drives
 * the device with a renderer that records every context ID it is handed and
 * every scanout the display is given, and, for the lookups, the video decoder
 * on the same guest memory. */

#include "display.hpp"
#include "protocol.hpp"
#include "require.hpp"
#include "video/video_picture_index.hpp"
#include "video_decoder.hpp"
#include "virtio_gpu_device.hpp"
#include "virtio_gpu_device_testing.hpp"
#include "virtio_video.h"
#include "virtio_video_device.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <memory>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include <fcntl.h>
#include <unistd.h>

namespace uml::gpu::testing {
namespace {

using ::uml::testing::require;
using protocol::GpuCommand;
using protocol::GpuResponse;

constexpr std::uint32_t scanoutSize = 64;
void* const virglTexture = reinterpret_cast<void*>(std::uintptr_t {0x1234});
void* const blobTexture = reinterpret_cast<void*>(std::uintptr_t {0x5678});

/* A renderer that accepts everything, records every context ID any call
 * hands it, and a display that takes every Metal scanout. */
class RecordingRenderer final : public VirtioGpuDeviceDependencies {
public:
    bool venusOffered {true};
    std::vector<std::uint32_t> contextIds;
    mutable std::vector<std::uint32_t> capsetQueries;
    unsigned presentations {};
    MetalScanout lastPresentation {};
    /* Whether the display takes Metal scanouts; without them, every flush
     * is read back and given to the display as CPU pixels. */
    bool metal {true};
    std::vector<DisplayLayer> cpuFrameLayers;
    /* The cleared frames, the layers of the last one and whether the guest's
     * display is on. */
    std::uint32_t clears {};
    std::uint32_t clearsUnlessFollowed {};
    std::vector<DisplayLayer> clearedLayers;
    bool scanoutActive {};
    unsigned cpuFrames {};
    std::vector<DisplayLayer> lastCpuFrameLayers;

    [[nodiscard]] std::uint32_t width() const noexcept override
    {
        return scanoutSize;
    }
    [[nodiscard]] std::uint32_t height() const noexcept override
    {
        return scanoutSize;
    }
    [[nodiscard]] bool guestScanoutChanged(
        std::uint32_t, std::uint32_t) noexcept override
    {
        return true;
    }
    void resetGuestSession() noexcept override {}
    void clear() noexcept override
    {
        ++clears;
        clearedLayers = cpuFrameLayers;
    }
    void clearUnlessFollowed() noexcept override { ++clearsUnlessFollowed; }
    void setGuestScanoutActive(bool active) noexcept override
    {
        scanoutActive = active;
    }
    void update(std::span<const std::uint8_t>, std::uint32_t, std::uint32_t,
        std::size_t, protocol::GpuFormat, std::uint32_t, std::uint32_t,
        std::uint32_t, std::uint32_t, std::uint32_t, std::uint32_t,
        const FrameDescription&) override
    {
        lastCpuFrameLayers = cpuFrameLayers;
        ++cpuFrames;
    }
    void setCpuFrameLayers(
        const std::vector<DisplayLayer>& layers) noexcept override
    {
        cpuFrameLayers = layers;
    }
    [[nodiscard]] VirglRenderer::Capset capset(
        std::uint32_t capsetId) const override
    {
        capsetQueries.push_back(capsetId);
        return {.maximumVersion = 1, .data = {0, 0, 0, 0}};
    }
    [[nodiscard]] bool offersVenus() const noexcept override
    {
        return venusOffered;
    }
    [[nodiscard]] int createContext(
        std::uint32_t contextId, std::uint32_t, std::string_view) noexcept
        override
    {
        return record(contextId);
    }
    void destroyContext(std::uint32_t contextId) noexcept override
    {
        (void)record(contextId);
    }
    [[nodiscard]] int submit(
        std::uint32_t contextId, std::span<const std::uint8_t>) noexcept
        override
    {
        return record(contextId);
    }
    [[nodiscard]] int createResource3d(
        const VirglRenderer::Resource3d&) noexcept override
    {
        return 0;
    }
    [[nodiscard]] int createResourceBlob(
        const VirglRenderer::ResourceBlob& resource) noexcept override
    {
        return record(resource.contextId);
    }
    [[nodiscard]] int exportResourceBlob(
        std::uint32_t, std::uint32_t&, int&) noexcept override
    {
        return -1;
    }
    [[nodiscard]] int resourceMapInfo(
        std::uint32_t, std::uint32_t&) noexcept override
    {
        return -1;
    }
    [[nodiscard]] int mapResource(
        std::uint32_t, void*&, std::uint64_t&) noexcept override
    {
        return -1;
    }
    void unmapResource(std::uint32_t) noexcept override {}
    [[nodiscard]] int createBlobScanout(std::uint32_t, std::uint32_t,
        std::uint32_t, std::uint32_t, std::uint32_t, std::uint32_t,
        void*& texture) noexcept override
    {
        texture = blobTexture;
        return 0;
    }
    void releaseBlobScanout(void*) noexcept override {}
    [[nodiscard]] int transferResource(bool, std::uint32_t,
        std::uint32_t contextId, std::uint32_t, std::uint32_t, std::uint32_t,
        const VirglRenderer::Box&, std::uint64_t) noexcept override
    {
        return record(contextId);
    }
    [[nodiscard]] int transferResourceFromBytes(std::uint32_t,
        std::uint32_t contextId, std::uint32_t, std::uint32_t, std::uint32_t,
        const VirglRenderer::Box&, std::span<const std::uint8_t>) noexcept
        override
    {
        return record(contextId);
    }
    [[nodiscard]] int readResourceRectangle(std::uint32_t,
        std::span<std::uint8_t>, std::uint32_t, std::uint32_t, std::uint32_t,
        std::uint32_t) override
    {
        return metal ? -1 : 0;
    }
    [[nodiscard]] int resourceMetalTexture(
        std::uint32_t, VirglRenderer::NativeTexture& texture) noexcept
        override
    {
        texture = {
            .texture = virglTexture,
            .format =
                static_cast<std::uint32_t>(protocol::GpuFormat::b8g8r8a8Unorm),
            .width = scanoutSize,
            .height = scanoutSize,
        };
        return 0;
    }
    [[nodiscard]] PresentOutcome presentMetal(
        const MetalScanout& scanout) noexcept override
    {
        if (!metal)
            return PresentOutcome::unsupported;
        lastPresentation = scanout;
        ++presentations;
        return PresentOutcome::presented;
    }
    [[nodiscard]] bool needsFullCpuFallback() const noexcept override
    {
        return false;
    }
    void recordCpuFallbackFrame() noexcept override {}
    [[nodiscard]] int createFenceAndWait(std::uint32_t contextId,
        std::uint32_t, std::uint64_t, const std::atomic_bool*) noexcept
        override
    {
        return record(contextId);
    }
    [[nodiscard]] int createContextFence(
        std::uint32_t contextId, std::uint32_t, std::uint64_t) noexcept
        override
    {
        return record(contextId);
    }
    [[nodiscard]] int pollContextFences(
        std::uint32_t contextId) noexcept override
    {
        return record(contextId);
    }
    [[nodiscard]] int pollRenderer() noexcept override { return 0; }
    [[nodiscard]] bool hasPendingWork() noexcept override { return false; }
    [[nodiscard]] std::optional<std::chrono::steady_clock::duration>
        nextIdleTrimDelay() const noexcept override
    {
        return std::nullopt;
    }
    void trimIdleContexts() noexcept override {}
    [[nodiscard]] int contextFenceStatus(
        std::uint32_t contextId, std::uint32_t, std::uint64_t) noexcept
        override
    {
        return record(contextId);
    }
    void unrefResource(std::uint32_t) noexcept override {}
    [[nodiscard]] int attachBacking(
        std::uint32_t, std::span<iovec>) noexcept override
    {
        return 0;
    }
    void detachBacking(std::uint32_t) noexcept override {}
    [[nodiscard]] int attachResource(
        std::uint32_t contextId, std::uint32_t) noexcept override
    {
        return record(contextId);
    }
    [[nodiscard]] int detachResource(
        std::uint32_t contextId, std::uint32_t) noexcept override
    {
        return record(contextId);
    }
    void resetFenceState() noexcept override {}

    [[nodiscard]] bool handed(std::uint32_t contextId) const
    {
        return std::find(contextIds.begin(), contextIds.end(), contextId) !=
            contextIds.end();
    }

private:
    [[nodiscard]] int record(std::uint32_t contextId) noexcept
    {
        contextIds.push_back(contextId);
        return 0;
    }
};

bool noGuestReads(std::uint64_t, std::span<std::uint8_t>)
{
    return false;
}

std::span<std::uint8_t> noGuestMappings(std::uint64_t, std::size_t)
{
    return {};
}

template<typename Request>
[[nodiscard]] Request newRequest(GpuCommand command)
{
    Request request {};
    const auto type = static_cast<std::uint32_t>(command);
    std::memcpy(&request, &type, sizeof(type));
    return request;
}

template<typename Value>
void append(std::vector<std::uint8_t>& bytes, const Value& value)
{
    const auto* first = reinterpret_cast<const std::uint8_t*>(&value);
    bytes.insert(bytes.end(), first, first + sizeof(value));
}

template<typename Request>
[[nodiscard]] std::vector<std::uint8_t> bytesOf(const Request& request)
{
    std::vector<std::uint8_t> bytes;
    append(bytes, request);
    return bytes;
}

[[nodiscard]] protocol::GpuControlHeader replyHeader(
    const std::vector<std::uint8_t>& reply)
{
    require(reply.size() >= sizeof(protocol::GpuControlHeader),
        "a reply was shorter than a header");
    protocol::GpuControlHeader header {};
    std::memcpy(&header, reply.data(), sizeof(header));
    return header;
}

[[nodiscard]] GpuResponse answer(
    VirtioGpuDevice& device, const std::vector<std::uint8_t>& request)
{
    return static_cast<GpuResponse>(
        replyHeader(device.process(request, false)).type);
}

[[nodiscard]] std::vector<std::uint8_t> createContext(
    std::uint32_t contextId, std::uint32_t capsetId)
{
    auto create =
        newRequest<protocol::GpuContextCreate>(GpuCommand::contextCreate);
    create.header.contextId = contextId;
    create.contextInit = capsetId;
    constexpr std::string_view name = "t|pid=100|comm=composer";
    create.nameLength = static_cast<std::uint32_t>(name.size());
    std::copy(name.begin(), name.end(), create.debugName.begin());
    return bytesOf(create);
}

[[nodiscard]] std::vector<std::uint8_t> contextCommand(
    GpuCommand command, std::uint32_t contextId)
{
    auto request = newRequest<protocol::GpuControlHeader>(command);
    request.contextId = contextId;
    return bytesOf(request);
}

/* A classic Virgl resource of the scanout's size. */
[[nodiscard]] std::vector<std::uint8_t> createResource3d(
    std::uint32_t resourceId)
{
    auto create = newRequest<protocol::GpuResourceCreate3d>(
        GpuCommand::resourceCreate3d);
    create.resourceId = resourceId;
    create.target = 2;
    create.format =
        static_cast<std::uint32_t>(protocol::GpuFormat::b8g8r8a8Unorm);
    create.bind = 1U << 3U;
    create.width = scanoutSize;
    create.height = scanoutSize;
    create.depth = 1;
    create.arraySize = 1;
    return bytesOf(create);
}

[[nodiscard]] protocol::DisplayLayerRecord layer(std::uint32_t id,
    std::int32_t x, std::int32_t y, std::uint32_t width,
    std::uint32_t height, std::uint32_t z, std::uint32_t alpha)
{
    return {
        .id = id,
        .x = x,
        .y = y,
        .width = width,
        .height = height,
        .z = z,
        .alpha = alpha,
        .flags = 0,
    };
}

/* The list's words: the header, with `count` layers unless it says
 * otherwise, and the records. */
[[nodiscard]] std::vector<std::uint8_t> layerList(
    std::span<const protocol::DisplayLayerRecord> records,
    std::uint32_t scanoutId = protocol::primaryScanoutId,
    std::uint32_t magic = protocol::displayLayersMagic,
    std::optional<std::uint32_t> count = std::nullopt)
{
    std::vector<std::uint8_t> bytes;
    append(bytes, protocol::DisplayLayersHeader {
        .magic = magic,
        .scanoutId = scanoutId,
        .layerCount = count.value_or(
            static_cast<std::uint32_t>(records.size())),
    });
    for (const auto& record : records)
        append(bytes, record);
    return bytes;
}

[[nodiscard]] std::vector<std::uint8_t> submit(std::uint32_t contextId,
    const std::vector<std::uint8_t>& commands, std::uint32_t flags = 0,
    std::uint64_t fenceId = 0, std::uint8_t ringIndex = 0)
{
    auto request = newRequest<protocol::GpuSubmit3d>(GpuCommand::submit3d);
    request.header.contextId = contextId;
    request.header.flags = flags;
    request.header.fenceId = fenceId;
    request.header.ringIndex = ringIndex;
    request.size = static_cast<std::uint32_t>(commands.size());
    auto bytes = bytesOf(request);
    bytes.insert(bytes.end(), commands.begin(), commands.end());
    return bytes;
}

[[nodiscard]] float alphaOf(std::uint32_t alpha)
{
    return static_cast<float>(alpha) /
        static_cast<float>(protocol::maximumDisplayLayerAlpha);
}

[[nodiscard]] std::vector<DisplayLayer> expected(
    std::span<const protocol::DisplayLayerRecord> records)
{
    std::vector<DisplayLayer> layers;
    for (const auto& record : records) {
        layers.push_back({
            .id = record.id,
            .x = record.x,
            .y = record.y,
            .width = record.width,
            .height = record.height,
            .z = record.z,
            .alpha = alphaOf(record.alpha),
        });
    }
    return layers;
}

/* A version 2 region: a version 1 layer with no resource, crop or
 * transform. */
[[nodiscard]] protocol::DisplayLayerRecordV2 region(std::uint32_t id,
    std::int32_t x, std::int32_t y, std::uint32_t width, std::uint32_t height,
    std::uint32_t z, std::uint32_t alpha)
{
    return {
        .id = id,
        .x = x,
        .y = y,
        .width = width,
        .height = height,
        .z = z,
        .alpha = alpha,
        .flags = 0,
        .resourceId = 0,
        .cropX = 0,
        .cropY = 0,
        .cropWidth = 0,
        .cropHeight = 0,
        .transform = 0,
    };
}

constexpr std::uint32_t shadowVideo =
    protocol::displayLayerFlagVideo | protocol::displayLayerFlagShadow;

/* A shadow video layer showing `resourceId`, rotated and cropped as a
 * portrait player shows a landscape picture. */
[[nodiscard]] protocol::DisplayLayerRecordV2 videoShadow(
    std::uint32_t id, std::uint32_t resourceId)
{
    auto record = region(id, 0, 8, 36, 64, 0, 65535);
    record.flags = shadowVideo;
    record.resourceId = resourceId;
    record.cropX = 2;
    record.cropY = 4;
    record.cropWidth = 60;
    record.cropHeight = 34;
    record.transform = protocol::displayLayerTransformRotate90 |
        protocol::displayLayerTransformFlipHorizontal;
    return record;
}

/* A version 2 list: the header, with `count` layers unless it says
 * otherwise, and the records. */
[[nodiscard]] std::vector<std::uint8_t> layerListV2(
    std::span<const protocol::DisplayLayerRecordV2> records,
    std::optional<std::uint32_t> count = std::nullopt,
    std::uint32_t magic = protocol::displayLayersMagicV2)
{
    std::vector<std::uint8_t> bytes;
    append(bytes, protocol::DisplayLayersHeader {
        .magic = magic,
        .scanoutId = protocol::primaryScanoutId,
        .layerCount = count.value_or(
            static_cast<std::uint32_t>(records.size())),
    });
    for (const auto& record : records)
        append(bytes, record);
    return bytes;
}

/* What the application is given for a version 2 list: its regions, in the
 * list's order, and none of its shadow layers. */
[[nodiscard]] std::vector<DisplayLayer> expectedRegions(
    std::span<const protocol::DisplayLayerRecordV2> records)
{
    std::vector<DisplayLayer> layers;
    for (const auto& record : records) {
        if (record.flags != 0)
            continue;
        layers.push_back({
            .id = record.id,
            .x = record.x,
            .y = record.y,
            .width = record.width,
            .height = record.height,
            .z = record.z,
            .alpha = alphaOf(record.alpha),
        });
    }
    return layers;
}

constexpr std::uint32_t layersContext = 7;
constexpr std::uint32_t virglContext = 8;
constexpr std::uint32_t virglResource = 20;
constexpr std::uint32_t blobResource = 30;

/* A guest with a display-layers context and a classic Virgl scanout that the
 * display takes as a Metal texture, and the device's guest memory and video
 * picture index when a case needs them. */
struct Guest {
    RecordingRenderer renderer;
    VirtioGpuDevice device;

    explicit Guest(VirtioGpuDevice::GuestMapper mapper = noGuestMappings,
        std::shared_ptr<const uml::video::VideoPictureIndex> pictures = {})
        : device {renderer, noGuestReads, std::move(mapper), 0,
              std::move(pictures)}
    {
        start();
    }

    void start()
    {
        require(answer(device,
                    createContext(layersContext,
                        protocol::displayLayersCapsetId)) ==
                GpuResponse::okNoData,
            "a display-layers context was refused");
        require(answer(device, createResource3d(virglResource)) ==
                GpuResponse::okNoData,
            "the scanout resource was refused");
        auto scanout =
            newRequest<protocol::GpuSetScanout>(GpuCommand::setScanout);
        scanout.rectangle = {
            .x = 0, .y = 0, .width = scanoutSize, .height = scanoutSize};
        scanout.scanoutId = protocol::primaryScanoutId;
        scanout.resourceId = virglResource;
        require(answer(device, bytesOf(scanout)) == GpuResponse::okNoData,
            "the scanout was refused");
    }

    /* Binds the scanout, or with no resource turns it off. */
    void setScanout(std::uint32_t resourceId)
    {
        auto scanout =
            newRequest<protocol::GpuSetScanout>(GpuCommand::setScanout);
        if (resourceId != protocol::invalidResourceId)
            scanout.rectangle = {
                .x = 0, .y = 0, .width = scanoutSize, .height = scanoutSize};
        scanout.scanoutId = protocol::primaryScanoutId;
        scanout.resourceId = resourceId;
        require(answer(device, bytesOf(scanout)) == GpuResponse::okNoData,
            "the scanout was refused");
    }

    /* Flushes the scanout and returns the layers the display was given. */
    [[nodiscard]] std::vector<DisplayLayer> flush(
        std::uint32_t resourceId = virglResource)
    {
        auto flush =
            newRequest<protocol::GpuResourceFlush>(GpuCommand::resourceFlush);
        flush.rectangle = {
            .x = 0, .y = 0, .width = scanoutSize, .height = scanoutSize};
        flush.resourceId = resourceId;
        const auto before = renderer.presentations;
        require(answer(device, bytesOf(flush)) == GpuResponse::okNoData,
            "a flush failed");
        require(renderer.presentations == before + 1U,
            "a flush was not presented as a Metal scanout");
        return renderer.lastPresentation.layers;
    }

    /* Flushes the scanout when the display takes no Metal scanout and
     * returns the layers given with the CPU frame. */
    [[nodiscard]] std::vector<DisplayLayer> flushReadBack()
    {
        renderer.metal = false;
        auto flush =
            newRequest<protocol::GpuResourceFlush>(GpuCommand::resourceFlush);
        flush.rectangle = {
            .x = 0, .y = 0, .width = scanoutSize, .height = scanoutSize};
        flush.resourceId = virglResource;
        const auto before = renderer.cpuFrames;
        require(answer(device, bytesOf(flush)) == GpuResponse::okNoData,
            "a read-back flush failed");
        require(renderer.cpuFrames == before + 1U,
            "a read-back flush gave the display no CPU frame");
        renderer.metal = true;
        return renderer.lastCpuFrameLayers;
    }

    [[nodiscard]] GpuResponse setLayers(
        std::span<const protocol::DisplayLayerRecord> records)
    {
        return answer(device, submit(layersContext, layerList(records)));
    }
};

void theCapsetFollowsTheRenderersCapsets()
{
    for (const bool venus : {true, false}) {
        RecordingRenderer renderer;
        renderer.venusOffered = venus;
        VirtioGpuDevice device {renderer, noGuestReads, noGuestMappings};
        const auto index = venus ? 3U : 2U;
        require(protocol::displayLayersCapsetIndex(venus) == index,
            "the capset's index did not follow the last renderer capset");
        require(device.config().capsetCount == index + 1U,
            "the capset count did not include the display-layers capset");

        auto information = newRequest<protocol::GpuGetCapsetInfo>(
            GpuCommand::getCapsetInfo);
        information.capsetIndex = index;
        const auto infoReply = device.process(bytesOf(information), false);
        protocol::GpuCapsetInfo info {};
        require(infoReply.size() == sizeof(info), "a capset info was short");
        std::memcpy(&info, infoReply.data(), sizeof(info));
        require(info.header.type ==
                    static_cast<std::uint32_t>(GpuResponse::okCapsetInfo) &&
                info.capsetId == protocol::displayLayersCapsetId &&
                info.maximumVersion == 2 && info.maximumSize == 8,
            "the capset info did not describe the display-layers capset");
        if (venus) {
            information.capsetIndex = protocol::venusCapsetIndex;
            std::memcpy(&info,
                device.process(bytesOf(information), false).data(),
                sizeof(info));
            require(info.capsetId == protocol::venusCapsetId,
                "the display-layers capset displaced Venus");
        }
        information.capsetIndex = index + 1U;
        std::memcpy(&info, device.process(bytesOf(information), false).data(),
            sizeof(info));
        require(info.capsetId == 0 && info.maximumSize == 0,
            "an index past the last capset named one");

        auto capset =
            newRequest<protocol::GpuGetCapset>(GpuCommand::getCapset);
        capset.capsetId = protocol::displayLayersCapsetId;
        for (const std::uint32_t version : {0U, 1U, 2U}) {
            capset.version = version;
            const auto reply = device.process(bytesOf(capset), false);
            require(replyHeader(reply).type ==
                        static_cast<std::uint32_t>(GpuResponse::okCapset) &&
                    reply.size() == sizeof(protocol::GpuControlHeader) + 8U,
                "the capset's data was not answered");
            protocol::DisplayLayersCapset data {};
            std::memcpy(&data,
                reply.data() + sizeof(protocol::GpuControlHeader),
                sizeof(data));
            require(data.version == 2 && data.maximumLayers == 16,
                "the capset did not carry its version and layer limit");
        }
        capset.version = 3;
        require(answer(device, bytesOf(capset)) ==
                GpuResponse::errorInvalidParameter,
            "a version past the capset's was answered");
        require(std::find(renderer.capsetQueries.begin(),
                    renderer.capsetQueries.end(),
                    protocol::displayLayersCapsetId) ==
                renderer.capsetQueries.end(),
            "the renderer was asked for the display-layers capset");
    }
}

void aDisplayLayersContextIsTheDevicesOwn()
{
    RecordingRenderer renderer;
    VirtioGpuDevice device {renderer, noGuestReads, noGuestMappings};
    require(answer(device, createContext(0, protocol::displayLayersCapsetId)) ==
            GpuResponse::errorInvalidParameter,
        "a display-layers context took the invalid ID");
    const auto create =
        createContext(layersContext, protocol::displayLayersCapsetId);
    require(answer(device, create) == GpuResponse::okNoData,
        "a display-layers context was refused");
    require(renderer.contextIds.empty(),
        "the renderer was handed a display-layers context");
    require(renderer.graphicsLedger().counts().contexts == 0,
        "the ledger was told of a display-layers context");

    /* An ID in use is refused whichever kind either context is. */
    require(answer(device, create) == GpuResponse::errorInvalidParameter,
        "a duplicate display-layers context was made");
    require(answer(device,
                createContext(layersContext, protocol::virgl2CapsetId)) ==
            GpuResponse::errorInvalidParameter,
        "a Virgl context took a display-layers context's ID");
    require(answer(device,
                createContext(virglContext, protocol::virgl2CapsetId)) ==
            GpuResponse::okNoData,
        "a Virgl context was refused");
    const auto onVirgl =
        createContext(virglContext, protocol::displayLayersCapsetId);
    require(answer(device, onVirgl) == GpuResponse::errorInvalidParameter,
        "a display-layers context took a Virgl context's ID");

    /* It holds no resource: the guest kernel associates a buffer the
     * composer imports on the context's file, to learn its resource ID, and
     * dissociates it when the handle closes, and both change nothing. An
     * attach still names a resource that exists. Nothing that needs a
     * renderer context accepts it. */
    require(answer(device, createResource3d(virglResource)) ==
            GpuResponse::okNoData,
        "a resource was refused");
    const auto association = [&](GpuCommand command, std::uint32_t resource) {
        auto request = newRequest<protocol::GpuContextResource>(command);
        request.header.contextId = layersContext;
        request.resourceId = resource;
        return answer(device, bytesOf(request));
    };
    const auto handedBefore = renderer.contextIds.size();
    const auto ledgerBefore = renderer.graphicsLedger().counts();
    for (int repeat = 0; repeat < 2; ++repeat) {
        require(association(GpuCommand::contextAttachResource,
                    virglResource) == GpuResponse::okNoData,
            "a display-layers context refused an imported buffer");
        require(association(GpuCommand::contextDetachResource,
                    virglResource) == GpuResponse::okNoData,
            "a display-layers context refused to let a buffer go");
    }
    require(association(GpuCommand::contextDetachResource, blobResource) ==
            GpuResponse::okNoData,
        "a display-layers context refused to let an unknown buffer go");
    require(association(GpuCommand::contextAttachResource, blobResource) ==
            GpuResponse::errorInvalidResource,
        "a display-layers context took a resource that does not exist");
    require(renderer.contextIds.size() == handedBefore &&
            renderer.graphicsLedger().counts() == ledgerBefore,
        "associating a buffer with a display-layers context reached the "
        "renderer or the ledger");
    auto blob = newRequest<protocol::GpuResourceCreateBlob>(
        GpuCommand::resourceCreateBlob);
    blob.header.contextId = layersContext;
    blob.resourceId = blobResource;
    blob.memory = protocol::blobMemoryHost3d;
    blob.size = 4096;
    require(answer(device, bytesOf(blob)) == GpuResponse::errorInvalidContext,
        "a display-layers context made a blob");
    auto transfer = newRequest<protocol::GpuTransferHost3d>(
        GpuCommand::transferToHost3d);
    transfer.header.contextId = layersContext;
    transfer.resourceId = virglResource;
    require(answer(device, bytesOf(transfer)) ==
            GpuResponse::errorInvalidContext,
        "a display-layers context transferred");

    /* A fenced submit's fence completes with its reply, on whichever ring the
     * guest named. */
    const std::array records {layer(1, 0, 0, 8, 8, 0, 65535)};
    constexpr std::size_t capacity = sizeof(protocol::GpuControlHeader);
    const auto fenced = device.processWithDeferredFence(
        submit(layersContext, layerList(records), protocol::gpuFlagFence, 41),
        false, 1, capacity);
    auto header = replyHeader(fenced.response);
    require(header.type == static_cast<std::uint32_t>(GpuResponse::okNoData) &&
            header.flags == protocol::gpuFlagFence && header.fenceId == 41 &&
            header.contextId == layersContext && !fenced.fence,
        "a fenced submit did not complete its fence with its reply");
    const auto ringed = device.processWithDeferredFence(
        submit(layersContext, layerList(records),
            protocol::gpuFlagFence | protocol::gpuFlagInfoRingIndex, 42, 3),
        false, 2, capacity);
    header = replyHeader(ringed.response);
    require(header.type == static_cast<std::uint32_t>(GpuResponse::okNoData) &&
            header.flags ==
                (protocol::gpuFlagFence | protocol::gpuFlagInfoRingIndex) &&
            header.fenceId == 42 && header.ringIndex == 3 && !ringed.fence,
        "a fence on a ring did not complete with its reply");

    const auto destroyed = device.processWithDeferredFence(
        contextCommand(GpuCommand::contextDestroy, layersContext), false, 0,
        capacity);
    require(replyHeader(destroyed.response).type ==
                static_cast<std::uint32_t>(GpuResponse::okNoData) &&
            destroyed.destroyedContextId == layersContext,
        "a display-layers context was not destroyed");
    require(answer(device, submit(layersContext, layerList(records))) ==
            GpuResponse::errorInvalidContext,
        "a destroyed display-layers context took a submit");
    require(answer(device,
                contextCommand(GpuCommand::contextDestroy, layersContext)) ==
            GpuResponse::errorInvalidContext,
        "a display-layers context was destroyed twice");
    require(!renderer.handed(layersContext),
        "the renderer was handed a display-layers context");
    require(renderer.handed(virglContext),
        "the Virgl context did not reach the renderer");
    require(renderer.graphicsLedger().counts().contexts == 1,
        "the ledger knew a context other than the Virgl one");
}

void aListReachesEveryPresentationUntilReplaced()
{
    Guest guest;
    require(guest.flush().empty(), "a guest that named no layer had some");

    const std::array first {
        layer(11, -4, 10, 20, 30, 1, 65535),
        layer(12, 40, 50, 100, 8, 0, 0),
    };
    require(guest.setLayers(first) == GpuResponse::okNoData,
        "a valid list was refused");
    require(guest.flush() == expected(first),
        "the next presentation did not carry the list");
    require(guest.flush() == expected(first),
        "a later presentation lost the list");
    require(guest.renderer.lastPresentation.layers[0].alpha == 1.0F &&
            guest.renderer.lastPresentation.layers[1].alpha == 0.0F,
        "alpha did not span 0.0 to 1.0");

    /* A blob scanout that the display takes as its own texture carries it
     * too. */
    require(answer(guest.device,
                createContext(virglContext, protocol::virgl2CapsetId)) ==
            GpuResponse::okNoData,
        "a Virgl context was refused");
    auto blob = newRequest<protocol::GpuResourceCreateBlob>(
        GpuCommand::resourceCreateBlob);
    blob.header.contextId = virglContext;
    blob.resourceId = blobResource;
    blob.memory = protocol::blobMemoryHost3d;
    blob.size = static_cast<std::uint64_t>(scanoutSize) * scanoutSize *
        protocol::gpuBytesPerPixel;
    require(answer(guest.device, bytesOf(blob)) == GpuResponse::okNoData,
        "a blob was refused");
    auto scanout =
        newRequest<protocol::GpuSetScanoutBlob>(GpuCommand::setScanoutBlob);
    scanout.rectangle = {
        .x = 0, .y = 0, .width = scanoutSize, .height = scanoutSize};
    scanout.scanoutId = protocol::primaryScanoutId;
    scanout.resourceId = blobResource;
    scanout.width = scanoutSize;
    scanout.height = scanoutSize;
    scanout.format =
        static_cast<std::uint32_t>(protocol::GpuFormat::b8g8r8a8Unorm);
    scanout.strides[0] = scanoutSize * protocol::gpuBytesPerPixel;
    require(answer(guest.device, bytesOf(scanout)) == GpuResponse::okNoData,
        "a blob scanout was refused");
    require(guest.flush(blobResource) == expected(first),
        "a blob scanout's presentation did not carry the list");
    require(guest.renderer.lastPresentation.texture == blobTexture,
        "the blob scanout was not presented as its own texture");

    const std::array second {
        layer(13, 0, 0, scanoutSize, scanoutSize, 5, 32768)};
    require(guest.setLayers(second) == GpuResponse::okNoData,
        "a replacing list was refused");
    require(guest.flush(blobResource) == expected(second),
        "a list did not replace the one before it");
    require(guest.renderer.lastPresentation.layers[0].alpha ==
            alphaOf(32768),
        "alpha was not scaled from 65535ths");

    std::array<protocol::DisplayLayerRecord, protocol::maximumDisplayLayers>
        longest {};
    for (std::uint32_t index = 0; index < longest.size(); ++index)
        longest[index] = layer(100 + index, 1, 2, 3, 4, index, 65535);
    require(guest.setLayers(longest) == GpuResponse::okNoData,
        "a list of the most layers was refused");
    require(guest.flush(blobResource) == expected(longest),
        "a list of the most layers did not reach the presentation");

    require(guest.setLayers({}) == GpuResponse::okNoData,
        "an empty list was refused");
    require(guest.flush(blobResource).empty(), "an empty list did not clear");
    require(!guest.renderer.handed(layersContext),
        "the renderer was handed a display-layers context");
}

void aReadBackFrameCarriesTheList()
{
    Guest guest;
    require(guest.flushReadBack().empty(),
        "a read-back frame of a guest that named no layer had some");
    const std::array records {layer(21, 0, 8, 64, 16, 0, 65535)};
    require(guest.setLayers(records) == GpuResponse::okNoData,
        "a valid list was refused");
    require(guest.flushReadBack() == expected(records),
        "a read-back frame did not carry the list");
    require(guest.flush() == expected(records),
        "a Metal presentation after a read-back lost the list");
    require(guest.setLayers({}) == GpuResponse::okNoData,
        "an empty list was refused");
    require(guest.flushReadBack().empty(),
        "a read-back frame kept a replaced list");
}

void aMalformedListIsRefusedAndChangesNothing()
{
    Guest guest;
    const std::array kept {
        layer(21, 0, 0, 16, 16, 0, 65535),
        layer(22, 8, 8, 16, 16, 1, 1000),
    };
    require(guest.setLayers(kept) == GpuResponse::okNoData,
        "a valid list was refused");

    const auto refused = [&](const std::vector<std::uint8_t>& commands,
                             const char* what) {
        require(answer(guest.device, submit(layersContext, commands)) ==
                GpuResponse::errorInvalidParameter,
            what);
        require(guest.flush() == expected(kept), what);
    };
    const std::array one {layer(31, 0, 0, 4, 4, 0, 65535)};

    refused(layerList(one, protocol::primaryScanoutId,
                protocol::displayLayersMagic + 1U),
        "a list with the wrong magic changed the list");
    refused(layerList(one, protocol::primaryScanoutId + 1U),
        "a list for an unknown scanout changed the list");
    refused(layerList(one, protocol::primaryScanoutId,
                protocol::displayLayersMagic, 2),
        "a list shorter than its count changed the list");
    refused(layerList(one, protocol::primaryScanoutId,
                protocol::displayLayersMagic, 0),
        "a list longer than its count changed the list");
    auto padded = layerList(one);
    padded.insert(padded.end(), 4, 0);
    refused(padded, "a list with a trailing word changed the list");
    auto headerOnly = layerList({});
    headerOnly.resize(headerOnly.size() - 4U);
    refused(headerOnly, "a list shorter than its header changed the list");
    refused({}, "an empty submit changed the list");

    std::array<protocol::DisplayLayerRecord,
        protocol::maximumDisplayLayers + 1U>
        tooMany {};
    for (auto& record : tooMany)
        record = layer(40, 0, 0, 4, 4, 0, 65535);
    refused(layerList(tooMany), "a list of too many layers changed the list");

    auto flagged = one;
    flagged[0].flags = 1;
    refused(layerList(flagged), "a layer with a flag changed the list");
    auto narrow = one;
    narrow[0].width = 0;
    refused(layerList(narrow), "a layer of no width changed the list");
    auto flat = one;
    flat[0].height = 0;
    refused(layerList(flat), "a layer of no height changed the list");
    auto bright = one;
    bright[0].alpha = protocol::maximumDisplayLayerAlpha + 1U;
    refused(layerList(bright), "a layer past full alpha changed the list");
    /* A bad second layer refuses the whole list. */
    const std::array partlyBad {
        layer(32, 0, 0, 4, 4, 0, 65535),
        layer(33, 0, 0, 0, 4, 1, 65535),
    };
    refused(layerList(partlyBad), "a list with one bad layer changed the list");
}

/* Android's composer turns its plane off when nothing of its own is left on a
 * display that is on, as while its Home, which the application draws, is there
 * and SystemUI is not yet. No flush carries the list then. */
void layersAloneAreShownWithoutAScanout()
{
    Guest guest;
    auto& display = guest.renderer;
    const std::array home {layer(0xC000, 0, 0, 16, 16, 0, 65535)};
    const std::array moved {layer(0xC000, 0, 4, 16, 12, 0, 65535)};
    require(guest.flush().empty() && display.scanoutActive,
        "the guest's display is not on");

    auto cleared = display.clears;
    require(guest.setLayers(home) == GpuResponse::okNoData,
        "a list was refused");
    require(display.clears == cleared, "a list was shown before its frame");
    guest.setScanout(protocol::invalidResourceId);
    require(display.clears == cleared + 1U &&
            display.clearedLayers == expected(home) && display.scanoutActive,
        "layers left alone were not shown");

    /* Every further frame is a list and nothing else. */
    require(guest.setLayers(moved) == GpuResponse::okNoData,
        "a list was refused");
    require(display.clears == cleared + 2U &&
            display.clearedLayers == expected(moved),
        "a layer that moved alone was not shown");
    /* The frame after them follows its list. */
    require(guest.setLayers({}) == GpuResponse::okNoData,
        "an empty list was refused");
    require(display.clears == cleared + 2U &&
            display.clearsUnlessFollowed == 1U && display.scanoutActive,
        "layers that went were cleared before the frame after them");

    /* The guest has a picture of its own again. */
    require(guest.setLayers(home) == GpuResponse::okNoData,
        "a list was refused");
    cleared = display.clears;
    guest.setScanout(virglResource);
    require(guest.setLayers(moved) == GpuResponse::okNoData,
        "a list was refused");
    require(display.clears == cleared, "a list was shown before its frame");
    require(guest.flush() == expected(moved), "the frame lost its layers");

    /* The guest's last picture goes and its layers stay as they are: it has no
     * new list to send. */
    guest.setScanout(protocol::invalidResourceId);
    require(display.clears == cleared + 1U &&
            display.clearedLayers == expected(moved) && display.scanoutActive,
        "layers that did not change went with the guest's last picture");

    /* A display that goes off names no layer first: nothing shows. */
    guest.setScanout(virglResource);
    require(guest.setLayers({}) == GpuResponse::okNoData,
        "an empty list was refused");
    guest.setScanout(protocol::invalidResourceId);
    require(!display.scanoutActive && display.clearedLayers.empty(),
        "a display that is off shows layers");

    /* It comes on with its layers alone, and goes off from there. */
    require(guest.setLayers(home) == GpuResponse::okNoData,
        "a list was refused");
    guest.setScanout(protocol::invalidResourceId);
    require(display.scanoutActive && display.clearedLayers == expected(home),
        "layers left alone were not shown again");
    require(guest.setLayers({}) == GpuResponse::okNoData,
        "an empty list was refused");
    guest.setScanout(protocol::invalidResourceId);
    require(!display.scanoutActive && display.clearedLayers.empty(),
        "a display that goes off from layers alone still shows them");
}

void aResetEndsTheContextsAndTheList()
{
    Guest guest;
    const std::array records {layer(51, 1, 1, 10, 10, 0, 65535)};
    require(guest.setLayers(records) == GpuResponse::okNoData,
        "a valid list was refused");
    require(guest.flush() == expected(records), "the list was not presented");

    guest.device.reset();
    require(guest.setLayers(records) == GpuResponse::errorInvalidContext,
        "a display-layers context outlived the reset");
    /* The reset guest starts again with the same IDs. */
    guest.start();
    require(guest.flush().empty(), "the list outlived the reset");
    require(guest.setLayers(records) == GpuResponse::okNoData,
        "the new guest's list was refused");
    require(guest.flush() == expected(records),
        "the new guest's list was not presented");
}

/* A version 2 list carries its regions to every presentation as a version 1
 * list does; its shadow video layers, which the guest draws itself, count
 * toward the limit and are looked up, but never reach the application. A
 * version 1 list still replaces a version 2 one. */
void aVersion2ListKeepsItsShadowLayersFromTheApplication()
{
    Guest guest;
    const std::array records {
        region(11, -4, 10, 20, 30, 1, 65535),
        videoShadow(0x80000001U, virglResource),
        region(12, 40, 50, 100, 8, 2, 0),
    };
    require(answer(guest.device, submit(layersContext, layerListV2(records))) ==
            GpuResponse::okNoData,
        "a valid version 2 list was refused");
    require(guest.flush() == expectedRegions(records),
        "a presentation did not carry the version 2 list's regions alone");
    require(guest.flushReadBack() == expectedRegions(records),
        "a read-back frame did not carry the version 2 list's regions alone");

    const std::array shadowOnly {videoShadow(0x80000002U, virglResource)};
    require(answer(guest.device,
                submit(layersContext, layerListV2(shadowOnly))) ==
            GpuResponse::okNoData,
        "a list of a shadow layer alone was refused");
    require(guest.flush().empty(), "a shadow layer reached the application");

    const std::array v1 {layer(13, 0, 0, 8, 8, 0, 65535)};
    require(guest.setLayers(v1) == GpuResponse::okNoData,
        "a version 1 list after a version 2 one was refused");
    require(guest.flush() == expected(v1),
        "a version 1 list did not replace a version 2 one");

    std::array<protocol::DisplayLayerRecordV2, protocol::maximumDisplayLayers>
        longest {};
    for (std::uint32_t index = 0; index < longest.size(); ++index) {
        longest[index] = index % 2 == 0
            ? region(100 + index, 1, 2, 3, 4, index, 65535)
            : videoShadow(0x80000100U + index, virglResource);
    }
    require(answer(guest.device, submit(layersContext, layerListV2(longest))) ==
            GpuResponse::okNoData,
        "a version 2 list of the most layers was refused");
    require(guest.flush() == expectedRegions(longest),
        "a version 2 list of the most layers lost a region");

    /* The scanout resource has no guest backing, so every lookup says so. */
    const auto& lookups = guest.device.videoShadowLookups();
    require(lookups.lookups == 10 && lookups.noBacking == 10 &&
            lookups.hits == 0,
        "the shadow layers were not each looked up once");
    require(!guest.renderer.handed(layersContext),
        "the renderer was handed a display-layers context");
}

/* Every case the version 2 contract refuses changes neither the list nor the
 * lookups, and neither does a list that holds one along with valid
 * layers. */
void aMalformedVersion2ListIsRefusedAndChangesNothing()
{
    Guest guest;
    const std::array kept {
        region(21, 0, 0, 16, 16, 0, 65535),
        videoShadow(0x80000021U, virglResource),
    };
    require(answer(guest.device, submit(layersContext, layerListV2(kept))) ==
            GpuResponse::okNoData,
        "a valid version 2 list was refused");
    const auto lookups = guest.device.videoShadowLookups();
    require(lookups.lookups == 1, "the shadow layer was not looked up");

    const auto refused = [&](const std::vector<std::uint8_t>& commands,
                             const char* what) {
        require(answer(guest.device, submit(layersContext, commands)) ==
                GpuResponse::errorInvalidParameter,
            what);
        require(guest.flush() == expectedRegions(kept), what);
        require(guest.device.videoShadowLookups() == lookups, what);
    };
    const auto refusedLayer = [&](const protocol::DisplayLayerRecordV2& record,
                                  const char* what) {
        const std::array list {videoShadow(0x80000022U, virglResource), record};
        refused(layerListV2(list), what);
    };

    auto shadow = videoShadow(0x80000031U, virglResource);
    shadow.flags = protocol::displayLayerFlagShadow;
    refusedLayer(shadow, "a shadow layer that shows no video was accepted");
    shadow.flags = protocol::displayLayerFlagVideo;
    refusedLayer(shadow, "a video layer for the host to show was accepted");
    for (const std::uint32_t undefined : {1U << 2U, 1U << 31U}) {
        shadow.flags = shadowVideo | undefined;
        refusedLayer(shadow, "a shadow layer with an undefined flag was accepted");
        shadow.flags = undefined;
        refusedLayer(shadow, "a layer with only an undefined flag was accepted");
    }
    shadow = videoShadow(0x80000032U, protocol::invalidResourceId);
    refusedLayer(shadow, "a video layer that names no resource was accepted");
    shadow = videoShadow(0x80000033U, virglResource);
    shadow.transform = 1U << 3U;
    refusedLayer(shadow, "an undefined transform bit was accepted");
    shadow = videoShadow(0x80000034U, virglResource);
    shadow.width = 0;
    refusedLayer(shadow, "a shadow layer of no width was accepted");
    shadow = videoShadow(0x80000035U, virglResource);
    shadow.height = 0;
    refusedLayer(shadow, "a shadow layer of no height was accepted");
    shadow = videoShadow(0x80000036U, virglResource);
    shadow.alpha = protocol::maximumDisplayLayerAlpha + 1U;
    refusedLayer(shadow, "a shadow layer past full alpha was accepted");

    /* A region names nothing beyond the version 1 fields. */
    using Field = std::uint32_t protocol::DisplayLayerRecordV2::*;
    for (const Field field : {&protocol::DisplayLayerRecordV2::resourceId,
             &protocol::DisplayLayerRecordV2::cropX,
             &protocol::DisplayLayerRecordV2::cropY,
             &protocol::DisplayLayerRecordV2::cropWidth,
             &protocol::DisplayLayerRecordV2::cropHeight,
             &protocol::DisplayLayerRecordV2::transform}) {
        auto named = region(41, 0, 0, 4, 4, 0, 65535);
        named.*field = 1;
        refusedLayer(named, "a region with a version 2 field was accepted");
    }

    /* The records are the size the magic says. */
    const std::array v1 {layer(51, 0, 0, 4, 4, 0, 65535)};
    refused(layerList(v1, protocol::primaryScanoutId,
                protocol::displayLayersMagicV2),
        "a version 2 list of version 1 records was accepted");
    const std::array one {videoShadow(0x80000051U, virglResource)};
    refused(layerListV2(one, std::nullopt, protocol::displayLayersMagic),
        "a version 1 list of version 2 records was accepted");
    refused(layerListV2(one, 2), "a version 2 list shorter than its count was accepted");
    refused(layerListV2(one, 0), "a version 2 list longer than its count was accepted");
    auto padded = layerListV2(one);
    padded.insert(padded.end(), 4, 0);
    refused(padded, "a version 2 list with a trailing word was accepted");

    /* A version 1 list still has no flags, shadow included. */
    auto flagged = v1;
    flagged[0].flags = shadowVideo;
    refused(layerList(flagged), "a version 1 layer with a flag was accepted");

    std::array<protocol::DisplayLayerRecordV2,
        protocol::maximumDisplayLayers + 1U>
        tooMany {};
    for (std::uint32_t index = 0; index < tooMany.size(); ++index)
        tooMany[index] = videoShadow(0x80000060U + index, virglResource);
    refused(layerListV2(tooMany),
        "a list of too many layers counting shadow ones was accepted");
}

/* Reads what the device prints to stderr while `work` runs. The pipe holds
 * far more than the few summary lines a case prints. */
template<typename Work>
[[nodiscard]] std::string standardErrorOf(Work&& work)
{
    std::array<int, 2> pipe {-1, -1};
    require(::pipe(pipe.data()) == 0, "a pipe could not be made");
    std::fflush(stderr);
    const int saved = ::dup(STDERR_FILENO);
    require(saved >= 0 && ::dup2(pipe[1], STDERR_FILENO) >= 0,
        "stderr could not be captured");
    ::close(pipe[1]);
    work();
    std::fflush(stderr);
    ::dup2(saved, STDERR_FILENO);
    ::close(saved);
    require(::fcntl(pipe[0], F_SETFL, O_NONBLOCK) == 0,
        "the pipe could not be made nonblocking");
    std::string text;
    std::array<char, 4096> buffer {};
    for (;;) {
        const auto count = ::read(pipe[0], buffer.data(), buffer.size());
        if (count <= 0)
            break;
        text.append(buffer.data(), static_cast<std::size_t>(count));
    }
    ::close(pipe[0]);
    return text;
}

[[nodiscard]] std::size_t occurrences(
    std::string_view text, std::string_view word)
{
    std::size_t count = 0;
    for (auto at = text.find(word); at != std::string_view::npos;
         at = text.find(word, at + word.size()))
        ++count;
    return count;
}

/* Guest memory both devices map: 32 pages, every one valid. */
struct GuestMemory {
    static constexpr std::size_t page = 4096;
    std::vector<std::uint8_t> bytes = std::vector<std::uint8_t>(32 * page);

    [[nodiscard]] std::span<std::uint8_t> map(
        std::uint64_t address, std::size_t length)
    {
        if (address > bytes.size() || length > bytes.size() - address)
            return {};
        return std::span(bytes).subspan(address, length);
    }
};

/* Attaches `pages` to a resource as its backing, one entry a page. */
[[nodiscard]] std::vector<std::uint8_t> attachBacking(
    std::uint32_t resourceId, std::initializer_list<std::uint64_t> pages)
{
    auto attach = newRequest<protocol::GpuAttachBacking>(
        GpuCommand::resourceAttachBacking);
    attach.resourceId = resourceId;
    attach.entryCount = static_cast<std::uint32_t>(pages.size());
    auto bytes = bytesOf(attach);
    for (const auto page : pages) {
        append(bytes, protocol::GpuMemoryEntry {
            .address = page,
            .length = static_cast<std::uint32_t>(GuestMemory::page),
            .padding = 0,
        });
    }
    return bytes;
}

[[nodiscard]] std::vector<std::uint8_t> resourceCommand(
    GpuCommand command, std::uint32_t resourceId)
{
    auto reference = newRequest<protocol::GpuResourceReference>(command);
    reference.resourceId = resourceId;
    return bytesOf(reference);
}

[[nodiscard]] uml::video::DecodedPicture picture(std::uint64_t sequence)
{
    return {
        .stream = 3,
        .sequence = sequence,
        .timestamp = sequence * 33U,
        .width = 64,
        .height = 64,
        .format = VIRTIO_VIDEO_FORMAT_NV12,
    };
}

/* A shadow video layer resolves its resource to the first page of the
 * resource's backing, whether a Virgl or a 2D resource, and that page to the
 * picture the decoder last wrote there. A lookup that cannot is counted by
 * why: no resource, no guest backing (a host blob, or nothing attached), or
 * no picture at that page. The device prints a summary every 300 lookups and
 * at a reset, which starts the counts again. */
void aShadowVideoLayerIsLookedUpByItsBacking()
{
    constexpr auto page = GuestMemory::page;
    constexpr std::uint32_t virgl = 40;
    constexpr std::uint32_t plain = 41;
    constexpr std::uint32_t blob = 42;
    constexpr std::uint32_t unknown = 43;
    constexpr std::uint32_t bare = 44;
    GuestMemory memory;
    auto pictures = std::make_shared<uml::video::VideoPictureIndex>();
    RecordingRenderer renderer;
    VirtioGpuDevice device {renderer, noGuestReads,
        [&memory](std::uint64_t address, std::size_t length) {
            return memory.map(address, length);
        },
        0, pictures};
    const auto ok = [&](const std::vector<std::uint8_t>& request,
                        const char* what) {
        require(answer(device, request) == GpuResponse::okNoData, what);
    };
    ok(createContext(layersContext, protocol::displayLayersCapsetId),
        "a display-layers context was refused");
    ok(createContext(virglContext, protocol::virgl2CapsetId),
        "a Virgl context was refused");
    ok(createResource3d(virgl), "a Virgl resource was refused");
    ok(createResource3d(bare), "a Virgl resource was refused");
    auto create2d = newRequest<protocol::GpuResourceCreate2d>(
        GpuCommand::resourceCreate2d);
    create2d.resourceId = plain;
    create2d.format =
        static_cast<std::uint32_t>(protocol::GpuFormat::b8g8r8a8Unorm);
    create2d.width = 16;
    create2d.height = 16;
    ok(bytesOf(create2d), "a 2D resource was refused");
    auto createBlob = newRequest<protocol::GpuResourceCreateBlob>(
        GpuCommand::resourceCreateBlob);
    createBlob.header.contextId = virglContext;
    createBlob.resourceId = blob;
    createBlob.memory = protocol::blobMemoryHost3d;
    createBlob.size = 4096;
    ok(bytesOf(createBlob), "a blob was refused");
    ok(attachBacking(virgl, {5 * page, 9 * page}),
        "a Virgl resource's backing was refused");
    ok(attachBacking(plain, {7 * page}), "a 2D resource's backing was refused");

    pictures->record(5 * page, picture(1));
    pictures->record(9 * page, picture(2));
    const auto look = [&](std::initializer_list<std::uint32_t> resources) {
        std::vector<protocol::DisplayLayerRecordV2> records;
        for (const auto resource : resources)
            records.push_back(videoShadow(0x80000000U + resource, resource));
        ok(submit(layersContext, layerListV2(records)),
            "a list of shadow layers was refused");
    };
    const auto& lookups = device.videoShadowLookups();
    look({virgl, plain, blob, unknown, bare});
    require(lookups == VideoShadowLookups {.lookups = 5, .hits = 1,
                           .unknownResource = 1, .noBacking = 2,
                           .notDecoded = 1},
        "the lookups were not counted by their outcome");

    /* Once the decoder writes the 2D resource's first page, it is found. */
    pictures->record(7 * page, picture(3));
    look({plain});
    require(lookups.hits == 2 && lookups.notDecoded == 1,
        "a picture written at a resource's first page was not found");
    /* A detached backing is no backing, and backing attached again is found
     * by its own first page. */
    ok(resourceCommand(GpuCommand::resourceDetachBacking, virgl),
        "a backing was not detached");
    look({virgl});
    require(lookups.noBacking == 3, "a detached backing was still looked up");
    ok(attachBacking(virgl, {9 * page, 5 * page}),
        "a backing was not attached again");
    look({virgl});
    require(lookups.hits == 3, "a backing attached again was not looked up");
    ok(resourceCommand(GpuCommand::resourceUnref, plain),
        "a resource was not released");
    look({plain});
    require(lookups.unknownResource == 2,
        "a released resource was still looked up");
    require(lookups == VideoShadowLookups {.lookups = 9, .hits = 3,
                           .unknownResource = 2, .noBacking = 3,
                           .notDecoded = 1},
        "the lookups did not add up");

    /* A summary every 300 lookups, and none at a reset that follows one. */
    const auto printed = standardErrorOf([&] {
        while (lookups.lookups < 299)
            look({virgl});
        require(lookups.lookups == 299, "a lookup was lost");
    });
    require(printed.empty(), "a summary came before 300 lookups");
    const auto summary = standardErrorOf([&] {
        look({virgl});
        device.reset();
    });
    require(summary ==
            "Display layers: video shadow 300 lookups, 294 hits (98%), "
            "misses: 2 unknown resource, 3 no backing, 1 not decoded\n",
        "the 300th lookup did not print its summary alone");
    require(lookups == VideoShadowLookups {}, "a reset kept the lookups");

    /* A reset reports the lookups since the last summary. */
    ok(createContext(layersContext, protocol::displayLayersCapsetId),
        "a display-layers context was refused after the reset");
    const auto atReset = standardErrorOf([&] {
        look({unknown});
        device.reset();
        device.reset();
    });
    require(occurrences(atReset, "Display layers: video shadow") == 1 &&
            atReset.find("1 lookups, 0 hits (0%), misses: 1 unknown resource") !=
                std::string::npos,
        "a reset did not report the lookups since the last summary once");
}

void theSummaryNamesEachKindOfMiss()
{
    require(videoShadowSummary({}) ==
            "Display layers: video shadow 0 lookups, 0 hits (0%)",
        "an empty summary was wrong");
    require(videoShadowSummary({.lookups = 300, .hits = 297, .notDecoded = 3}) ==
            "Display layers: video shadow 300 lookups, 297 hits (99%), "
            "misses: 3 not decoded",
        "a summary with one kind of miss was wrong");
    require(videoShadowSummary({.lookups = 10, .hits = 10}) ==
            "Display layers: video shadow 10 lookups, 10 hits (100%)",
        "a summary without misses was wrong");
}

/* The decoder of the end-to-end case: every packet is one 64x64 picture. */
class OnePictureDecoder final : public uml::platform::VideoDecoder {
public:
    void inspect(std::span<const std::uint8_t>) override { format_ = size; }
    void submit(std::span<const std::uint8_t>, std::uint64_t timestamp) override
    {
        format_ = size;
        uml::platform::DecodedVideoFrame frame;
        frame.format = size;
        frame.timestamp = timestamp;
        frame.luma.assign(std::size_t {64} * 64, 0x51);
        frame.chroma.assign(std::size_t {64} * 32, 0x80);
        frames_.push_back(std::move(frame));
    }
    void drain() override {}
    void discard() override { frames_.clear(); }
    std::vector<uml::platform::DecodedVideoFrame> takeFrames() override
    {
        return std::exchange(frames_, {});
    }
    [[nodiscard]] uml::platform::VideoFormat format() const noexcept override
    {
        return format_;
    }
    void requestOutputLayout(uml::platform::VideoPixelLayout) override {}

private:
    static constexpr uml::platform::VideoFormat size {64, 64, 8};
    uml::platform::VideoFormat format_;
    std::vector<uml::platform::DecodedVideoFrame> frames_;
};

/* The video decoder and the GPU device on the same guest memory, sharing the
 * picture index as the runtime makes them: the picture the decoder writes
 * into a capture buffer is the one a shadow video layer finds through a GPU
 * resource backed by the same pages, and a resource backed elsewhere finds
 * none. */
void aDecodedPictureMatchesItsVideoLayer()
{
    constexpr auto page = GuestMemory::page;
    constexpr std::uint32_t stream = 5;
    constexpr std::uint32_t shown = 60;
    constexpr std::uint32_t other = 61;
    GuestMemory memory;
    auto pictures = std::make_shared<uml::video::VideoPictureIndex>();
    const auto mapper = [&memory](std::uint64_t address, std::size_t length) {
        return memory.map(address, length);
    };

    uml::video::VirtioVideoDevice video(
        {{uml::platform::VideoCodec::h264, uml::platform::VideoProfile::h264High,
            4096, 2304, 51, 8}},
        [](uml::platform::VideoCodec) {
            return std::make_unique<OnePictureDecoder>();
        },
        pictures);
    video.setGuestMapper(mapper);
    std::uint64_t requestId = 1;
    const auto send = [&](const std::vector<std::uint8_t>& request) {
        return video.processQueue(0, requestId++, request, 16384);
    };
    const auto videoOk = [&](const std::vector<std::uint8_t>& request,
                             const char* what) {
        const auto result = send(request);
        virtio_video_cmd_hdr reply {};
        require(result.response.size() >= sizeof(reply), what);
        std::memcpy(&reply, result.response.data(), sizeof(reply));
        require(reply.type == VIRTIO_VIDEO_RESP_OK_NODATA, what);
    };
    virtio_video_stream_create create {};
    create.hdr = {VIRTIO_VIDEO_CMD_STREAM_CREATE, stream};
    create.coded_format = VIRTIO_VIDEO_FORMAT_H264;
    videoOk(bytesOf(create), "the video stream was refused");
    virtio_video_set_params params {};
    params.hdr = {VIRTIO_VIDEO_CMD_SET_PARAMS, stream};
    params.params.queue_type = VIRTIO_VIDEO_QUEUE_TYPE_OUTPUT;
    params.params.format = VIRTIO_VIDEO_FORMAT_NV12;
    params.params.frame_width = 64;
    params.params.frame_height = 64;
    videoOk(bytesOf(params), "the capture format was refused");
    const auto attach = [&](std::uint32_t queue, std::uint32_t resource,
                            std::initializer_list<virtio_video_resource_sg_entry>
                                planes) {
        auto request = bytesOf(virtio_video_resource_attach {
            VIRTIO_VIDEO_CMD_RESOURCE_ATTACH, stream, queue, resource});
        for (const auto& plane : planes) {
            append(request, std::uint32_t {1});
            append(request, std::uint32_t {0});
            append(request, plane);
        }
        videoOk(request, "a video buffer was refused");
    };
    std::memcpy(memory.bytes.data(), "packet", 5);
    attach(VIRTIO_VIDEO_QUEUE_TYPE_INPUT, 1, {{0, 5, 0}});
    /* An NV12 buffer in one allocation, as a gralloc buffer the decoder
     * imports is: the chroma plane follows the luma plane. */
    attach(VIRTIO_VIDEO_QUEUE_TYPE_OUTPUT, 2,
        {{8 * page, 4096, 0}, {9 * page, 2048, 0}});
    const auto queue = [&](std::uint32_t queueType, std::uint32_t resource,
                           std::uint32_t size, std::uint64_t timestamp) {
        virtio_video_resource_queue request {};
        request.cmd_type = VIRTIO_VIDEO_CMD_RESOURCE_QUEUE;
        request.stream_id = stream;
        request.queue_type = queueType;
        request.resource_id = resource;
        request.timestamp = timestamp;
        request.data_sizes[0] = size;
        return send(bytesOf(request));
    };
    (void)queue(VIRTIO_VIDEO_QUEUE_TYPE_OUTPUT, 2, 0, 0);
    (void)queue(VIRTIO_VIDEO_QUEUE_TYPE_INPUT, 1, 5, 4242);
    require(memory.bytes[8 * page] == 0x51 && memory.bytes[9 * page] == 0x80,
        "the decoder did not write its picture into guest memory");

    RecordingRenderer renderer;
    VirtioGpuDevice gpu {renderer, noGuestReads, mapper, 0, pictures};
    for (const auto& request : {
             createContext(layersContext, protocol::displayLayersCapsetId),
             createResource3d(shown),
             createResource3d(other),
             attachBacking(shown, {8 * page, 9 * page}),
             attachBacking(other, {12 * page, 13 * page}),
         }) {
        require(answer(gpu, request) == GpuResponse::okNoData,
            "the GPU guest could not be set up");
    }
    const std::array records {
        videoShadow(0x80000001U, shown),
        videoShadow(0x80000002U, other),
    };
    require(answer(gpu, submit(layersContext, layerListV2(records))) ==
            GpuResponse::okNoData,
        "the video layers were refused");
    require(gpu.videoShadowLookups() == VideoShadowLookups {.lookups = 2,
                                            .hits = 1, .notDecoded = 1},
        "the decoded picture did not match its video layer alone");
    require(pictures->find(8 * page) ==
            uml::video::DecodedPicture {.stream = stream, .sequence = 1,
                .timestamp = 4242, .width = 64, .height = 64,
                .format = VIRTIO_VIDEO_FORMAT_NV12},
        "the index did not hold the decoder's picture");

    /* The stream's end takes its picture away from the layer. */
    videoOk(bytesOf(virtio_video_stream_destroy {
                {VIRTIO_VIDEO_CMD_STREAM_DESTROY, stream}}),
        "the video stream was not destroyed");
    require(answer(gpu, submit(layersContext, layerListV2(records))) ==
            GpuResponse::okNoData,
        "the video layers were refused");
    require(gpu.videoShadowLookups().notDecoded == 3,
        "a destroyed stream's picture was still found");
    (void)standardErrorOf([&] { gpu.reset(); });
}


/* A host that shows decoded video itself (its picture index says so) offers
 * version 3, and takes a version 2 record whose flags are video alone as a
 * layer it shows: the list carries it in its place, with the image of the
 * picture the decoder last wrote into the layer's resource and the record's
 * crop moved to where the picture starts in that image. Showing a picture
 * lets the stream's older images go. A layer whose picture is not known
 * keeps its last one until a list leaves the layer out or the device resets,
 * and a list refused for another record changes neither. */
void aHostThatShowsVideoTakesItsVideoLayers()
{
    constexpr auto page = GuestMemory::page;
    constexpr std::uint32_t video = 50;
    GuestMemory memory;
    auto pictures = std::make_shared<uml::video::VideoPictureIndex>(true);
    Guest guest {[&memory](std::uint64_t address, std::size_t length) {
                     return memory.map(address, length);
                 },
        pictures};

    auto information =
        newRequest<protocol::GpuGetCapsetInfo>(GpuCommand::getCapsetInfo);
    information.capsetIndex = protocol::displayLayersCapsetIndex(true);
    protocol::GpuCapsetInfo info {};
    std::memcpy(&info,
        guest.device.process(bytesOf(information), false).data(),
        sizeof(info));
    require(info.capsetId == protocol::displayLayersCapsetId &&
            info.maximumVersion == 3,
        "a host that shows video did not offer version 3");
    auto capset = newRequest<protocol::GpuGetCapset>(GpuCommand::getCapset);
    capset.capsetId = protocol::displayLayersCapsetId;
    capset.version = 3;
    const auto reply = guest.device.process(bytesOf(capset), false);
    protocol::DisplayLayersCapset data {};
    require(reply.size() == sizeof(protocol::GpuControlHeader) + sizeof(data),
        "version 3 of the capset was not answered");
    std::memcpy(&data, reply.data() + sizeof(protocol::GpuControlHeader),
        sizeof(data));
    require(data.version == 3, "the capset did not carry version 3");
    capset.version = 4;
    require(answer(guest.device, bytesOf(capset)) ==
            GpuResponse::errorInvalidParameter,
        "a version past 3 was answered");

    const auto setUp = [&] {
        require(answer(guest.device, createResource3d(video)) ==
                    GpuResponse::okNoData &&
                answer(guest.device, attachBacking(video, {5 * page, 6 * page})) ==
                    GpuResponse::okNoData,
            "the video resource was refused");
    };
    setUp();
    auto shown = videoShadow(0x80000041U, video);
    shown.flags = protocol::displayLayerFlagVideo;
    const auto above = region(1, 0, 0, 64, 8, 1, 65535);
    const auto set = [&](std::initializer_list<protocol::DisplayLayerRecordV2>
                             records) {
        const std::vector list(records);
        return answer(guest.device, submit(layersContext, layerListV2(list)));
    };
    const auto image = [](int value) -> std::shared_ptr<const void> {
        return std::make_shared<const int>(value);
    };
    /* Each picture starts at (2, 4) in its image. */
    const auto decoded = [](std::uint64_t sequence,
                             std::shared_ptr<const void> held) {
        auto decodedPicture = picture(sequence);
        decodedPicture.image = std::move(held);
        decodedPicture.imageX = 2;
        decodedPicture.imageY = 4;
        return decodedPicture;
    };
    const auto expectedVideo = [&](std::shared_ptr<const void> held,
                                   std::int32_t x = 0) {
        const bool known = held != nullptr;
        return DisplayLayer {
            .id = shown.id,
            .x = x,
            .y = shown.y,
            .width = shown.width,
            .height = shown.height,
            .z = shown.z,
            .alpha = alphaOf(shown.alpha),
            .video = true,
            .videoImage = std::move(held),
            .videoX = known ? 2U + shown.cropX : 0U,
            .videoY = known ? 4U + shown.cropY : 0U,
            .videoWidth = known ? shown.cropWidth : 0U,
            .videoHeight = known ? shown.cropHeight : 0U,
            .videoTransform = shown.transform,
        };
    };
    const auto regionLayer = expectedRegions(std::array {above}).front();

    /* Before the decoder writes the resource, the layer has no image. */
    require(set({above, shown}) == GpuResponse::okNoData,
        "a version 3 video layer was refused");
    require(guest.flush() ==
            std::vector {regionLayer, expectedVideo(nullptr)},
        "a video layer without a picture was not listed in its place");

    const auto first = image(1);
    pictures->record(5 * page, decoded(1, first));
    require(set({above, shown}) == GpuResponse::okNoData,
        "a version 3 video layer was refused");
    require(guest.flush() == std::vector {regionLayer, expectedVideo(first)},
        "a video layer did not carry its picture's image and crop");
    require(guest.device.videoShadowLookups() == VideoShadowLookups {},
        "a video layer the host shows was counted as a shadow lookup");

    /* Showing the third picture lets the second, in another buffer, go. */
    const auto second = image(2);
    const auto third = image(3);
    pictures->record(9 * page, decoded(2, second));
    pictures->record(5 * page, decoded(3, third));
    require(set({shown}) == GpuResponse::okNoData,
        "a version 3 video layer was refused");
    require(guest.flush() == std::vector {expectedVideo(third)},
        "a video layer did not follow the decoder");
    require(!pictures->find(9 * page)->image &&
            pictures->find(5 * page)->image == third,
        "showing a picture did not let only the older images go");

    /* A refused list neither shows the next picture nor lets images go. */
    const auto fourth = image(4);
    const auto fifth = image(5);
    pictures->record(9 * page, decoded(4, fourth));
    pictures->record(5 * page, decoded(5, fifth));
    auto malformed = above;
    malformed.width = 0;
    require(set({shown, malformed}) == GpuResponse::errorInvalidParameter,
        "a list with a malformed region was accepted");
    require(guest.flush() == std::vector {expectedVideo(third)} &&
            pictures->find(9 * page)->image == fourth,
        "a refused list changed the shown picture or the decoder's images");
    require(set({shown}) == GpuResponse::okNoData &&
            guest.flush() == std::vector {expectedVideo(fifth)} &&
            !pictures->find(9 * page)->image,
        "the list after a refused one did not show the newest picture");

    /* With the picture gone, the layer keeps its last one where the list
     * now puts it, until a list leaves the layer out. */
    pictures->forgetStream(3);
    auto moved = shown;
    moved.x = 4;
    require(set({moved}) == GpuResponse::okNoData &&
            guest.flush() == std::vector {expectedVideo(fifth, 4)},
        "a video layer whose picture went did not keep its last one");
    require(set({above}) == GpuResponse::okNoData &&
            guest.flush() == std::vector {regionLayer},
        "a list without the video layer still listed it");
    require(set({shown}) == GpuResponse::okNoData &&
            guest.flush() == std::vector {expectedVideo(nullptr)},
        "a video layer a list left out kept its last picture");

    /* A reset forgets the last pictures too. */
    pictures->record(5 * page, decoded(6, image(6)));
    require(set({shown}) == GpuResponse::okNoData,
        "a version 3 video layer was refused");
    (void)standardErrorOf([&] { guest.device.reset(); });
    pictures->forgetStream(3);
    guest.start();
    setUp();
    require(set({shown}) == GpuResponse::okNoData &&
            guest.flush() == std::vector {expectedVideo(nullptr)},
        "a reset kept a video layer's last picture");
}

/* The device notes each resource's first backing address in the picture
 * index, which other threads read: attached, detached, attached again,
 * released, and gone at a reset; a resource without backing has none. */
void theBackingIsSharedWithOtherThreads()
{
    constexpr auto page = GuestMemory::page;
    constexpr std::uint32_t virgl = 70;
    constexpr std::uint32_t plain = 71;
    GuestMemory memory;
    auto pictures = std::make_shared<uml::video::VideoPictureIndex>();
    RecordingRenderer renderer;
    VirtioGpuDevice device {renderer, noGuestReads,
        [&memory](std::uint64_t address, std::size_t length) {
            return memory.map(address, length);
        },
        0, pictures};
    const auto ok = [&](const std::vector<std::uint8_t>& request,
                        const char* what) {
        require(answer(device, request) == GpuResponse::okNoData, what);
    };
    ok(createContext(virglContext, protocol::virgl2CapsetId),
        "a Virgl context was refused");
    ok(createResource3d(virgl), "a Virgl resource was refused");
    auto create2d = newRequest<protocol::GpuResourceCreate2d>(
        GpuCommand::resourceCreate2d);
    create2d.resourceId = plain;
    create2d.format =
        static_cast<std::uint32_t>(protocol::GpuFormat::b8g8r8a8Unorm);
    create2d.width = 16;
    create2d.height = 16;
    ok(bytesOf(create2d), "a 2D resource was refused");
    require(!pictures->backingOf(virgl) &&
            !pictures->backingOf(plain),
        "a resource without backing had a shared address");
    ok(attachBacking(virgl, {5 * page, 9 * page}), "a backing was refused");
    ok(attachBacking(plain, {7 * page}), "a backing was refused");
    require(pictures->backingOf(virgl) == 5 * page &&
            pictures->backingOf(plain) == 7 * page,
        "an attached backing was not shared");
    ok(resourceCommand(GpuCommand::resourceDetachBacking, virgl),
        "a backing was not detached");
    require(!pictures->backingOf(virgl),
        "a detached backing was still shared");
    ok(attachBacking(virgl, {11 * page}), "a backing was not attached again");
    require(pictures->backingOf(virgl) == 11 * page,
        "a backing attached again was not shared");
    ok(resourceCommand(GpuCommand::resourceUnref, plain),
        "a resource was not released");
    require(!pictures->backingOf(plain),
        "a released resource was still shared");
    (void)standardErrorOf([&] { device.reset(); });
    require(!pictures->backingOf(virgl),
        "a reset kept a shared backing");
}

} // namespace
} // namespace uml::gpu::testing

int main()
{
    using namespace uml::gpu::testing;

    theCapsetFollowsTheRenderersCapsets();
    aDisplayLayersContextIsTheDevicesOwn();
    aListReachesEveryPresentationUntilReplaced();
    aReadBackFrameCarriesTheList();
    aMalformedListIsRefusedAndChangesNothing();
    layersAloneAreShownWithoutAScanout();
    aResetEndsTheContextsAndTheList();
    aVersion2ListKeepsItsShadowLayersFromTheApplication();
    aMalformedVersion2ListIsRefusedAndChangesNothing();
    aShadowVideoLayerIsLookedUpByItsBacking();
    theSummaryNamesEachKindOfMiss();
    aDecodedPictureMatchesItsVideoLayer();
    aHostThatShowsVideoTakesItsVideoLayers();
    theBackingIsSharedWithOtherThreads();
    return 0;
}
