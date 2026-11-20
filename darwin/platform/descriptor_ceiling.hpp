// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <cstdint>
#include <string>

namespace uml::platform {

// This process's open-descriptor ceiling, as the kernel applies it.
struct DescriptorCeiling final {
    std::uint64_t soft {};
    std::uint64_t hard {};
    /* The kernel's own per-process cap. However high the soft limit is set, no
     * descriptor is ever allocated past this; zero when the host will not say.
     */
    std::uint64_t perProcess {};

    // The number that actually decides how many descriptors this process gets.
    [[nodiscard]] std::uint64_t effective() const noexcept
    {
        if (perProcess != 0 && perProcess < soft)
            return perProcess;
        return soft;
    }
};

[[nodiscard]] DescriptorCeiling descriptorCeiling() noexcept;

// One line naming that ceiling, for a startup note or a failure.
[[nodiscard]] std::string describeDescriptorCeiling();

/* Raise the soft open-descriptor ceiling as far as the host permits, and
 * return the soft ceiling in force afterwards. An iOS application starts with
 * a small one, and a device that holds a host descriptor for each guest object
 * runs out long before the host would: the GPU transport for every mapped
 * blob, darwinfs for every file the guest has open on a share.
 */
std::uint64_t raiseDescriptorCeiling() noexcept;

} // namespace uml::platform
