// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <cstdint>
#include <functional>
#include <memory>

namespace uml::platform {

enum class HostBatteryStatus : std::uint8_t {
    unknown,
    charging,
    discharging,
    notCharging,
    full,
};

struct HostBatteryState final {
    std::uint8_t percentage {100};
    HostBatteryStatus status {HostBatteryStatus::charging};
    bool present {true};
    bool externalPower {true};
};

class HostBatteryProvider {
public:
    using ChangeObserver = std::function<void()>;

    virtual ~HostBatteryProvider() = default;

    [[nodiscard]] virtual HostBatteryState state() noexcept = 0;

    /* Called, on any thread, after the state may have changed, so it must
     * return quickly; it may also be called when nothing changed. A provider
     * that cannot tell never calls it. Null removes it, and once that call
     * returns the previous observer is not called again. */
    virtual void setChangeObserver(ChangeObserver) {}
};

[[nodiscard]] std::unique_ptr<HostBatteryProvider>
makeAppleHostBatteryProvider();

} // namespace uml::platform
