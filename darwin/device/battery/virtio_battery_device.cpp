// SPDX-License-Identifier: GPL-2.0-or-later

#include "virtio_battery_device.hpp"

#include "protocol.hpp"

#include "unique_descriptor.hpp"

#include <algorithm>
#include <array>
#include <cerrno>
#include <stdexcept>

#include <sys/event.h>
#include <sys/time.h>

namespace uml::battery {
namespace {

protocol::ChargeStatus wireStatus(
    uml::platform::HostBatteryStatus status) noexcept
{
    switch (status) {
    case uml::platform::HostBatteryStatus::charging:
        return protocol::ChargeStatus::charging;
    case uml::platform::HostBatteryStatus::discharging:
        return protocol::ChargeStatus::discharging;
    case uml::platform::HostBatteryStatus::notCharging:
        return protocol::ChargeStatus::notCharging;
    case uml::platform::HostBatteryStatus::full:
        return protocol::ChargeStatus::full;
    case uml::platform::HostBatteryStatus::unknown:
        return protocol::ChargeStatus::unknown;
    }
}

protocol::State wireState(
    const uml::platform::HostBatteryState& host,
    std::uint32_t version) noexcept
{
    return {
        .version = version,
        .percentage = std::min<std::uint8_t>(host.percentage, 100),
        .status = wireStatus(host.status),
        .present = static_cast<std::uint8_t>(host.present),
        .externalPower = static_cast<std::uint8_t>(host.externalPower),
    };
}

constexpr std::uintptr_t changeIdentifier = 1;

} // namespace

/* A kqueue whose user event the provider's observer triggers from any
 * thread. */
class VirtioBatteryDevice::ChangeSignal final {
public:
    ChangeSignal()
        : queue_(::kqueue())
    {
        if (queue_.get() < 0)
            throw std::runtime_error("creating the Virtio battery event queue failed");
        struct kevent change {};
        EV_SET(&change, changeIdentifier, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, nullptr);
        if (::kevent(queue_.get(), &change, 1, nullptr, 0, nullptr) != 0)
            throw std::runtime_error("registering the Virtio battery event failed");
    }

    [[nodiscard]] int descriptor() const noexcept { return queue_.get(); }

    void trigger() noexcept
    {
        struct kevent change {};
        EV_SET(&change, changeIdentifier, EVFILT_USER, 0, NOTE_TRIGGER, 0, nullptr);
        /* Nothing to do about a failure: the next change triggers it again. */
        (void)::kevent(queue_.get(), &change, 1, nullptr, 0, nullptr);
    }

    void drain()
    {
        constexpr timespec noWait {};
        std::array<struct kevent, 4> events {};
        for (;;) {
            const int count = ::kevent(queue_.get(), nullptr, 0, events.data(),
                static_cast<int>(events.size()), &noWait);
            if (count < 0 && errno == EINTR)
                continue;
            if (count < 0)
                throw std::runtime_error("draining Virtio battery events failed");
            if (count < static_cast<int>(events.size()))
                return;
        }
    }

private:
    uml::gpu::UniqueDescriptor queue_;
};

VirtioBatteryDevice::VirtioBatteryDevice(
    std::unique_ptr<uml::platform::HostBatteryProvider> provider)
    : signal_(std::make_shared<ChangeSignal>())
    , provider_(std::move(provider))
{
    if (provider_ == nullptr)
        throw std::invalid_argument("Virtio battery provider is required");
    provider_->setChangeObserver([signal = signal_] { signal->trigger(); });
}

VirtioBatteryDevice::~VirtioBatteryDevice()
{
    provider_->setChangeObserver(nullptr);
}

const char* VirtioBatteryDevice::name() const noexcept
{
    return "Virtio Kernarium battery";
}

std::uint64_t VirtioBatteryDevice::features() const noexcept
{
    return std::uint64_t {1} << protocol::watchFeature;
}

std::size_t VirtioBatteryDevice::queueCount() const noexcept
{
    return protocol::queueCount;
}

std::vector<std::uint8_t> VirtioBatteryDevice::configuration() const
{
    return {};
}

void VirtioBatteryDevice::writeConfiguration(
    std::uint32_t,
    std::uint32_t,
    std::span<const std::uint8_t>)
{
}

uml::virtio::VhostUserQueueResult VirtioBatteryDevice::processQueue(
    std::uint32_t index,
    std::uint64_t,
    std::span<const std::uint8_t> request,
    std::size_t responseCapacity)
{
    const uml::virtio::VhostUserQueueResult refused {
        .action = uml::virtio::VhostUserQueueAction::complete,
        .response = {},
    };
    if (index != protocol::statusQueue ||
        responseCapacity < sizeof(protocol::State))
        return refused;
    if (request.size() == sizeof(protocol::Request) &&
        uml::virtio::fromBytes<protocol::Request>(request).version ==
            protocol::version) {
        return {
            .action = uml::virtio::VhostUserQueueAction::complete,
            .response = uml::virtio::toBytes(
                wireState(provider_->state(), protocol::version)),
        };
    }
    if (request.size() != sizeof(protocol::WatchRequest))
        return refused;
    const auto watch = uml::virtio::fromBytes<protocol::WatchRequest>(request);
    if (watch.version != protocol::watchVersion)
        return refused;
    const auto state = wireState(provider_->state(), protocol::watchVersion);
    if (watch.percentage != protocol::noState &&
        watch.percentage == state.percentage && watch.status == state.status &&
        watch.present == state.present &&
        watch.externalPower == state.externalPower) {
        return {.action = uml::virtio::VhostUserQueueAction::retry};
    }
    return {
        .action = uml::virtio::VhostUserQueueAction::complete,
        .response = uml::virtio::toBytes(state),
    };
}

void VirtioBatteryDevice::reset() noexcept
{
}

int VirtioBatteryDevice::eventDescriptor() const noexcept
{
    return signal_->descriptor();
}

void VirtioBatteryDevice::drainEventSource()
{
    signal_->drain();
}

} // namespace uml::battery
