// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "host_battery.hpp"
#include "vhost_user_device.hpp"

#include <memory>

namespace uml::battery {

/* The host battery, protocol.hpp's device. A watch request whose state is
 * the host's waits in the ring: the provider's change observer makes the
 * event descriptor readable, and the transport then runs the queue again. */
class VirtioBatteryDevice final : public uml::virtio::VhostUserDevice {
public:
    class ChangeSignal;

    explicit VirtioBatteryDevice(
        std::unique_ptr<uml::platform::HostBatteryProvider> provider);
    ~VirtioBatteryDevice() override;
    VirtioBatteryDevice(const VirtioBatteryDevice&) = delete;
    VirtioBatteryDevice& operator=(const VirtioBatteryDevice&) = delete;

    [[nodiscard]] const char* name() const noexcept override;
    [[nodiscard]] std::uint64_t features() const noexcept override;
    [[nodiscard]] std::size_t queueCount() const noexcept override;
    [[nodiscard]] std::vector<std::uint8_t> configuration() const override;
    void writeConfiguration(
        std::uint32_t offset,
        std::uint32_t flags,
        std::span<const std::uint8_t> bytes) override;
    [[nodiscard]] uml::virtio::VhostUserQueueResult processQueue(
        std::uint32_t index,
        std::uint64_t requestId,
        std::span<const std::uint8_t> request,
        std::size_t responseCapacity) override;
    void reset() noexcept override;
    /* A suspend disables the ring while the watch request waits in it. */
    [[nodiscard]] bool keepsRequestsOnDisabledRing() const noexcept override
    {
        return true;
    }
    [[nodiscard]] int eventDescriptor() const noexcept override;
    void drainEventSource() override;

private:
    /* Shared with the provider's observer, which may outlive the device. */
    std::shared_ptr<ChangeSignal> signal_;
    std::unique_ptr<uml::platform::HostBatteryProvider> provider_;
};

} // namespace uml::battery
