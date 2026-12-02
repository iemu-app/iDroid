// SPDX-License-Identifier: GPL-2.0-or-later

#include "hardware_input_run.hpp"
#include "hardware_test_support.hpp"
#include "registration_summary.hpp"
#include "stylus.hpp"

#include <cmath>
#include <cstdlib>
#include <limits>
#include <memory>
#include <numbers>
#include <vector>

namespace {

using namespace uml::input::virtio;
using namespace uml::input::virtio::testing;

constexpr double pi = std::numbers::pi;
constexpr auto abs = protocol::eventAbsolute;

using State = StylusSample::State;

StylusSample sample(
    State state,
    std::uint32_t x,
    std::uint32_t y,
    std::uint32_t pressure = 0,
    std::uint32_t distance = 0,
    StylusTilt tilt = {},
    std::uint32_t buttons = 0)
{
    return {
        .state = state,
        .x = x,
        .y = y,
        .pressure = pressure,
        .distance = distance,
        .tiltX = tilt.x,
        .tiltY = tilt.y,
        .buttons = buttons,
    };
}

// ---- The tilt, as Android reads it back.

struct AndroidTilt final {
    double tilt;
    double orientation;
};

/* What Android's TouchInputMapper makes of the tilt axes: their centre is 0
 * and their scale 1/resolution radian. */
AndroidTilt androidReads(StylusTilt raw)
{
    const double a = raw.x / static_cast<double>(protocol::stylusTiltResolution);
    const double b = raw.y / static_cast<double>(protocol::stylusTiltResolution);
    return {
        .tilt = std::acos(std::cos(a) * std::cos(b)),
        .orientation = std::atan2(-std::sin(a), std::sin(b)),
    };
}

double angleBetween(double first, double second)
{
    return std::abs(std::remainder(first - second, 2.0 * pi));
}

/* Android reads back the pen's own tilt from the perpendicular, and its
 * orientation: the direction from the far end to the tip, 0 up the display
 * and pi/2 to its right. */
void androidReadsThePensOwnTiltAndOrientation()
{
    constexpr double tolerance = 5e-4;
    for (int altitudeStep = 0; altitudeStep <= 18; ++altitudeStep) {
        const double altitude = pi / 2.0 * altitudeStep / 18.0;
        for (int azimuthStep = -24; azimuthStep <= 24; ++azimuthStep) {
            const double azimuth = pi * azimuthStep / 12.0;
            const auto raw = stylusTilt(altitude, azimuth);
            require(std::abs(raw.x) <= protocol::stylusTiltMaximum);
            require(std::abs(raw.y) <= protocol::stylusTiltMaximum);
            const auto read = androidReads(raw);
            require(std::abs(read.tilt - (pi / 2.0 - altitude)) < tolerance);
            // An upright pen points nowhere.
            if (altitudeStep == 18)
                continue;
            const double pointing =
                std::atan2(-std::cos(azimuth), std::sin(azimuth));
            require(angleBetween(read.orientation, pointing) < 2e-3);
        }
    }
}

void theTiltKeepsLinuxsSigns()
{
    // Upright: nothing.
    require(stylusTilt(pi / 2.0, 1.0) == StylusTilt {});
    // Leaning along an axis is that axis's angle, signed by where the far end
    // leans: +x is right, +y is down the display.
    const auto right = stylusTilt(pi / 3.0, 0.0);
    require(right.y == 0 && std::abs(right.x - 5236) <= 1);
    const auto left = stylusTilt(pi / 3.0, pi);
    require(left.y == 0 && left.x == -right.x);
    const auto down = stylusTilt(pi / 3.0, pi / 2.0);
    require(down.x == 0 && down.y == right.x);
    const auto up = stylusTilt(pi / 3.0, -pi / 2.0);
    require(up.x == 0 && up.y == -right.x);
    // A right-handed writer's pen leans down and to the right and points up
    // and to the left.
    const auto writer = stylusTilt(pi / 4.0, pi / 4.0);
    require(writer.x > 0 && writer.y > 0 && writer.x == writer.y);
    require(std::abs(androidReads(writer).orientation + pi / 4.0) < 1e-3);
    // Flat on the display, across a diagonal, both axes reach their end.
    const auto flat = stylusTilt(0.0, pi / 4.0);
    require(flat.x == protocol::stylusTiltMaximum &&
        flat.y == protocol::stylusTiltMaximum);
    // Beyond its ends the altitude is held to them; no number is no tilt.
    require(stylusTilt(-1.0, 0.0) == stylusTilt(0.0, 0.0));
    require(stylusTilt(3.0, 0.5) == StylusTilt {});
    constexpr double nan = std::numeric_limits<double>::quiet_NaN();
    constexpr double infinity = std::numeric_limits<double>::infinity();
    require(stylusTilt(nan, 0.0) == StylusTilt {});
    require(stylusTilt(0.5, infinity) == StylusTilt {});
}

void pressureAndDistanceAreFractionsOfTheirRanges()
{
    require(stylusPressure(0.0) == 0);
    require(stylusPressure(1.0) == protocol::stylusPressureMaximum);
    require(stylusPressure(0.5) == 2048);
    require(stylusPressure(2.0) == protocol::stylusPressureMaximum);
    require(stylusPressure(-1.0) == 0);
    require(stylusPressure(std::numeric_limits<double>::quiet_NaN()) == 0);
    require(stylusDistance(1.0) == protocol::stylusDistanceMaximum);
    require(stylusDistance(0.25) == 256);
    require(stylusDistance(std::numeric_limits<double>::infinity()) == 0);
}

// ---- The reports.

void thePenHoversTouchesAndLeaves()
{
    Stylus stylus;
    require(!stylus.inRange());
    require(stylus.leave().empty());
    require(stylus.update(sample(State::outOfRange, 5, 5)).empty());

    // Coming into range states every axis, then the tool.
    const auto enter = stylus.update(
        sample(State::hovering, 100, 200, 0, 500, {10, -20}));
    require(sameEvents(enter, {
        event(abs, protocol::absoluteX, 100),
        event(abs, protocol::absoluteY, 200),
        event(abs, protocol::absolutePressure, 0),
        event(abs, protocol::absoluteDistance, 500),
        event(abs, protocol::absoluteTiltX, 10),
        event(abs, protocol::absoluteTiltY, -20),
        event(key, protocol::buttonToolPen, 1), syncEvent()}));
    require(!enter.wakes && stylus.inRange());

    // Hovering on: only what changed. A hovering pen presses with nothing.
    require(sameEvents(stylus.update(
        sample(State::hovering, 101, 200, 900, 400, {10, -20})), {
        event(abs, protocol::absoluteX, 101),
        event(abs, protocol::absoluteDistance, 400), syncEvent()}));
    require(stylus.update(
        sample(State::hovering, 101, 200, 0, 400, {10, -20})).empty());

    // Touching: the pressure, no distance, and the contact.
    const auto down = stylus.update(
        sample(State::touching, 101, 200, 1200, 300, {12, -20}));
    require(sameEvents(down, {
        event(abs, protocol::absolutePressure, 1200),
        event(abs, protocol::absoluteDistance, 0),
        event(abs, protocol::absoluteTiltX, 12),
        event(key, protocol::buttonTouch, 1), syncEvent()}));
    require(!down.wakes);
    // A touch that presses with nothing still presses: Android would take
    // the pen for one that hovers.
    require(sameEvents(stylus.update(
        sample(State::touching, 102, 200, 0, 0, {12, -20})), {
        event(abs, protocol::absoluteX, 102),
        event(abs, protocol::absolutePressure, 1), syncEvent()}));
    // Lifting is hovering again.
    require(sameEvents(stylus.update(
        sample(State::hovering, 102, 200, 0, 0, {12, -20})), {
        event(abs, protocol::absolutePressure, 0),
        event(key, protocol::buttonTouch, 0), syncEvent()}));

    // Out of range: the tool goes.
    require(sameEvents(stylus.update(sample(State::outOfRange, 0, 0)), {
        event(key, protocol::buttonToolPen, 0), syncEvent()}));
    require(!stylus.inRange());
    require(stylus.leave().empty());
}

void aTouchCanComeAndGoWithoutHovering()
{
    Stylus stylus;
    // Straight down, as on an iPad that sees no hover.
    require(sameEvents(stylus.update(
        sample(State::touching, 7, 8, 4095, 0, {0, 0})), {
        event(abs, protocol::absoluteX, 7),
        event(abs, protocol::absoluteY, 8),
        event(abs, protocol::absolutePressure, 4095),
        event(abs, protocol::absoluteDistance, 0),
        event(abs, protocol::absoluteTiltX, 0),
        event(abs, protocol::absoluteTiltY, 0),
        event(key, protocol::buttonToolPen, 1),
        event(key, protocol::buttonTouch, 1), syncEvent()}));
    // And straight out: the pressure goes to nothing with the contact.
    require(sameEvents(stylus.leave(), {
        event(abs, protocol::absolutePressure, 0),
        event(key, protocol::buttonTouch, 0),
        event(key, protocol::buttonToolPen, 0), syncEvent()}));
    // The next stroke states every axis again, those that did not change too.
    const auto again = stylus.update(
        sample(State::touching, 7, 8, 4095, 0, {0, 0}));
    require(again.events.size() == 9);
    require(again.events[0].code == protocol::absoluteX);
}

void valuesOutsideTheRangesAreClamped()
{
    Stylus stylus;
    require(sameEvents(stylus.update(sample(
        State::hovering, 40000, 32767, 0, 5000,
        {-20000, 20000}, 0xffU)), {
        event(abs, protocol::absoluteX, 32767),
        event(abs, protocol::absoluteY, 32767),
        event(abs, protocol::absolutePressure, 0),
        event(abs, protocol::absoluteDistance, 1023),
        event(abs, protocol::absoluteTiltX, -protocol::stylusTiltMaximum),
        event(abs, protocol::absoluteTiltY, protocol::stylusTiltMaximum),
        event(key, protocol::buttonToolPen, 1),
        // Two buttons, whatever other bits are set.
        event(key, protocol::buttonStylus, 1),
        event(key, protocol::buttonStylus2, 1), syncEvent()}));
    require(sameEvents(stylus.update(sample(
        State::touching, 40000, 32767, 9000, 0,
        {-20000, 20000}, 0xffU)), {
        event(abs, protocol::absolutePressure, 4095),
        event(abs, protocol::absoluteDistance, 0),
        event(key, protocol::buttonTouch, 1), syncEvent()}));
}

void theButtonsAreThePensWhileItIsInRange()
{
    Stylus stylus;
    // Held out of range, a button is nothing.
    require(stylus.update(
        sample(State::outOfRange, 1, 1, 0, 0, {}, stylusButtonPrimary)).empty());
    // It goes down as the pen comes in.
    const auto enter = stylus.update(
        sample(State::hovering, 1, 1, 0, 0, {}, stylusButtonPrimary));
    require(enter.events.size() == 9);
    require(enter.events[7].code == protocol::buttonStylus &&
        enter.events[7].value == 1 && !enter.wakes);
    // A click of the secondary button while hovering.
    require(sameEvents(stylus.update(sample(
        State::hovering, 1, 1, 0, 0, {},
        stylusButtonPrimary | stylusButtonSecondary)), {
        event(key, protocol::buttonStylus2, 1), syncEvent()}));
    require(sameEvents(stylus.update(
        sample(State::hovering, 1, 1, 0, 0, {}, stylusButtonPrimary)), {
        event(key, protocol::buttonStylus2, 0), syncEvent()}));
    // Pressed while touching, released with the pen leaving.
    (void)stylus.update(
        sample(State::touching, 1, 1, 100, 0, {}, stylusButtonPrimary));
    require(sameEvents(stylus.leave(), {
        event(key, protocol::buttonStylus, 0),
        event(abs, protocol::absolutePressure, 0),
        event(key, protocol::buttonTouch, 0),
        event(key, protocol::buttonToolPen, 0), syncEvent()}));

    // A reset forgets the pen without a word: nothing is left to release.
    (void)stylus.update(
        sample(State::touching, 1, 1, 100, 0, {}, stylusButtonPrimary));
    stylus.reset();
    require(!stylus.inRange() && stylus.leave().empty());
}

// ---- The stylus beside the other hardware devices.

/* The four hardware devices of an Android guest and the input over them, the
 * guest's drivers probed. */
struct StylusRig final {
    std::shared_ptr<EventQueue> keyboardQueue {
        std::make_shared<EventQueue>(EventQueue::Attachment::pluggable)};
    std::shared_ptr<EventQueue> mouseQueue {
        std::make_shared<EventQueue>(EventQueue::Attachment::pluggable)};
    std::shared_ptr<EventQueue> pointerQueue {
        std::make_shared<EventQueue>(EventQueue::Attachment::pluggable)};
    std::shared_ptr<EventQueue> stylusQueue {
        std::make_shared<EventQueue>(EventQueue::Attachment::pluggable)};
    VirtioInputDevice stylusDevice {DeviceKind::stylus, stylusQueue};
    std::shared_ptr<HardwareInput> shared {std::make_shared<HardwareInput>(
        keyboardQueue, mouseQueue, pointerQueue, stylusQueue)};
    HardwareInput& input {*shared};
    std::vector<std::pair<HardwareStatus, bool>> statuses;

    StylusRig()
    {
        input.setStatusCallback([this](HardwareStatus kind, bool on) {
            statuses.emplace_back(kind, on);
        });
        Rig::probes(stylusDevice);
    }
};

void theStylusIsPluggedOnItsOwnAndRegisters()
{
    StylusRig rig;
    require(!rig.input.stylusConnected());
    // Unplugged, the pen is dropped and nothing of it is kept.
    require(!rig.input.stylus(sample(State::touching, 5, 5, 10)));
    rig.input.setStylusConnected(true);
    require(rig.input.stylusConnected());
    require(!rig.input.keyboardConnected() && !rig.input.mouseConnected());
    require(rig.stylusDevice.configChangePending());
    Rig::registers(rig.stylusDevice);
    require((rig.statuses == std::vector<std::pair<HardwareStatus, bool>> {
        {HardwareStatus::stylusRegistered, true}}));

    // A stroke reaches the guest whole, and wakes nothing.
    require(!rig.input.stylus(sample(State::touching, 5, 6, 10)));
    require(!rig.input.stylus(sample(State::touching, 6, 6, 12)));
    const auto stroke = Rig::received(rig.stylusDevice);
    require(stroke.size() == 9 + 3);
    require(stroke[7].code == protocol::buttonTouch && stroke[7].value == 1);

    // An unplug lifts the pen and takes it out of range first.
    rig.input.setStylusConnected(false);
    require(!rig.input.stylusConnected());
    require(sameEvents(Rig::received(rig.stylusDevice), {
        event(abs, protocol::absolutePressure, 0),
        event(key, protocol::buttonTouch, 0),
        event(key, protocol::buttonToolPen, 0), syncEvent()}));
    Rig::status(rig.stylusDevice, event(
        protocol::statusNotice, protocol::noticeRegistration, 0));
    require(rig.statuses.back() ==
        std::make_pair(HardwareStatus::stylusRegistered, false));
    require(!rig.input.stylus(sample(State::hovering, 5, 5)));
    require(Rig::received(rig.stylusDevice).empty());

    // Plugged again, the next stroke states every axis to the new device.
    rig.input.setStylusConnected(true);
    Rig::registers(rig.stylusDevice);
    (void)rig.input.stylus(sample(State::touching, 6, 6, 12));
    require(Rig::received(rig.stylusDevice).size() == 9);
}

void aGuestWithoutAStylusDropsIt()
{
    Rig rig;
    rig.input.setStylusConnected(true);
    require(!rig.input.stylusConnected());
    require(!rig.input.stylus(sample(State::touching, 5, 5, 10)));
    // The others are unaffected.
    rig.plugEverything();
    require(rig.input.keyboardConnected() && rig.input.mouseConnected());
}

void theApplicationHearsTheStylusRegister()
{
    using Group = RegistrationSummary::Group;
    using Edge = RegistrationSummary::Edge;
    RegistrationSummary summary;
    require(summary.update(HardwareStatus::stylusRegistered, true) ==
        Edge {Group::stylus, true});
    require(!summary.update(HardwareStatus::stylusRegistered, true));
    // The pointer's two devices are not the stylus, nor is it theirs.
    require(!summary.update(HardwareStatus::mouseRegistered, true));
    require(summary.update(HardwareStatus::pointerRegistered, true) ==
        Edge {Group::pointer, true});
    require(summary.update(HardwareStatus::stylusRegistered, false) ==
        Edge {Group::stylus, false});
    (void)summary.update(HardwareStatus::stylusRegistered, true);
    const auto lost = summary.reset();
    require(lost[2] == (Edge {Group::stylus, false}));
    require(summary.update(HardwareStatus::stylusRegistered, true) ==
        Edge {Group::stylus, true});
}

void aRunKeepsTheStylusPluggedAcrossBoots()
{
    using Device = HardwareInputRun::Device;
    HardwareInputRun run;
    run.begin();
    require(run.request(Device::stylus, true));
    StylusRig first;
    run.attach(first.shared);
    require(first.input.stylusConnected());
    require(!first.input.keyboardConnected() && !first.input.mouseConnected());
    (void)run.detach();
    StylusRig second;
    run.attach(second.shared);
    require(second.input.stylusConnected());
    require(run.request(Device::stylus, false));
    require(!second.input.stylusConnected());
    (void)run.detach();
    run.end();
    run.begin();
    StylusRig third;
    run.attach(third.shared);
    require(!third.input.stylusConnected());
    (void)run.detach();
    run.end();
}

} // namespace

int main()
{
    androidReadsThePensOwnTiltAndOrientation();
    theTiltKeepsLinuxsSigns();
    pressureAndDistanceAreFractionsOfTheirRanges();
    thePenHoversTouchesAndLeaves();
    aTouchCanComeAndGoWithoutHovering();
    valuesOutsideTheRangesAreClamped();
    theButtonsAreThePensWhileItIsInRange();
    theStylusIsPluggedOnItsOwnAndRegisters();
    aGuestWithoutAStylusDropsIt();
    theApplicationHearsTheStylusRegister();
    aRunKeepsTheStylusPluggedAcrossBoots();
    return EXIT_SUCCESS;
}
