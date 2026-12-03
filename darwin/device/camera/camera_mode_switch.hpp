// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "camera_device.hpp"

#include <functional>
#include <mutex>
#include <optional>

namespace uml::camera {

/* The application's way to change a running camera device's mode
 * (`CameraMode`), from a thread of its own.
 *
 * `set` keeps the newest mode asked for and wakes the device's worker, which
 * takes it (`take`) and switches: a live session that turns blocked ends its
 * captures and closes the platform's session, and a blocked one that turns live
 * starts the captures its running streams want. The control is given to the
 * device through `CameraDeviceOptions::modeSwitch`; a device attaches while it
 * exists, and a mode set while none is attached waits for the next to attach.
 * Every method is safe to call from any thread. */
class CameraModeSwitch final {
public:
    void set(CameraMode mode)
    {
        // The wake-up only signals the worker's event descriptor; made under
        // the lock, it cannot reach a device that has detached.
        std::lock_guard lock(mutex_);
        pending_ = mode;
        if (wake_) wake_();
    }

    /* The device's side. */

    /* The device exists and `wake` makes its worker look (a call that only
     * signals the worker's event descriptor); `detach` is the device going
     * away. */
    void attach(std::function<void()> wake)
    {
        std::lock_guard lock(mutex_);
        wake_ = std::move(wake);
        if (pending_ && wake_) wake_();
    }

    void detach() noexcept
    {
        std::lock_guard lock(mutex_);
        wake_ = {};
    }

    /* On the worker: the newest mode asked for since the last take, if any. */
    [[nodiscard]] std::optional<CameraMode> take()
    {
        std::lock_guard lock(mutex_);
        auto mode = pending_;
        pending_.reset();
        return mode;
    }

private:
    std::mutex mutex_;
    std::function<void()> wake_;
    std::optional<CameraMode> pending_;
};

} // namespace uml::camera
