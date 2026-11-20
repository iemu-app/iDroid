// SPDX-License-Identifier: GPL-2.0-or-later

/* The display-layers capset (protocol::displayLayersCapsetId): a guest
 * composer names, per frame, the regions of the scanout the host fills with
 * views of its own. The device offers the capset after the renderer's, keeps
 * the capset's contexts to itself, and every Metal presentation carries the
 * list of the last valid submit until another replaces it, and so does a
 * frame the display is given as CPU pixels; a malformed submit
 * changes nothing, and a reset ends the contexts and the list. The test drives
 * the device with a renderer that records every context ID it is handed and
 * every scanout the display is given. */

#include "display.hpp"
#include "protocol.hpp"
#include "require.hpp"
#include "virtio_gpu_device.hpp"
#include "virtio_gpu_device_testing.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <optional>
#include <span>
#include <string_view>
#include <vector>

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
    void clear() noexcept override {}
    void update(std::span<const std::uint8_t>, std::uint32_t, std::uint32_t,
        std::size_t, protocol::GpuFormat, std::uint32_t, std::uint32_t,
        std::uint32_t, std::uint32_t, std::uint32_t, std::uint32_t) override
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

constexpr std::uint32_t layersContext = 7;
constexpr std::uint32_t virglContext = 8;
constexpr std::uint32_t virglResource = 20;
constexpr std::uint32_t blobResource = 30;

/* A guest with a display-layers context and a classic Virgl scanout that the
 * display takes as a Metal texture. */
struct Guest {
    RecordingRenderer renderer;
    VirtioGpuDevice device {renderer, noGuestReads, noGuestMappings};

    Guest() { start(); }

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
                info.maximumVersion == 1 && info.maximumSize == 8,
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
        for (const std::uint32_t version : {0U, 1U}) {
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
            require(data.version == 1 && data.maximumLayers == 16,
                "the capset did not carry its version and layer limit");
        }
        capset.version = 2;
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

    /* It holds no resource, and nothing that needs a renderer context
     * accepts it. */
    require(answer(device, createResource3d(virglResource)) ==
            GpuResponse::okNoData,
        "a resource was refused");
    for (const auto command : {GpuCommand::contextAttachResource,
             GpuCommand::contextDetachResource}) {
        auto association =
            newRequest<protocol::GpuContextResource>(command);
        association.header.contextId = layersContext;
        association.resourceId = virglResource;
        require(answer(device, bytesOf(association)) ==
                GpuResponse::errorInvalidContext,
            "a display-layers context took a resource");
    }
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
    aResetEndsTheContextsAndTheList();
    return 0;
}
