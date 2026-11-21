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
    std::puts("PASS: ADB authorization goes off only when a launch says so");
    return EXIT_SUCCESS;
}
