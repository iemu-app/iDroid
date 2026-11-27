// SPDX-License-Identifier: Apache-2.0
#pragma once

#include <cstddef>
#include <cstdint>
#include <optional>
#include <vector>

// The guest's copy of the host codec protocol (darwin/device/audio_codec/
// protocol.hpp owns the description). The service listens on vsock 5563 for
// the host; each message is a 16-byte little-endian header (payload size,
// operation and flags, session, status) and its payload.
namespace andarium::audio_codec {

constexpr uint32_t port = 5563;
constexpr size_t header_size = 16;
constexpr uint32_t largest_payload = 1u << 20;

enum class Operation : uint16_t {
    open_decoder = 1,
    open_encoder = 2,
    decode = 3,
    encode = 4,
    reset = 5,
    close = 6,
};

constexpr uint16_t end_of_stream = 1;

struct Header {
    uint32_t size = 0;
    Operation operation = Operation::close;
    uint16_t flags = 0;
    uint32_t session = 0;
    int32_t status = 0;
};

inline void put_word(std::vector<uint8_t>& out, uint32_t value) {
    for (int i = 0; i < 4; ++i) out.push_back(static_cast<uint8_t>(value >> (8 * i)));
}

inline uint32_t word(const uint8_t* bytes) {
    return uint32_t(bytes[0]) | (uint32_t(bytes[1]) << 8) | (uint32_t(bytes[2]) << 16) |
           (uint32_t(bytes[3]) << 24);
}

inline std::vector<uint8_t> encode_header(const Header& header) {
    std::vector<uint8_t> out;
    out.reserve(header_size);
    put_word(out, header.size);
    put_word(out, uint32_t(static_cast<uint16_t>(header.operation)) | (uint32_t(header.flags) << 16));
    put_word(out, header.session);
    put_word(out, static_cast<uint32_t>(header.status));
    return out;
}

inline std::optional<Header> decode_header(const uint8_t* bytes) {
    Header header;
    header.size = word(bytes);
    const uint32_t kind = word(bytes + 4);
    header.operation = static_cast<Operation>(kind & 0xffff);
    header.flags = static_cast<uint16_t>(kind >> 16);
    header.session = word(bytes + 8);
    header.status = static_cast<int32_t>(word(bytes + 12));
    if (header.size > largest_payload) return std::nullopt;
    return header;
}

// An ADTS frame: the AudioSpecificConfig its header implies, and where its
// one raw data block lies in the frame.
struct AdtsFrame {
    std::vector<uint8_t> config;
    size_t offset = 0;
    size_t size = 0;
    size_t length = 0;  // the whole frame, header included
};

// Reads the ADTS frame at the start of `bytes`. A frame with more than one
// raw data block is refused.
inline std::optional<AdtsFrame> read_adts(const uint8_t* bytes, size_t size) {
    if (size < 7 || bytes[0] != 0xff || (bytes[1] & 0xf6) != 0xf0) return std::nullopt;
    const bool protection_absent = bytes[1] & 1;
    const uint32_t profile = bytes[2] >> 6;
    const uint32_t rate_index = (bytes[2] >> 2) & 0xf;
    const uint32_t channels = ((bytes[2] & 1) << 2) | (bytes[3] >> 6);
    const size_t length = (size_t(bytes[3] & 3) << 11) | (size_t(bytes[4]) << 3) | (bytes[5] >> 5);
    const uint32_t blocks = bytes[6] & 3;
    const size_t header = protection_absent ? 7 : 9;
    if (rate_index > 12 || blocks != 0 || length <= header || length > size) return std::nullopt;
    AdtsFrame frame;
    const uint32_t object_type = profile + 1;
    const uint32_t config = (object_type << 11) | (rate_index << 7) | (channels << 3);
    frame.config = {static_cast<uint8_t>(config >> 8), static_cast<uint8_t>(config & 0xff)};
    frame.offset = header;
    frame.size = length - header;
    frame.length = length;
    return frame;
}

// The Android output channel mask (android.media.AudioFormat) of the WAVE
// order the host decodes to.
inline uint32_t channel_mask(uint32_t channels) {
    constexpr uint32_t fl = 0x4, fr = 0x8, fc = 0x10, lfe = 0x20, bl = 0x40, br = 0x80,
                       sl = 0x800, sr = 0x1000;
    switch (channels) {
        case 1: return fl;
        case 2: return fl | fr;
        case 3: return fl | fr | fc;
        case 4: return fl | fr | bl | br;
        case 5: return fl | fr | fc | bl | br;
        case 6: return fl | fr | fc | lfe | bl | br;
        case 7: return fl | fr | fc | bl | br | sl | sr;
        case 8: return fl | fr | fc | lfe | bl | br | sl | sr;
        default: return 0;
    }
}

}  // namespace andarium::audio_codec
