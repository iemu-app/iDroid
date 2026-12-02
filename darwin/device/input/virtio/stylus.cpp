// SPDX-License-Identifier: GPL-2.0-or-later

#include "stylus.hpp"

#include <algorithm>
#include <cmath>
#include <numbers>

namespace uml::input::virtio {
namespace {

constexpr std::array<std::uint16_t, 2> buttonCodes {
    protocol::buttonStylus,
    protocol::buttonStylus2,
};

constexpr std::array<std::uint16_t, 6> axisCodes {
    protocol::absoluteX,
    protocol::absoluteY,
    protocol::absolutePressure,
    protocol::absoluteDistance,
    protocol::absoluteTiltX,
    protocol::absoluteTiltY,
};

protocol::InputEvent makeEvent(
    std::uint16_t type,
    std::uint16_t code,
    std::int32_t value) noexcept
{
    return {.type = type, .code = code, .value = value};
}

void buttonEvents(
    HardwareReport& report,
    std::uint32_t before,
    std::uint32_t after)
{
    for (std::size_t index = 0; index < buttonCodes.size(); ++index) {
        const std::uint32_t bit = 1U << index;
        if (((before ^ after) & bit) != 0) {
            report.events.push_back(makeEvent(
                protocol::eventKey, buttonCodes[index],
                (after & bit) != 0 ? 1 : 0));
        }
    }
}

void endReport(HardwareReport& report)
{
    if (!report.events.empty())
        report.events.push_back(makeEvent(
            protocol::eventSynchronize, protocol::synchronizeReport, 0));
}

std::uint32_t fraction(double value, std::uint32_t maximum) noexcept
{
    if (!std::isfinite(value))
        return 0;
    return static_cast<std::uint32_t>(
        std::lround(std::clamp(value, 0.0, 1.0) * maximum));
}

std::int32_t tiltUnits(double radians) noexcept
{
    const auto units = std::lround(radians * protocol::stylusTiltResolution);
    return static_cast<std::int32_t>(std::clamp<long>(
        units, -protocol::stylusTiltMaximum, protocol::stylusTiltMaximum));
}

} // namespace

StylusTilt stylusTilt(double altitude, double azimuth) noexcept
{
    if (!std::isfinite(altitude) || !std::isfinite(azimuth))
        return {};
    constexpr double right = std::numbers::pi / 2.0;
    /* The pen's angle from the perpendicular, and its lean on each axis. */
    const double tilt = right - std::clamp(altitude, 0.0, right);
    const double across = std::cos(azimuth);
    const double down = std::sin(azimuth);
    /* Android reads the axes as angles a and b and reports the tilt
     * acos(cos a cos b) and the orientation atan2(-sin a, sin b). With
     * sin a = r cos(azimuth) and sin b = r sin(azimuth) the orientation is the
     * pen's own, pointing from its far end to its tip, and the tilt is the
     * pen's when (1 - r^2 cos^2)(1 - r^2 sin^2) = cos^2(tilt). That is
     * r^2 = 2 sin^2(tilt) / (1 + sqrt(1 - sin^2(2 azimuth) sin^2(tilt))), with
     * the root's argument written as a sum, which loses no precision for a
     * pen that lies flat across a diagonal. */
    const double sinTilt = std::sin(tilt);
    const double cosTilt = std::cos(tilt);
    const double twiceAcross = std::cos(2.0 * azimuth);
    const double twiceDown = std::sin(2.0 * azimuth);
    const double root = std::sqrt(twiceAcross * twiceAcross +
        twiceDown * twiceDown * cosTilt * cosTilt);
    const double r = std::sqrt(2.0 * sinTilt * sinTilt / (1.0 + root));
    return {
        .x = tiltUnits(std::asin(std::clamp(r * across, -1.0, 1.0))),
        .y = tiltUnits(std::asin(std::clamp(r * down, -1.0, 1.0))),
    };
}

std::uint32_t stylusPressure(double value) noexcept
{
    return fraction(value, protocol::stylusPressureMaximum);
}

std::uint32_t stylusDistance(double value) noexcept
{
    return fraction(value, protocol::stylusDistanceMaximum);
}

void Stylus::axis(HardwareReport& report, Axis axis, std::int32_t value)
{
    if (sent_[axis] == value)
        return;
    sent_[axis] = value;
    report.events.push_back(
        makeEvent(protocol::eventAbsolute, axisCodes[axis], value));
}

HardwareReport Stylus::update(const StylusSample& sample)
{
    using State = StylusSample::State;
    if (sample.state == State::outOfRange)
        return leave();
    HardwareReport report;
    const bool entering = state_ == State::outOfRange;
    /* A pen coming into range states every axis, whatever an input device
     * the guest made since holds. */
    if (entering)
        sent_ = {};
    const bool touching = sample.state == State::touching;
    const auto pressure = touching ?
        std::clamp<std::uint32_t>(
            sample.pressure, 1U, protocol::stylusPressureMaximum) :
        0U;
    const auto distance = touching ?
        0U : std::min(sample.distance, protocol::stylusDistanceMaximum);
    axis(report, axisX, static_cast<std::int32_t>(std::min(
        sample.x, protocol::touchscreenAbsoluteMaximum)));
    axis(report, axisY, static_cast<std::int32_t>(std::min(
        sample.y, protocol::touchscreenAbsoluteMaximum)));
    axis(report, axisPressure, static_cast<std::int32_t>(pressure));
    axis(report, axisDistance, static_cast<std::int32_t>(distance));
    axis(report, axisTiltX, std::clamp(
        sample.tiltX, -protocol::stylusTiltMaximum,
        protocol::stylusTiltMaximum));
    axis(report, axisTiltY, std::clamp(
        sample.tiltY, -protocol::stylusTiltMaximum,
        protocol::stylusTiltMaximum));
    if (entering)
        report.events.push_back(
            makeEvent(protocol::eventKey, protocol::buttonToolPen, 1));
    if (touching != (state_ == State::touching))
        report.events.push_back(makeEvent(
            protocol::eventKey, protocol::buttonTouch, touching ? 1 : 0));
    const auto buttons = sample.buttons & stylusButtonMask;
    buttonEvents(report, buttons_, buttons);
    state_ = sample.state;
    buttons_ = buttons;
    endReport(report);
    return report;
}

HardwareReport Stylus::leave()
{
    using State = StylusSample::State;
    HardwareReport report;
    if (state_ == State::outOfRange)
        return report;
    buttonEvents(report, buttons_, 0);
    if (state_ == State::touching) {
        axis(report, axisPressure, 0);
        report.events.push_back(
            makeEvent(protocol::eventKey, protocol::buttonTouch, 0));
    }
    report.events.push_back(
        makeEvent(protocol::eventKey, protocol::buttonToolPen, 0));
    state_ = State::outOfRange;
    buttons_ = 0;
    endReport(report);
    return report;
}

void Stylus::reset() noexcept
{
    state_ = StylusSample::State::outOfRange;
    buttons_ = 0;
    sent_ = {};
}

} // namespace uml::input::virtio
