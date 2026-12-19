// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <array>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>

namespace uml::audio {

/* An engine that is stale, or whose output node reports no format, is not
 * started as it is. */
[[nodiscard]] constexpr bool mustReplaceEngine(bool stale, bool routeUp) noexcept
{
    return stale || !routeUp;
}

/* Whether the host output's engine may be started as it is. An AVAudioEngine
 * is bound to the output route it was made on. While the app is in the
 * background with its session inactive, iOS takes that route away: the
 * engine's output node then reports no format, starting it fails for the rest
 * of the run, and nothing done to that engine (reconnecting it, preparing it
 * again, taking the session again) brings it back. Only an engine made after
 * the route is there again works, so an engine that was caught by the loss is
 * replaced, never started.
 *
 * Releasing a stream and taking the session back is routine in the
 * foreground, and does not harm the engine, so it does not replace it; the
 * evidence does: the output node has no format, an engine configuration change
 * arrived while the sink held no session, or a start failed. */
class EngineHealth final {
public:
    /* The engine is replaced before it is started. `routeUp` is whether its
     * output node reports a format. */
    [[nodiscard]] bool mustReplace(bool routeUp) const noexcept
    {
        return mustReplaceEngine(stale_, routeUp);
    }

    [[nodiscard]] bool stale() const noexcept { return stale_; }

    void invalidate() noexcept { stale_ = true; }

    /* A fresh engine took the place of the old one. */
    void replaced() noexcept { stale_ = false; }

    /* The engine, or the audio route under it, changed. `fromEngine` is true
     * for the engine's own configuration-change notification and false for a
     * route change of the session; `sessionHeld` is whether the sink held the
     * session when it arrived. An engine's notification without the session
     * means the route went with it, and an output node without a format
     * means the route is gone, whoever said so. */
    void configurationChanged(
        bool fromEngine, bool sessionHeld, bool routeUp) noexcept
    {
        if (!routeUp || (fromEngine && !sessionHeld))
            stale_ = true;
    }

private:
    bool stale_ {};
};

/* How long a sink whose output cannot start yet keeps asking, and how often.
 * The route comes back some seconds after the app returns, and nothing
 * announces it, so a sink that starts into a missing route plays muted (the
 * stream keeps its clock) and starts the output again with a fresh engine every
 * `routeRetryInterval`, on the poll that already asks whether another app let
 * go of the session. The same wait covers a session the system would not
 * activate at a start that is not an interruption (the app is not yet active
 * when the guest resumes). After `routeWaitLimit` the output has failed and the
 * usual failure notice is given; only a later change of the route or a new
 * start asks again. */
inline constexpr std::chrono::seconds routeRetryInterval(1);
inline constexpr std::chrono::seconds routeWaitLimit(15);

/* The wait's budget is awake time. A look at the wait that comes this long
 * after the one before it (three polls) means the thread did not run: the app
 * was suspended, and the clock the wait reads counts through a suspension. */
inline constexpr std::chrono::seconds routeWaitGap(3);

/* What the sink waits for. It names the cause in its notices, so that a log
 * tells a refused activation from a missing route. */
enum class WaitCause : std::uint8_t {
    // The output node has no route.
    route,
    // The system would not activate the session.
    session,
    // The output of a stream with a cushion did not start or restart.
    restart,
};

/* The deadline of that wait. A wait ends when the output runs, when the stream
 * stops, is released or is configured again, and when an interruption takes
 * the stream: the interruption owns the mute then, has its own way back, and
 * the route is asked about afresh when it ends, with a full limit.
 *
 * Its budget is awake time: `look` moves the deadline on by a gap that was a
 * suspension, and owes one attempt, which comes before any expiry, so that a
 * wait that slept through a suspension never expires at the wake with no
 * attempt made. */
class RouteWait final {
public:
    using Clock = std::chrono::steady_clock;

    static constexpr auto limit = routeWaitLimit;
    static constexpr auto gap = routeWaitGap;

    /* Starts waiting at `now`, unless a wait is under way: asking again does
     * not extend it, but says what is awaited now. */
    void begin(Clock::time_point now, WaitCause cause) noexcept
    {
        cause_ = cause;
        if (!waiting_) {
            waiting_ = true;
            since_ = now;
            looked_ = now;
            owed_ = false;
        }
    }

    void end() noexcept
    {
        waiting_ = false;
        owed_ = false;
    }

    [[nodiscard]] bool waiting() const noexcept { return waiting_; }

    [[nodiscard]] WaitCause cause() const noexcept { return cause_; }

    /* The wait is looked at, on the device thread, at every turn and wherever
     * a call that may have blocked ended (a failure site, the beginning of an
     * interruption). When more than `gap` passed since the last look the
     * thread was not running: all
     * of that but the interval of an ordinary turn is not budget, and the
     * answer is how long the gap was (zero for an ordinary turn). One attempt
     * is owed before the wait may expire, unless its budget was spent before
     * the gap: a thread that stalls again and again then never keeps a wait
     * from ending. */
    [[nodiscard]] Clock::duration look(Clock::time_point now) noexcept
    {
        if (!waiting_)
            return Clock::duration::zero();
        const auto passed = now - looked_;
        const bool spent = looked_ - since_ >= limit;
        looked_ = now;
        if (passed <= gap)
            return Clock::duration::zero();
        since_ += passed - routeRetryInterval;
        if (!spent)
            owed_ = true;
        return passed;
    }

    /* An attempt to start the output was made, or the poll that makes it
     * found it must not (another app plays). */
    void attempted() noexcept { owed_ = false; }

    [[nodiscard]] bool attemptOwed() const noexcept { return owed_; }

    [[nodiscard]] bool expired(Clock::time_point now) const noexcept
    {
        return waiting_ && !owed_ && now - since_ >= limit;
    }

private:
    bool waiting_ {};
    bool owed_ {};
    WaitCause cause_ {WaitCause::route};
    Clock::time_point since_ {};
    Clock::time_point looked_ {};
};

/* What a failed start or restart of the output is. A stream with the cushion's
 * slots on iOS waits for the output in the mute, with the wait's deadline, so
 * that the sound it holds is kept; only the expiry gives up. Everything else
 * fails as it always did: a stream with no cushion, a platform with no mute to
 * wait in, and a failure that is an exception. */
enum class FailureAction : std::uint8_t {
    // The output fails: its periods go back, the session is given back.
    fail,
    // The output waits and is asked again.
    wait,
    // The wait's deadline has passed: the wait ends (see ExpiryAction).
    expire,
};

[[nodiscard]] constexpr FailureAction failureAction(bool cushionSlots,
    bool muteAvailable, bool raised, bool expired) noexcept
{
    if (!cushionSlots || !muteAvailable || raised)
        return FailureAction::fail;
    return expired ? FailureAction::expire : FailureAction::wait;
}

/* How a wait whose deadline passed ends, whoever sees it, the poll or a site:
 * every ticket is retired, once (the wait is over, so no second look finds it
 * expired), the session is given back, the failure is said, and the stream
 * keeps running, so that the next change of the route or the next start asks
 * the output again. */
struct ExpiryAction final {
    // The player stops and the engine pauses first, so that the periods that
    // go back are not played later and no output runs without a session.
    bool stopOutput {};
    bool retireTickets {};
    bool releaseSession {};
    bool sayFailure {};
    bool keepRunning {};
    bool endWait {};

    [[nodiscard]] constexpr bool operator==(const ExpiryAction&) const noexcept =
        default;
};

[[nodiscard]] constexpr ExpiryAction expiryAction() noexcept
{
    return {.stopOutput = true,
        .retireTickets = true,
        .releaseSession = true,
        .sayFailure = true,
        .keepRunning = true,
        .endWait = true};
}

/* What the muted sink does at a turn of the device thread, from what it knows.
 * Nothing activates a session unless the stream runs and is muted (the guest's
 * stop ends both), no attempt is made over one in flight, an expired wait ends
 * before it asks again, and an attempt waits for the poll and for the other
 * apps to be quiet. */
enum class PollAction : std::uint8_t {
    idle,
    // The wait ends (ExpiryAction).
    expire,
    // The session and the engine are taken back, on another thread.
    attempt,
    // The poll was due and another app plays: no attempt.
    declined,
};

struct PollInputs final {
    bool running {};
    bool muted {};
    bool resumptionInFlight {};
    bool interrupted {};
    bool expired {};
    bool pollDue {};
    bool otherAudioPlaying {};
};

[[nodiscard]] constexpr PollAction pollAction(const PollInputs& in) noexcept
{
    if (!in.running || !in.muted)
        return PollAction::idle;
    if (!in.resumptionInFlight && !in.interrupted && in.expired)
        return PollAction::expire;
    if (in.resumptionInFlight || !in.pollDue)
        return PollAction::idle;
    return in.otherAudioPlaying ? PollAction::declined : PollAction::attempt;
}

/* Whether the thread that takes the session back may activate it. An attempt
 * the system did not advise (the poll's, or the end of an interruption with no
 * advice to resume) of a stream with the cushion's sound checks that no other
 * app plays immediately before, inside the session's own guard, which is the
 * only place that keeps another app's session from being taken; one that the
 * system advised is not asked again. */
[[nodiscard]] constexpr bool mayActivate(
    bool unadvised, bool otherAudioPlaying) noexcept
{
    return !unadvised || !otherAudioPlaying;
}

/* How an attempt to take the session and the engine back, made on another
 * thread, ended. */
enum class ResumeResult : std::uint8_t {
    // The system would not activate the session: another app still holds it.
    sessionRefused,
    // The activation was not made: what it was decided on moved (the session
    // was taken again, the mode is paused or the host holds the guest).
    superseded,
    // The session is active and the output has no route.
    noRoute,
    engineFailed,
    // The engine runs.
    ready,
};

enum class HandbackAction : std::uint8_t {
    // Stay muted and ask again after the next poll.
    stayMuted,
    // Stay muted and ask again at once: what the attempt started is obsolete.
    askAgain,
    // The session is ours; wait for the route, with the deadline.
    waitForRoute,
    fail,
    play,
};

/* What the device thread does with the attempt's result. A result is obsolete
 * when an interruption began since the attempt started (the interruption owns
 * the stream again, whatever the attempt found) or, for an engine that runs,
 * when the engine's configuration or the route changed since (the engine the
 * attempt started may be gone already), or another app plays
 * (`otherAudioPlaying` is read only for a stream that waits with a cushion). */
[[nodiscard]] constexpr HandbackAction handback(ResumeResult result,
    bool interruptedSince, bool changedSince,
    bool otherAudioPlaying = false) noexcept
{
    if (interruptedSince)
        return HandbackAction::stayMuted;
    switch (result) {
    case ResumeResult::sessionRefused:
    case ResumeResult::superseded:
        return HandbackAction::stayMuted;
    case ResumeResult::noRoute:
        return HandbackAction::waitForRoute;
    case ResumeResult::engineFailed:
        return HandbackAction::fail;
    case ResumeResult::ready:
        // The session is already taken; another app that plays is a reason to
        // stay muted, not to play over it.
        if (otherAudioPlaying)
            return HandbackAction::stayMuted;
        return changedSince ? HandbackAction::askAgain : HandbackAction::play;
    }
    return HandbackAction::fail;
}

/* The output route as the sink compares it across a route change of the
 * session: the output ports, by type and identifier, and the hardware's sample
 * rate. */
struct OutputRoute final {
    std::string ports;
    double sampleRate {};

    [[nodiscard]] bool operator==(const OutputRoute&) const = default;
};

/* Whether a route change of the session restarts the output. iOS posts route
 * changes that leave the output as it was, such as a category or mode set
 * again by another part of the app, and a restart stops the engine for as long
 * as the system takes to start it again. So an output that plays (`outputPlays`:
 * the stream runs unmuted, and the engine and the player run) restarts only
 * when its output ports or sample rate differ from those it `started` on. The
 * engine's own configuration change always restarts it. */
[[nodiscard]] inline bool routeChangeRestartsOutput(bool outputPlays,
    const std::optional<OutputRoute>& started, const OutputRoute& now)
{
    return !outputPlays || !started.has_value() || *started != now;
}

/* Whether the beginning of an interruption, as a system before iOS 27 reports
 * it, takes the output now. `reason` is the notification's
 * AVAudioSessionInterruptionReason. One reported for a time the app was
 * suspended (that reason, or the earlier was-suspended flag) took the session
 * while nothing ran: the sink that runs again has its own start or route
 * change to go by. Every other reason, a microphone muted or a route
 * disconnected included, deactivated the session. iOS 27 reports an
 * interruption only as the session becoming inactive, which always takes the
 * output. */
[[nodiscard]] constexpr bool interruptionTakesOutput(
    std::uint64_t reason, bool wasSuspended) noexcept
{
    // AVAudioSessionInterruptionReasonAppWasSuspended.
    constexpr std::uint64_t appWasSuspended = 1;
    return !wasSuspended && reason != appWasSuspended;
}

/* How long a sink keeps the session after its stream is released or set up
 * again before it gives the session back, unless a start takes it over first.
 * A guest that recovers from an underrun stops, releases, prepares and starts
 * its stream within milliseconds; a session given back in between may not be
 * given again while the app is not frontmost, and the stream would play muted
 * until the system relents. */
inline constexpr std::chrono::seconds sessionReleaseDelay(2);

/* The deadline of that release. */
class SessionRelease final {
public:
    using Clock = std::chrono::steady_clock;

    static constexpr auto delay = sessionReleaseDelay;

    /* The stream let go at `now`: the session goes at the deadline. Asking
     * again does not postpone a release that is already due to happen. */
    void schedule(Clock::time_point now) noexcept
    {
        if (!pending_) {
            pending_ = true;
            deadline_ = now + delay;
        }
    }

    /* A start keeps the session, or the session went another way. */
    void cancel() noexcept { pending_ = false; }

    [[nodiscard]] bool pending() const noexcept { return pending_; }

    [[nodiscard]] Clock::time_point deadline() const noexcept
    {
        return deadline_;
    }

    [[nodiscard]] bool due(Clock::time_point now) const noexcept
    {
        return pending_ && now >= deadline_;
    }

private:
    bool pending_ {};
    Clock::time_point deadline_ {};
};

/* The mutes of a playback sink, counted by cause, and which of them are
 * logged. A mute that begins within `flapInterval` of the last recovery is not
 * logged on its own, so that a session the system keeps taking back does not
 * log every second; it is counted all the same, and the mutes left unlogged
 * are reported together at most once per `flapInterval` (takeQuiet). */
class MuteLog final {
public:
    using Clock = std::chrono::steady_clock;

    static constexpr auto flapInterval = std::chrono::seconds(10);

    enum class Cause : std::uint8_t {
        // Another app took the session.
        interruption,
        // The system would not activate the session.
        sessionRefused,
        // The output has no route.
        noRoute,
        // The output restarts after a change of its route or its engine.
        restart,
    };
    static constexpr std::size_t causes = 4;

    /* A mute begins at `now`: true when it is to be logged. */
    [[nodiscard]] bool began(Cause cause, Clock::time_point now) noexcept
    {
        ++counts_[static_cast<std::size_t>(cause)];
        const bool logged = !resumedOnce_ || now - lastResumed_ > flapInterval;
        if (!logged)
            ++quiet_;
        return logged;
    }

    /* The output plays again. */
    void resumed(Clock::time_point now) noexcept
    {
        resumedOnce_ = true;
        lastResumed_ = now;
    }

    /* How many mutes went unlogged since the last report of them, when they
     * are to be reported now, and 0 otherwise. */
    [[nodiscard]] std::uint64_t takeQuiet(Clock::time_point now) noexcept
    {
        if (quiet_ == 0 ||
            (reportedOnce_ && now - lastReported_ < flapInterval))
            return 0;
        reportedOnce_ = true;
        lastReported_ = now;
        const auto quiet = quiet_;
        quiet_ = 0;
        return quiet;
    }

    [[nodiscard]] std::uint64_t count(Cause cause) const noexcept
    {
        return counts_[static_cast<std::size_t>(cause)];
    }

    [[nodiscard]] std::uint64_t total() const noexcept
    {
        std::uint64_t sum = 0;
        for (const auto count : counts_)
            sum += count;
        return sum;
    }

private:
    std::array<std::uint64_t, causes> counts_ {};
    std::uint64_t quiet_ {};
    bool resumedOnce_ {};
    bool reportedOnce_ {};
    Clock::time_point lastResumed_ {};
    Clock::time_point lastReported_ {};
};

} // namespace uml::audio
