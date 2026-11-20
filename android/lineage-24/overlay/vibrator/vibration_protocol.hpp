// SPDX-License-Identifier: Apache-2.0
#pragma once

#include <array>
#include <cstdint>

// The private guest-to-host vibration protocol. The vibrator HAL listens on
// vsock 5559 and accepts only the host (CID 2), which plays each command on
// the device's haptics. Every command is 16 bytes, little endian: "AVB1",
// the operation, and two arguments.
namespace andarium::vibration {

constexpr uint32_t port = 5559;
constexpr size_t frame_size = 16;

enum class Operation : uint32_t {
    on = 1,         // a: duration in milliseconds, b: amplitude 1..255 (0: the default)
    off = 2,        //
    effect = 3,     // a: android.hardware.vibrator.Effect, b: EffectStrength
    amplitude = 4,  // a: amplitude 1..255 for the vibration that runs
};

inline std::array<uint8_t, frame_size> encode(Operation operation, uint32_t a, uint32_t b) {
    std::array<uint8_t, frame_size> frame{'A', 'V', 'B', '1'};
    const auto put = [&frame](size_t offset, uint32_t value) {
        for (size_t i = 0; i < 4; ++i) frame[offset + i] = uint8_t(value >> (8 * i));
    };
    put(4, static_cast<uint32_t>(operation));
    put(8, a);
    put(12, b);
    return frame;
}

}  // namespace andarium::vibration
