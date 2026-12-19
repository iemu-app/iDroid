// SPDX-License-Identifier: GPL-2.0-or-later

#include "audio_session_hold.hpp"
#include "require.hpp"

namespace {

using uml::audio::session::SessionHold;
using uml::testing::require;

// With no hold, the last release deactivates the session, as it always has.
void releaseWithoutAHoldDeactivates()
{
    SessionHold hold;
    hold.acquired();
    require(hold.lastReleased(), "the last release deactivates the session");
    require(!hold.keeping(), "nothing keeps a session no one holds");
    require(!hold.set(false), "clearing a hold that was never set does nothing");
}

// A hold keeps the session through the last release, and clearing it
// deactivates the session then, once.
void aHoldKeepsTheSessionUntilItIsCleared()
{
    SessionHold hold;
    require(!hold.set(true), "setting the hold activates and deactivates nothing");
    hold.acquired();
    require(!hold.lastReleased(), "the held session stays active");
    require(hold.keeping(), "the hold keeps a session no client needs");
    require(!hold.set(true), "setting the hold again changes nothing");
    require(hold.keeping(), "the hold still keeps the session");
    require(hold.set(false), "clearing the hold deactivates the kept session");
    require(!hold.keeping(), "nothing is kept once the hold is cleared");
    require(!hold.set(false), "clearing it again deactivates nothing");
}

// A client that takes a kept session owns it again: clearing the hold under it
// deactivates nothing, and its own release decides as it would without a hold.
void aClientThatTakesTheKeptSessionOwnsIt()
{
    SessionHold hold;
    (void)hold.set(true);
    hold.acquired();
    require(!hold.lastReleased(), "the held session stays active");
    hold.acquired();
    require(!hold.keeping(), "the session is the client's again");
    require(!hold.set(false), "clearing the hold under a client deactivates nothing");
    require(hold.lastReleased(), "the client's release deactivates the session");
}

// A hold set while a client plays keeps the session from that client's
// release on.
void aHoldSetWhileAClientPlays()
{
    SessionHold hold;
    hold.acquired();
    (void)hold.set(true);
    require(!hold.keeping(), "a session a client needs is not the hold's");
    require(!hold.lastReleased(), "the client's release keeps the held session");
    require(hold.held() && hold.keeping(), "the hold keeps it");
    require(hold.set(false), "clearing the hold deactivates it");
}

// A hold cleared before the last release is no hold at that release.
void aHoldClearedBeforeTheReleaseKeepsNothing()
{
    SessionHold hold;
    (void)hold.set(true);
    hold.acquired();
    require(!hold.set(false), "a session a client needs is not deactivated");
    require(!hold.held(), "the hold is cleared");
    require(hold.lastReleased(), "the release deactivates the session");
}

} // namespace

int main()
{
    releaseWithoutAHoldDeactivates();
    aHoldKeepsTheSessionUntilItIsCleared();
    aClientThatTakesTheKeptSessionOwnsIt();
    aHoldSetWhileAClientPlays();
    aHoldClearedBeforeTheReleaseKeepsNothing();
    return 0;
}
