// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "KernariumRuntime.h"

#include <cstdint>
#include <string>
#include <string_view>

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

} // namespace kernarium::network
