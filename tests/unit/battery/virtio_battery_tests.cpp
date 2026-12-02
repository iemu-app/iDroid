// SPDX-License-Identifier: GPL-2.0-or-later

#include "host_battery.hpp"
#include "protocol.hpp"
#include "require.hpp"
#include "virtio_battery_device.hpp"
#include "wire_bytes.hpp"

#include <cstdlib>
#include <cstring>
#include <memory>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include <poll.h>

namespace {

namespace protocol = uml::battery::protocol;

using uml::testing::bytes;
using uml::testing::loadExact;
using uml::testing::require;

/* What the device did with the provider's change observer; it outlives the
 * device, which owns the provider. */
struct ObserverRecord final {
    uml::platform::HostBatteryProvider::ChangeObserver observer;
    unsigned sets {};
};

class TestProvider final : public uml::platform::HostBatteryProvider {
public:
    explicit TestProvider(std::shared_ptr<ObserverRecord> record)
        : record_(std::move(record))
    {
    }

    uml::platform::HostBatteryState state() noexcept override
    {
        ++queries;
        return current;
    }

    void setChangeObserver(ChangeObserver observer) override
    {
        record_->observer = std::move(observer);
        ++record_->sets;
    }

    uml::platform::HostBatteryState current;
    unsigned queries {};

private:
    std::shared_ptr<ObserverRecord> record_;
};

struct Fixture final {
    Fixture()
    {
        auto owned = std::make_unique<TestProvider>(record);
        provider = owned.get();
        device = std::make_unique<uml::battery::VirtioBatteryDevice>(
            std::move(owned));
    }

    std::shared_ptr<ObserverRecord> record {std::make_shared<ObserverRecord>()};
    TestProvider* provider {};
    std::unique_ptr<uml::battery::VirtioBatteryDevice> device;
};

bool readable(int descriptor)
{
    pollfd entry {.fd = descriptor, .events = POLLIN, .revents = 0};
    return ::poll(&entry, 1, 0) == 1 && (entry.revents & POLLIN) != 0;
}

protocol::WatchRequest watchFor(const protocol::State& known)
{
    return {
        .version = protocol::watchVersion,
        .percentage = known.percentage,
        .status = known.status,
        .present = known.present,
        .externalPower = known.externalPower,
    };
}

void exposesOneStatusQueueAndTheWatchFeature()
{
    Fixture fixture;
    require(fixture.device->features() == (1U << protocol::watchFeature));
    require(fixture.device->queueCount() == 1);
    require(fixture.device->configuration().empty());
    require(fixture.device->keepsRequestsOnDisabledRing());
}

void reportsHostPercentageAndChargingState()
{
    Fixture fixture;
    fixture.provider->current = {
        .percentage = 64,
        .status = uml::platform::HostBatteryStatus::charging,
        .present = true,
        .externalPower = true,
    };
    const protocol::Request request {.version = protocol::version};
    const auto result = fixture.device->processQueue(
        protocol::statusQueue, 1, bytes(request), sizeof(protocol::State));
    require(result.action == uml::virtio::VhostUserQueueAction::complete);
    const auto state = loadExact<protocol::State>(result.response);
    require(state.version == protocol::version);
    require(state.percentage == 64);
    require(state.status == protocol::ChargeStatus::charging);
    require(state.present == 1);
    require(state.externalPower == 1);
    require(fixture.provider->queries == 1);
}

void preservesTheBatterylessHostFallback()
{
    Fixture fixture;
    const protocol::Request request {.version = protocol::version};
    const auto result = fixture.device->processQueue(
        protocol::statusQueue, 2, bytes(request), sizeof(protocol::State));
    const auto state = loadExact<protocol::State>(result.response);
    require(state.percentage == 100);
    require(state.status == protocol::ChargeStatus::charging);
    require(state.present == 1);
    require(state.externalPower == 1);
}

void answersAWatchWithoutStateAtOnce()
{
    Fixture fixture;
    fixture.provider->current = {
        .percentage = 37,
        .status = uml::platform::HostBatteryStatus::discharging,
        .present = true,
        .externalPower = false,
    };
    const protocol::WatchRequest request {
        .version = protocol::watchVersion,
        .percentage = protocol::noState,
        .status = protocol::ChargeStatus::unknown,
        .present = 0,
        .externalPower = 0,
    };
    const auto result = fixture.device->processQueue(
        protocol::statusQueue, 5, bytes(request), sizeof(protocol::State));
    require(result.action == uml::virtio::VhostUserQueueAction::complete);
    const auto state = loadExact<protocol::State>(result.response);
    require(state.version == protocol::watchVersion);
    require(state.percentage == 37);
    require(state.status == protocol::ChargeStatus::discharging);
    require(state.present == 1);
    require(state.externalPower == 0);
}

void holdsAWatchUntilTheStateChanges()
{
    Fixture fixture;
    fixture.provider->current = {
        .percentage = 80,
        .status = uml::platform::HostBatteryStatus::charging,
        .present = true,
        .externalPower = true,
    };
    const protocol::State known {
        .version = protocol::watchVersion,
        .percentage = 80,
        .status = protocol::ChargeStatus::charging,
        .present = 1,
        .externalPower = 1,
    };
    const auto held = fixture.device->processQueue(
        protocol::statusQueue, 6, bytes(watchFor(known)), sizeof(protocol::State));
    require(held.action == uml::virtio::VhostUserQueueAction::retry);
    require(held.response.empty());

    // The host unplugs: the provider says so, and the queue runs again.
    require(!readable(fixture.device->eventDescriptor()));
    fixture.provider->current.status = uml::platform::HostBatteryStatus::discharging;
    fixture.provider->current.externalPower = false;
    require(fixture.record->observer != nullptr);
    fixture.record->observer();
    require(readable(fixture.device->eventDescriptor()));
    fixture.device->drainEventSource();
    require(!readable(fixture.device->eventDescriptor()));

    const auto answered = fixture.device->processQueue(
        protocol::statusQueue, 6, bytes(watchFor(known)), sizeof(protocol::State));
    require(answered.action == uml::virtio::VhostUserQueueAction::complete);
    const auto state = loadExact<protocol::State>(answered.response);
    require(state.status == protocol::ChargeStatus::discharging);
    require(state.externalPower == 0);
    require(state.percentage == 80);
}

void dropsItsObserverWithTheDevice()
{
    Fixture fixture;
    const auto record = fixture.record;
    require(record->sets == 1 && record->observer != nullptr);
    fixture.device.reset();
    require(record->sets == 2 && record->observer == nullptr);
}

void refusesMalformedRequestsWithoutQueryingTheHost()
{
    Fixture fixture;
    const protocol::Request wrongVersion {.version = protocol::version + 1};
    const auto wrongQueue = fixture.device->processQueue(
        1, 3, bytes(wrongVersion), sizeof(protocol::State));
    const auto shortResponse = fixture.device->processQueue(
        protocol::statusQueue, 4, bytes(wrongVersion), 1);
    require(wrongQueue.action == uml::virtio::VhostUserQueueAction::complete);
    require(shortResponse.action == uml::virtio::VhostUserQueueAction::complete);
    require(wrongQueue.response.empty());
    require(shortResponse.response.empty());
    const protocol::WatchRequest futureWatch {
        .version = protocol::watchVersion + 1,
        .percentage = protocol::noState,
        .status = protocol::ChargeStatus::unknown,
        .present = 0,
        .externalPower = 0,
    };
    const auto future = fixture.device->processQueue(
        protocol::statusQueue, 7, bytes(futureWatch), sizeof(protocol::State));
    require(future.action == uml::virtio::VhostUserQueueAction::complete);
    require(future.response.empty());
    require(fixture.provider->queries == 0);
}

} // namespace

int main()
{
    exposesOneStatusQueueAndTheWatchFeature();
    reportsHostPercentageAndChargingState();
    preservesTheBatterylessHostFallback();
    answersAWatchWithoutStateAtOnce();
    holdsAWatchUntilTheStateChanges();
    dropsItsObserverWithTheDevice();
    refusesMalformedRequestsWithoutQueryingTheHost();
}
