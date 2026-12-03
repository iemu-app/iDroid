// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "period_clock.hpp"
#include "platform/microphone_authorization.hpp"

#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>

namespace uml::audio {

/* The user's Microphone setting and the system's permission behind it.
 *
 * A guest records from the real microphone only while the switch is on and
 * the system has granted access. The switch is off until the user turns it
 * on, and nothing here reads, opens or asks about the microphone until then:
 * enable() is the one call that can show the system's permission prompt, and
 * it belongs to the user's act of turning the setting on. restore() carries an
 * earlier choice into a new run and never asks.
 *
 * Own it with std::make_shared. Any thread may call any member. */
class MicrophoneSwitch final
    : public std::enable_shared_from_this<MicrophoneSwitch> {
public:
    enum class State : std::uint8_t {
        // The user has not turned it on.
        off,
        // On, but the system has not been asked yet (an earlier choice was
        // restored; the user turns the setting off and on to be asked).
        unasked,
        // Waiting for the user's answer to the system prompt.
        asking,
        // On, but the system refuses access. The guest records silence.
        denied,
        // On and permitted: a recording guest hears the microphone.
        on,
    };

    /* What the guest's recording gets, as its capture source last reported
     * it (`reportCapture`). */
    enum class Capture : std::uint8_t {
        // The guest does not record (standby alone is not recording).
        idle,
        // The guest records and hears the microphone.
        recording,
        // The guest records and gets silence: the setting is off, the system
        // has not granted access, or the microphone could not start.
        silenced,
    };

    explicit MicrophoneSwitch(
        std::shared_ptr<platform::MicrophoneAuthorization> authorization);

    /* The user turned the setting on. Asks the system if it has never been
     * asked, and then runs `answered`, if given, with the state the answer
     * leaves, on whichever thread the system answers on. */
    State enable(std::function<void(State)> answered = {});
    /* An earlier "on" carried into this run; asks nothing. */
    State restore();
    void disable();

    [[nodiscard]] State state() const;
    /* Whether captured audio may flow: on, and permitted right now. */
    [[nodiscard]] bool active() const;

    /* A camera of the guest is open in video mode, so the guest is about to
     * record sound: the capture source opens the microphone before the guest
     * starts to, and the recording does not begin with the silence of the
     * system opening it. A hint only: it changes neither the setting nor the
     * permission, and the microphone opens only while `active()` holds. Any
     * thread may call it; the capture source's wake-up carries the change. */
    void setStandby(bool standby);
    [[nodiscard]] bool standby() const;

    /* The capture source's wake-up for a change. */
    void setWaker(std::shared_ptr<const Waker> waker);
    void clearWaker(const Waker* expected);

    /* The capture source's report of what the guest's recording gets, on the
     * transport worker: when the guest starts or stops recording, and when
     * the setting or the permission changes what a recording guest gets. The
     * observer hears each change once. */
    void reportCapture(Capture capture);
    [[nodiscard]] Capture capture() const;
    /* Sets, or with an empty function clears, the one observer of the
     * capture: it is told the capture in force at once and each change after,
     * on the thread that reports it, and returns promptly. It runs with a lock
     * held, which is what makes replacing it wait for a call in progress: once
     * this returns no call to the previous observer is running, and the
     * observer must not call this. */
    void setCaptureObserver(std::function<void(Capture)> observer);

private:
    void changed();

    std::shared_ptr<platform::MicrophoneAuthorization> authorization_;
    mutable std::mutex lock_;
    std::shared_ptr<const Waker> waker_;
    bool wanted_ {};
    bool asking_ {};
    bool standby_ {};
    /* The capture and its observer, apart from the setting's lock: the
     * observer runs under this one. */
    mutable std::mutex captureLock_;
    Capture capture_ {Capture::idle};
    std::function<void(Capture)> captureObserver_;
};

[[nodiscard]] const char* describe(MicrophoneSwitch::State state) noexcept;
[[nodiscard]] const char* describe(MicrophoneSwitch::Capture capture) noexcept;

} // namespace uml::audio
