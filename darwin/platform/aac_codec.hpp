// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <cstdint>
#include <memory>
#include <span>
#include <string>
#include <vector>

namespace uml::platform {

// MPEG-4 audio object types the host codecs take (ISO/IEC 14496-3).
enum class AacObjectType : std::uint32_t {
    lowComplexity = 2,
    highEfficiency = 5,       // SBR
    lowDelay = 23,
    highEfficiencyV2 = 29,    // SBR and parametric stereo
    enhancedLowDelay = 39,
};

// The AAC decoder of the host. It takes the stream's AudioSpecificConfig and
// one raw access unit at a time, and returns signed 16-bit interleaved PCM in
// the channel order of a WAVE file (front left, front right, centre, LFE,
// back, side), the order Android uses. A decoder made for an SBR stream
// decodes at the extended rate.
class AacDecoder {
public:
    virtual ~AacDecoder() = default;

    // Null with the reason in `error` when the host cannot decode the stream.
    [[nodiscard]] static std::unique_ptr<AacDecoder> create(
        std::span<const std::uint8_t> audioSpecificConfig, std::string& error);

    [[nodiscard]] virtual std::uint32_t sampleRate() const = 0;
    [[nodiscard]] virtual std::uint32_t channels() const = 0;
    [[nodiscard]] virtual std::uint32_t framesPerPacket() const = 0;

    // Appends the samples of one access unit to `pcm`. False when the unit
    // does not decode; the decoder stays usable for the next one.
    [[nodiscard]] virtual bool decode(
        std::span<const std::uint8_t> accessUnit, std::vector<std::int16_t>& pcm) = 0;

    // Forgets the stream so far, as a seek does.
    virtual void reset() = 0;
};

// The AAC encoder of the host. It takes signed 16-bit interleaved PCM in WAVE
// channel order in pieces of any size and returns raw access units, each
// `framesPerPacket()` frames of the input, the first ones holding the
// encoder's priming.
class AacEncoder {
public:
    virtual ~AacEncoder() = default;

    // The bitrate is a request: the encoder uses the nearest one it offers
    // for the format.
    [[nodiscard]] static std::unique_ptr<AacEncoder> create(AacObjectType objectType,
        std::uint32_t sampleRate, std::uint32_t channels, std::uint32_t bitrate,
        std::string& error);

    // The AudioSpecificConfig of the stream the encoder writes.
    [[nodiscard]] virtual std::span<const std::uint8_t> audioSpecificConfig() const = 0;
    [[nodiscard]] virtual std::uint32_t framesPerPacket() const = 0;
    [[nodiscard]] virtual std::uint32_t bitrate() const = 0;

    // Appends every access unit the input completes. At the end of the
    // stream the encoder also returns what it holds, and then starts a new
    // stream. False when the encoder fails; the input is then lost.
    [[nodiscard]] virtual bool encode(std::span<const std::int16_t> pcm, bool endOfStream,
        std::vector<std::vector<std::uint8_t>>& accessUnits) = 0;

    // Drops the input it holds and starts a new stream.
    virtual void reset() = 0;
};

// The parts of an AudioSpecificConfig the codecs and the guest need.
struct AacStreamConfig {
    AacObjectType objectType {AacObjectType::lowComplexity};
    std::uint32_t sampleRate {};
    std::uint32_t channels {};
};

// Reads the leading fields of an AudioSpecificConfig: the object type (an
// explicitly signalled SBR or PS stream gives its own type), the sampling
// rate of the core, and the channel count of the channel configuration.
[[nodiscard]] bool parseAudioSpecificConfig(
    std::span<const std::uint8_t> config, AacStreamConfig& parsed);

} // namespace uml::platform
