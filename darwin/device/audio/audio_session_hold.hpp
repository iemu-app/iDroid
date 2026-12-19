// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

namespace uml::audio::session {

/* The application's hold on the process's one audio session
 * (audio_session.hpp). While it is set, the release of the last client that
 * needs the session leaves the session active instead of deactivating it;
 * clearing the hold then deactivates the session, unless a client has taken
 * it since, whose own release decides again. The hold activates nothing. The
 * decision is plain data, so that a test can check it without an audio
 * session: audio_session.mm asks it under the session's lock and deactivates
 * the session when it says so. */
class SessionHold final {
public:
    /* The last client that needed the session released it. Returns whether
     * the session is deactivated now; false while the hold keeps it. */
    [[nodiscard]] constexpr bool lastReleased() noexcept
    {
        keeping_ = held_;
        return !held_;
    }

    /* A client took the session: a session the hold kept is that client's
     * again. */
    constexpr void acquired() noexcept { keeping_ = false; }

    /* Sets (`on`) or clears the hold. Returns whether the session is
     * deactivated now: a cleared hold that kept it through the last release. */
    [[nodiscard]] constexpr bool set(bool on) noexcept
    {
        held_ = on;
        if (on || !keeping_)
            return false;
        keeping_ = false;
        return true;
    }

    [[nodiscard]] constexpr bool held() const noexcept { return held_; }

    /* The hold keeps active a session that no client needs. */
    [[nodiscard]] constexpr bool keeping() const noexcept { return keeping_; }

private:
    bool held_ {};
    bool keeping_ {};
};

} // namespace uml::audio::session
