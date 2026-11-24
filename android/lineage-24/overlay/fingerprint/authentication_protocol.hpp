// SPDX-License-Identifier: Apache-2.0
#pragma once

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <span>

// The private authentication protocol between the fingerprint HAL and the
// host, which authenticates the device owner with its own biometrics. The HAL
// listens on vsock 5561 and accepts only the host (CID 2). Every frame is 48
// bytes, little endian: "AAU1", the kind, a request number, a value, and 32
// bytes of data.
namespace andarium::authentication {

constexpr uint32_t port = 5561;
constexpr size_t frame_size = 48;
using Digest = std::array<uint8_t, 32>;

enum class Kind : uint32_t {
    state = 1,         // host: value = state flags, data = the enrollment digest
    authenticate = 2,  // HAL: request = a new request number
    cancel = 3,        // HAL: request = the request to end
    result = 4,        // host: request, value = Outcome
};

// State flags. `enrolled`: the host can authenticate the owner's biometrics.
// `locked_out`: it could, but until the owner enters the device's passcode.
// The digest names the enrolled set and changes whenever the owner adds or
// removes a biometric; it is all zero when neither flag is set.
constexpr uint32_t enrolled = 1u << 0;
constexpr uint32_t locked_out = 1u << 1;

enum class Outcome : uint32_t {
    accepted = 0,
    rejected = 1,     // not recognized
    canceled = 2,     // by the owner or by the host
    locked_out = 3,   // too many attempts
    unavailable = 4,  // not enrolled, not allowed, or not in the foreground
};

struct Frame {
    Kind kind;
    uint32_t request = 0;
    uint32_t value = 0;
    Digest data{};
};

namespace detail {
inline void put32(std::span<uint8_t> out, size_t offset, uint32_t value) {
    for (size_t i = 0; i < 4; ++i) out[offset + i] = uint8_t(value >> (8 * i));
}
inline uint32_t get32(std::span<const uint8_t> in, size_t offset) {
    uint32_t value = 0;
    for (size_t i = 0; i < 4; ++i) value |= uint32_t(in[offset + i]) << (8 * i);
    return value;
}
inline uint64_t get64(std::span<const uint8_t> in, size_t offset) {
    return get32(in, offset) | uint64_t(get32(in, offset + 4)) << 32;
}
}  // namespace detail

inline std::array<uint8_t, frame_size> encode(const Frame& frame) {
    std::array<uint8_t, frame_size> bytes{'A', 'A', 'U', '1'};
    detail::put32(bytes, 4, static_cast<uint32_t>(frame.kind));
    detail::put32(bytes, 8, frame.request);
    detail::put32(bytes, 12, frame.value);
    std::copy(frame.data.begin(), frame.data.end(), bytes.begin() + 16);
    return bytes;
}

inline std::optional<Frame> decode(std::span<const uint8_t> bytes) {
    if (bytes.size() != frame_size || bytes[0] != 'A' || bytes[1] != 'A' || bytes[2] != 'U' ||
        bytes[3] != '1') {
        return std::nullopt;
    }
    const uint32_t kind = detail::get32(bytes, 4);
    if (kind < 1 || kind > 4) return std::nullopt;
    Frame frame{static_cast<Kind>(kind), detail::get32(bytes, 8), detail::get32(bytes, 12)};
    std::copy(bytes.begin() + 16, bytes.end(), frame.data.begin());
    return frame;
}

// What the host's state frame says.
struct HostState {
    bool enrolled = false;
    bool locked_out = false;
    Digest digest{};
};

inline std::optional<HostState> host_state(const Frame& frame) {
    if (frame.kind != Kind::state || (frame.value & ~(enrolled | locked_out)) != 0) {
        return std::nullopt;
    }
    const bool any = std::any_of(frame.data.begin(), frame.data.end(), [](uint8_t b) { return b; });
    // A biometric set that exists has a digest; none has no digest.
    if ((frame.value != 0) != any) return std::nullopt;
    return HostState{(frame.value & (enrolled | locked_out)) != 0, (frame.value & locked_out) != 0,
                     frame.data};
}

inline std::optional<Outcome> outcome(const Frame& frame) {
    if (frame.kind != Kind::result || frame.request == 0 || frame.value > 4) return std::nullopt;
    return static_cast<Outcome>(frame.value);
}

// The one template the framework sees, named after the enrolled set, so a new
// set is a new template. Both values are positive and never zero.
inline int32_t enrollment_id(const Digest& digest) {
    const uint32_t value = detail::get32(digest, 0) & 0x7fffffff;
    return value != 0 ? int32_t(value) : 1;
}

// The authenticator ID, which keys bound to biometric enrollment carry: a new
// enrolled set invalidates them.
inline int64_t authenticator_id(const Digest& digest) {
    const uint64_t value = detail::get64(digest, 8) & 0x7fffffffffffffff;
    return value != 0 ? int64_t(value) : 1;
}

// The bytes a hardware auth token's MAC covers (hw_auth_token_t without its
// MAC): version 0; the challenge, user and authenticator IDs in the machine's
// byte order, which is little endian; then the authenticator type and the
// timestamp in milliseconds, big endian.
constexpr size_t token_mac_input_size = 37;
inline std::array<uint8_t, token_mac_input_size> token_mac_input(int64_t challenge,
                                                                 int64_t user_id,
                                                                 int64_t authenticator_id,
                                                                 uint32_t authenticator_type,
                                                                 int64_t timestamp) {
    std::array<uint8_t, token_mac_input_size> bytes{};
    size_t at = 1;
    for (const int64_t value : {challenge, user_id, authenticator_id}) {
        for (size_t i = 0; i < 8; ++i) bytes[at++] = uint8_t(uint64_t(value) >> (8 * i));
    }
    for (size_t i = 0; i < 4; ++i) bytes[at++] = uint8_t(authenticator_type >> (8 * (3 - i)));
    for (size_t i = 0; i < 8; ++i) bytes[at++] = uint8_t(uint64_t(timestamp) >> (8 * (7 - i)));
    return bytes;
}

}  // namespace andarium::authentication
