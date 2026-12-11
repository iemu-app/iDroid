// SPDX-License-Identifier: GPL-2.0-or-later

#include "playback_output_recovery.hpp"
#include "require.hpp"

#include <chrono>
#include <optional>

namespace {

using uml::audio::EngineHealth;
using uml::audio::HandbackAction;
using uml::audio::handback;
using uml::audio::interruptionTakesOutput;
using uml::audio::MuteLog;
using uml::audio::mustReplaceEngine;
using uml::audio::OutputRoute;
using uml::audio::ResumeResult;
using uml::audio::RouteWait;
using uml::audio::routeChangeRestartsOutput;
using uml::audio::SessionRelease;
using uml::audio::WaitCause;
using uml::testing::require;
using namespace std::chrono;

const RouteWait::Clock::time_point origin {seconds(1000)};

// An engine is started as it is only when it is trusted and its output node
// reports a route.
void anEngineWithoutARouteIsNeverStarted()
{
    require(!mustReplaceEngine(false, true), "a trusted engine with a route runs");
    require(mustReplaceEngine(false, false),
        "an output node with no format is replaced, not started");
    require(mustReplaceEngine(true, true), "a stale engine is replaced");
    require(mustReplaceEngine(true, false), "and so is one with no route too");

    EngineHealth health;
    require(!health.mustReplace(true) && !health.stale(),
        "a new engine is fit to start");
    require(health.mustReplace(false), "unless its route is gone");
}

// Releasing a stream does not touch the engine's health; evidence does.
void evidenceMakesAnEngineStale()
{
    EngineHealth health;
    health.configurationChanged(true, true, true);
    require(!health.stale(),
        "the engine's own change with the session held and a route is routine");
    health.configurationChanged(false, false, true);
    require(!health.stale(),
        "a route change of the session says nothing about the engine while "
        "its output still has a route");

    health.configurationChanged(true, false, true);
    require(health.stale() && health.mustReplace(true),
        "the engine's own change with no session held means the route went "
        "with it");
    health.replaced();
    require(!health.stale() && !health.mustReplace(true),
        "a fresh engine is fit to start");

    health.configurationChanged(false, true, false);
    require(health.stale(),
        "a change that leaves the output node without a route stales the "
        "engine, whoever reported it");
    health.replaced();

    health.invalidate();
    require(health.mustReplace(true), "a failed start invalidates the engine");
}

// A stale mark stays until the engine is replaced: a later routine change does
// not clear it.
void aStaleMarkOutlivesRoutineChanges()
{
    EngineHealth health;
    health.invalidate();
    health.configurationChanged(true, true, true);
    require(health.stale(), "a routine change does not make an engine trusted");
    health.replaced();
    require(!health.stale(), "only a replacement does");
}

// The wait for the route is bounded, asking again does not extend it, and it
// can be begun again once it has ended.
void theWaitForTheRouteIsBounded()
{
    RouteWait wait;
    require(!wait.waiting() && !wait.expired(origin + hours(1)),
        "a sink that is not waiting never expires");

    wait.begin(origin, WaitCause::route);
    require(wait.waiting(), "the wait begins");
    require(!wait.expired(origin + RouteWait::limit - nanoseconds(1)),
        "it has not expired a nanosecond before its limit");
    require(wait.expired(origin + RouteWait::limit),
        "it expires at its limit");

    wait.begin(origin + RouteWait::limit - seconds(1), WaitCause::route);
    require(wait.expired(origin + RouteWait::limit),
        "asking again does not extend a wait that is under way");

    wait.end();
    require(!wait.waiting() && !wait.expired(origin + hours(1)),
        "a wait that has ended does not expire");

    const auto later = origin + minutes(5);
    wait.begin(later, WaitCause::route);
    require(!wait.expired(later + RouteWait::limit - nanoseconds(1)) &&
            wait.expired(later + RouteWait::limit),
        "a new wait has a full limit of its own");
}

// The limit and the cadence are the named constants the sink uses.
void theBoundAndTheCadenceAreNamed()
{
    require(uml::audio::routeWaitLimit == seconds(15) &&
            RouteWait::limit == uml::audio::routeWaitLimit,
        "the wait for the output is bounded at 15 s");
    require(uml::audio::routeRetryInterval == seconds(1),
        "and asks again once a second");
}

// A wait says what it awaits, and asking again with another cause changes
// that without extending the deadline.
void aWaitSaysWhatItAwaits()
{
    RouteWait wait;
    wait.begin(origin, WaitCause::session);
    require(wait.cause() == WaitCause::session, "a refused session is awaited");
    wait.begin(origin + seconds(5), WaitCause::route);
    require(wait.cause() == WaitCause::route,
        "and the route once the session is there");
    require(wait.expired(origin + RouteWait::limit),
        "the deadline stays that of the first request");
}

// An interruption ends a wait, and the route is asked about afresh, with a
// full limit, when the interruption ends.
void anInterruptionRestartsTheDeadline()
{
    RouteWait wait;
    wait.begin(origin, WaitCause::route);
    wait.end();
    require(!wait.expired(origin + hours(1)),
        "an interruption that outlasts the limit expires nothing");
    const auto resumed = origin + minutes(2);
    wait.begin(resumed, WaitCause::route);
    require(!wait.expired(resumed + RouteWait::limit - nanoseconds(1)) &&
            wait.expired(resumed + RouteWait::limit),
        "the route is asked about with a full limit of its own");
}

// What the device thread does with the result of the thread that takes the
// session and the engine back.
void aHandbackActsOnWhatIsCurrent()
{
    auto act = [](ResumeResult result, bool interrupted, bool changed) {
        return handback(result, interrupted, changed);
    };
    require(act(ResumeResult::ready, false, false) == HandbackAction::play,
        "an engine that runs plays");
    require(act(ResumeResult::ready, false, true) == HandbackAction::askAgain,
        "an engine the route or its configuration changed under while it "
        "started is asked for again, not played");
    require(act(ResumeResult::noRoute, false, false) ==
            HandbackAction::waitForRoute,
        "a session that took with no route waits for the route, with the "
        "deadline");
    require(act(ResumeResult::noRoute, false, true) ==
            HandbackAction::waitForRoute,
        "whatever changed meanwhile");
    require(act(ResumeResult::sessionRefused, false, false) ==
            HandbackAction::stayMuted,
        "a session another app holds stays muted");
    require(act(ResumeResult::engineFailed, false, false) ==
            HandbackAction::fail,
        "an engine that would not start is a failure");
    for (const auto result : {ResumeResult::sessionRefused, ResumeResult::noRoute,
             ResumeResult::engineFailed, ResumeResult::ready}) {
        require(act(result, true, false) == HandbackAction::stayMuted &&
                act(result, true, true) == HandbackAction::stayMuted,
            "an interruption that began meanwhile owns the stream again, "
            "whatever the result was");
    }
}

// A route change restarts an output that plays only when the output's ports
// or sample rate are not those it started on.
void aRouteChangeThatKeepsTheOutputRestartsNothing()
{
    const OutputRoute speaker {.ports = "Speaker/speaker;", .sampleRate = 48000.0};
    const OutputRoute headphones {
        .ports = "Headphones/wired;", .sampleRate = 48000.0};
    require(!routeChangeRestartsOutput(true, speaker, speaker),
        "a change that leaves the ports and the rate restarts nothing");
    require(routeChangeRestartsOutput(true, speaker, headphones),
        "another output port restarts the output");
    require(routeChangeRestartsOutput(true, speaker,
                {.ports = speaker.ports, .sampleRate = 44100.0}),
        "and so does another sample rate on the same port");
    require(routeChangeRestartsOutput(false, speaker, speaker),
        "an output that does not play is set up again whatever changed");
    require(routeChangeRestartsOutput(true, std::nullopt, speaker),
        "and so is one that never started");
}

// Only an interruption reported for a time the app was suspended leaves the
// output to the sink.
void anInterruptionWhileSuspendedTakesNothing()
{
    require(interruptionTakesOutput(0, false),
        "another app's session takes the output");
    require(interruptionTakesOutput(2, false),
        "so does the built-in microphone muted");
    require(interruptionTakesOutput(4, false),
        "and a route disconnected");
    require(!interruptionTakesOutput(1, false),
        "an interruption of the suspended app does not take it now");
    require(!interruptionTakesOutput(0, true),
        "nor does one flagged as reported while suspended");
}

// The session a released stream leaves goes after the delay unless a start
// keeps it, and asking again does not postpone it.
void aReleasedSessionGoesLater()
{
    require(uml::audio::sessionReleaseDelay == seconds(2) &&
            SessionRelease::delay == uml::audio::sessionReleaseDelay,
        "a released session is kept for 2 s");
    SessionRelease release;
    require(!release.pending() && !release.due(origin + hours(1)),
        "nothing is released before a stream lets go");

    release.schedule(origin);
    require(release.pending() && release.deadline() == origin + seconds(2),
        "a release is due 2 s after the stream let go");
    require(!release.due(origin + seconds(2) - nanoseconds(1)) &&
            release.due(origin + seconds(2)),
        "and not a nanosecond before");

    release.schedule(origin + seconds(1));
    require(release.deadline() == origin + seconds(2),
        "a stream set up again after its release does not postpone it");

    release.cancel();
    require(!release.pending() && !release.due(origin + hours(1)),
        "a start keeps the session");

    release.schedule(origin + minutes(1));
    require(release.due(origin + minutes(1) + seconds(2)),
        "a later release has a full delay of its own");
}

// Every mute is counted by its cause; one that follows a recovery closely is
// not logged on its own, and those are reported together at most once per
// flap interval.
void everyMuteIsCounted()
{
    MuteLog log;
    require(log.began(MuteLog::Cause::sessionRefused, origin),
        "the first mute is logged");
    log.resumed(origin + seconds(1));
    require(!log.began(MuteLog::Cause::interruption, origin + seconds(5)),
        "a mute within the flap interval of a recovery is not logged");
    require(log.takeQuiet(origin + seconds(6)) == 1,
        "but it is reported together with the others left unlogged");
    log.resumed(origin + seconds(6));
    require(!log.began(MuteLog::Cause::restart, origin + seconds(8)),
        "the next flap is not logged either");
    log.resumed(origin + seconds(9));
    require(log.takeQuiet(origin + seconds(9)) == 0,
        "and not reported again within the flap interval");
    require(!log.began(MuteLog::Cause::interruption, origin + seconds(15)),
        "a flap keeps counting");
    require(log.takeQuiet(origin + seconds(16)) == 2,
        "and the report after the interval counts every mute left unlogged");
    require(log.takeQuiet(origin + minutes(5)) == 0,
        "a report says each mute once");
    require(log.began(MuteLog::Cause::noRoute, origin + seconds(16) +
                MuteLog::flapInterval + seconds(1)),
        "a mute well after the last recovery is logged again");

    require(log.total() == 5 && log.count(MuteLog::Cause::interruption) == 2 &&
            log.count(MuteLog::Cause::sessionRefused) == 1 &&
            log.count(MuteLog::Cause::noRoute) == 1 &&
            log.count(MuteLog::Cause::restart) == 1,
        "every mute is counted by its cause, logged or not");
}

} // namespace

int main()
{
    anEngineWithoutARouteIsNeverStarted();
    evidenceMakesAnEngineStale();
    aStaleMarkOutlivesRoutineChanges();
    theWaitForTheRouteIsBounded();
    theBoundAndTheCadenceAreNamed();
    aWaitSaysWhatItAwaits();
    anInterruptionRestartsTheDeadline();
    aHandbackActsOnWhatIsCurrent();
    aRouteChangeThatKeepsTheOutputRestartsNothing();
    anInterruptionWhileSuspendedTakesNothing();
    aReleasedSessionGoesLater();
    everyMuteIsCounted();
    return 0;
}
