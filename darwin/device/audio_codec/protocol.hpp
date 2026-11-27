// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <cstddef>
#include <cstdint>
#include <optional>
#include <span>
#include <vector>

/* The wire format between the guest's Codec2 AAC components
 * (android/lineage-24/overlay/codec2/audio_codec_protocol.hpp, the guest's
 * copy) and the host. The guest listens on vsock 5563 and the host connects.
 * Every message is a 16-byte little-endian header and a payload: the payload's
 * size, the operation, its flags, the guest's session and, in a reply, a
 * status (0, or a negated errno). The guest sends a request and waits for its
 * reply; the host answers each request, in order. */
namespace uml::audio_codec::protocol {

constexpr std::uint32_t port = 5563;
constexpr std::size_t headerSize = 16;
constexpr std::uint32_t largestPayload = 1u << 20;

enum class Operation : std::uint16_t {
    /* Request: the AudioSpecificConfig. Reply: uint32 sample rate, channels
     * and frames per packet of the decoded stream. */
    openDecoder = 1,
    /* Request: uint32 object type, sample rate, channels and bitrate. Reply:
     * uint32 frames per packet and bitrate, then the AudioSpecificConfig. */
    openEncoder = 2,
    /* Request: one raw access unit. Reply: uint32 sample rate and channels,
     * then the unit's signed 16-bit interleaved samples. */
    decode = 3,
    /* Request: signed 16-bit interleaved samples, endOfStream in the flags at
     * the end. Reply: each access unit completed, as a uint32 size and its
     * bytes. */
    encode = 4,
    /* Forget the stream so far. Empty both ways. */
    reset = 5,
    /* End the session. Empty both ways. */
    close = 6,
};

constexpr std::uint16_t endOfStream = 1;

struct Header {
    std::uint32_t size {};
    Operation operation {};
    std::uint16_t flags {};
    std::uint32_t session {};
    std::int32_t status {};
};

inline void putWord(std::vector<std::uint8_t>& out, std::uint32_t value)
{
    for (int i = 0; i < 4; ++i) out.push_back(static_cast<std::uint8_t>(value >> (8 * i)));
}

inline std::uint32_t word(std::span<const std::uint8_t> bytes, std::size_t at)
{
    return std::uint32_t(bytes[at]) | (std::uint32_t(bytes[at + 1]) << 8) |
        (std::uint32_t(bytes[at + 2]) << 16) | (std::uint32_t(bytes[at + 3]) << 24);
}

inline std::vector<std::uint8_t> encodeHeader(const Header& header)
{
    std::vector<std::uint8_t> out;
    out.reserve(headerSize);
    putWord(out, header.size);
    const auto operation = static_cast<std::uint16_t>(header.operation);
    putWord(out, std::uint32_t(operation) | (std::uint32_t(header.flags) << 16));
    putWord(out, header.session);
    putWord(out, static_cast<std::uint32_t>(header.status));
    return out;
}

inline std::optional<Header> decodeHeader(std::span<const std::uint8_t> bytes)
{
    if (bytes.size() < headerSize) return std::nullopt;
    Header header;
    header.size = word(bytes, 0);
    const std::uint32_t kind = word(bytes, 4);
    header.operation = static_cast<Operation>(kind & 0xffff);
    header.flags = static_cast<std::uint16_t>(kind >> 16);
    header.session = word(bytes, 8);
    header.status = static_cast<std::int32_t>(word(bytes, 12));
    if (header.size > largestPayload) return std::nullopt;
    return header;
}

} // namespace uml::audio_codec::protocol
