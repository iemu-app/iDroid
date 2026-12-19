// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <cstdint>
#include <stdexcept>
#include <string_view>

namespace kernarium::adb {

/* What an automation launch may say about the guest's ADB authorization. Only
 * the automation Android runtime (KERNARIUM_AUTOMATION_ADB_AUTH) reads it; the
 * release runtime carries neither the name nor this decision. */
inline constexpr std::string_view requestVariable {
    "KERNARIUM_ANDROID_ADB_AUTH"};

/* Whether an application port forward may be published: with authorization
 * off, a forward that listens beyond loopback must not reach adbd's TCP port. */
[[nodiscard]] inline bool permitsAppForward(
    const char* request, bool external, bool tcp, std::uint16_t guestPort)
{
    return request == nullptr || std::string_view{request} != "0" ||
        !external || !tcp || guestPort != 5555;
}

/* The androidboot.kernarium.adb_auth value for one launch. `request` is the
 * KERNARIUM_ANDROID_ADB_AUTH setting: "1", empty or unset keeps the stock
 * authorization prompt, "0" turns it off. Off gives whatever reaches adbd an
 * unauthenticated shell (and root on a userdebug diagnostics image, where it
 * also starts the guest's adb_root service), which only this device can: adbd
 * listens on vsock, which only the host application reaches, and on TCP only
 * when the launch asks (KERNARIUM_ANDROID_ADB_TCP), where the launch keeps
 * the guest's listeners on loopback. */
[[nodiscard]] inline std::string_view authorizationValue(const char* request)
{
    const std::string_view value {request != nullptr ? request : ""};
    if (value.empty() || value == "1")
        return "1";
    if (value != "0")
        throw std::invalid_argument(
            "KERNARIUM_ANDROID_ADB_AUTH must be 0 or 1");
    return "0";
}

} // namespace kernarium::adb
