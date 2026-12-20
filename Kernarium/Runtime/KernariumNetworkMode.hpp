// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "KernariumRuntime.h"

#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

namespace kernarium::network {

/* The emulator's option that chooses an Android guest's network. */
inline constexpr std::string_view optionPrefix {"--network-mode="};

/* The kernel argument that tells the guest the same choice. The launcher owns
 * it: the release's command-line file cannot set it (it is a launcher
 * prefix). It becomes ro.boot.kernarium.net_mode, which the guest's network
 * setup and its host network service read; android/lineage-24/README.md owns
 * what the guest does with it. */
inline constexpr std::string_view bootPrefix {"androidboot.kernarium.net_mode="};

/* The word of a KERNARIUM_RUNTIME_NETWORK_ value, the same for the emulator's
 * option and the guest's property; empty for a value the runtime does not
 * know. */
[[nodiscard]] constexpr std::string_view modeName(std::uint32_t mode) noexcept
{
    switch (mode) {
    case KERNARIUM_RUNTIME_NETWORK_HOST:
        return "host";
    case KERNARIUM_RUNTIME_NETWORK_TPROXY:
        return "tproxy";
    case KERNARIUM_RUNTIME_NETWORK_NONE:
        return "null";
    default:
        return {};
    }
}

[[nodiscard]] inline std::string optionArgument(std::uint32_t mode)
{
    return std::string {optionPrefix} + std::string {modeName(mode)};
}

[[nodiscard]] inline std::string bootArgument(std::uint32_t mode)
{
    return std::string {bootPrefix} + std::string {modeName(mode)};
}

/* The kernel argument that keeps the tproxy proxy from listening on the host
 * for the guest's TCP listeners. The application's virtual network is reached
 * from outside through its port forwards alone, which the runtime serves in
 * that mode; the other modes have no proxy. A launch with ADB over TCP leaves
 * it out: its test driver reaches adbd through the proxy's listener. */
inline constexpr std::string_view proxyListenersOff {"darwin_net.proxy_listeners=0"};

/* The kernel arguments a mode adds to the run, beyond the emulator's own. */
[[nodiscard]] inline std::vector<std::string> kernelArguments(std::uint32_t mode)
{
    if (mode == KERNARIUM_RUNTIME_NETWORK_TPROXY)
        return {std::string {proxyListenersOff}};
    return {};
}

} // namespace kernarium::network
