// SPDX-License-Identifier: GPL-2.0-or-later

#include "KernariumAdbAuthorization.hpp"
#include "require.hpp"

#include <cstdio>
#include <cstdlib>
#include <stdexcept>
#include <string_view>

namespace {

using kernarium::adb::authorizationValue;
using uml::testing::require;
using uml::testing::requireThrows;

/* Authorization stays on unless a launch says "0", and a launch that says
 * anything else is told so rather than guessed at. adbd is reached over vsock
 * and, when asked, a loopback TCP listener, so "0" needs nothing more. */
void authorizationStaysOnUnlessTheLaunchTurnsItOff()
{
    for (const char* request : {static_cast<const char*>(nullptr), "", "1"})
        require(authorizationValue(request) == "1",
            "an unset or '1' request keeps authorization on");
    require(authorizationValue("0") == "0", "'0' turns authorization off");
    for (const char* request : {"2", "off", "true", " 0", "00", "-1"})
        requireThrows<std::invalid_argument>(
            [&] { (void)authorizationValue(request); },
            "an unknown request was accepted");
    require(kernarium::adb::requestVariable == "KERNARIUM_ANDROID_ADB_AUTH",
        "the launch setting's name");
}

} // namespace

int main()
{
    authorizationStaysOnUnlessTheLaunchTurnsItOff();
    require(!kernarium::adb::permitsAppForward("0", true, true, 5555),
        "authorization off cannot expose the guest's ADB TCP port");
    require(kernarium::adb::permitsAppForward("0", false, true, 5555),
        "authorization off can still use loopback");
    require(kernarium::adb::permitsAppForward("0", true, false, 5555),
        "ADB is not a UDP service");
    require(kernarium::adb::permitsAppForward("0", true, true, 5556),
        "a different TCP service does not expose adbd");
    require(kernarium::adb::permitsAppForward("1", true, true, 5555),
        "authorization on allows a remote forward");
    std::puts("PASS: ADB authorization goes off only when a launch says so, "
              "and then publishes no remote forward to adbd");
    return EXIT_SUCCESS;
}
