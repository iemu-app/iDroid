// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "hardware_reports.hpp"

#include <array>
#include <cstdint>
#include <optional>

namespace uml::input::virtio {

/* The stylus's two barrel buttons, in the bits of one word: BTN_STYLUS and
 * BTN_STYLUS2, Android's primary and secondary stylus buttons. */
inline constexpr std::uint32_t stylusButtonPrimary = 1U << 0;
inline constexpr std::uint32_t stylusButtonSecondary = 1U << 1;
inline constexpr std::uint32_t stylusButtonMask = (1U << 2) - 1U;

/* One state of the pen, in the device's units (the stylus ranges of
 * protocol.hpp). */
struct StylusSample final {
    enum class State : std::uint8_t {
        /* The host no longer sees the pen. */
        outOfRange,
        /* Over the display, not touching it. */
        hovering,
        touching,
    };

    State state {State::outOfRange};
    /* The touchscreen's range. */
    std::uint32_t x {};
    std::uint32_t y {};
    std::uint32_t pressure {};
    std::uint32_t distance {};
    std::int32_t tiltX {};
    std::int32_t tiltY {};
    /* The stylusButton bits held. */
    std::uint32_t buttons {};
};

struct StylusTilt final {
    std::int32_t x {};
    std::int32_t y {};

    friend bool operator==(const StylusTilt&, const StylusTilt&) = default;
};

/* The tilt axes of a pen at `altitude` radians from the display's plane (pi/2
 * stands it upright) whose far end leans toward `azimuth`, an angle in the
 * display's plane from its +x axis toward its +y axis, which points down. The
 * axes keep Linux's signs (positive while the far end leans toward +x, and
 * toward +y), and their values are the pair that Android's TouchInputMapper
 * turns back into exactly the pen's angle from the perpendicular (AXIS_TILT)
 * and the direction it points in (AXIS_ORIENTATION): Android reads the axes
 * as two rotations, which a tilt that is not along an axis is not. An upright
 * pen, and an angle that is not a number, has no tilt. */
[[nodiscard]] StylusTilt stylusTilt(double altitude, double azimuth) noexcept;

/* A fraction of the pen's whole range, 0 through 1, on the pressure and the
 * distance axes. Anything outside the range is clamped to it, and a fraction
 * that is not a number is 0. */
[[nodiscard]] std::uint32_t stylusPressure(double fraction) noexcept;
[[nodiscard]] std::uint32_t stylusDistance(double fraction) noexcept;

/* A single-touch pen: Linux's protocol for a tablet's pen, which Android reads
 * as a stylus with pressure, tilt and hover. The pen is in range from the
 * first sample that hovers or touches to the one that is out of range
 * (BTN_TOOL_PEN), and touches while BTN_TOUCH is down.
 *
 * A report carries the axes that changed since the last one, and the report
 * that brings the pen into range carries every axis. A touching pen's
 * pressure is at least 1, since Android takes a pen that presses with none for
 * one that hovers, and its distance is 0; a hovering pen's pressure is 0. The
 * buttons are reported only while the pen is in range: leaving releases them,
 * and buttons held when the pen comes back go down with it. Nothing the pen
 * does wakes a guest that suspended itself, as a touch of the touchscreen does
 * not. */
class Stylus final {
public:
    [[nodiscard]] HardwareReport update(const StylusSample& sample);
    /* The pen leaves: its buttons come up, a touch lifts with its pressure at
     * 0, and the tool goes out of range. */
    [[nodiscard]] HardwareReport leave();
    [[nodiscard]] bool inRange() const noexcept
    {
        return state_ != StylusSample::State::outOfRange;
    }
    /* Forgets what the guest was told, for a guest that has seen none of it. */
    void reset() noexcept;

private:
    enum Axis : std::size_t {
        axisX,
        axisY,
        axisPressure,
        axisDistance,
        axisTiltX,
        axisTiltY,
        axisCount,
    };

    void axis(HardwareReport& report, Axis axis, std::int32_t value);

    StylusSample::State state_ {StylusSample::State::outOfRange};
    std::uint32_t buttons_ {};
    std::array<std::optional<std::int32_t>, axisCount> sent_ {};
};

} // namespace uml::input::virtio
