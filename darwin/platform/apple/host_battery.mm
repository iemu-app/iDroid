// SPDX-License-Identifier: GPL-2.0-or-later

#include "host_battery.hpp"

#import <Foundation/Foundation.h>
#import <TargetConditionals.h>

#include <algorithm>
#include <cmath>
#include <memory>
#include <mutex>
#include <utility>

#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#include <atomic>
#include <dispatch/dispatch.h>
#else
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#include <dispatch/dispatch.h>
#include <notify.h>
#endif

namespace uml::platform {
namespace {

HostBatteryState fallbackState() noexcept
{
    return {};
}

/* The provider's change observer, shared with the blocks that call it. It is
 * called under the lock, so once set() returns the observer it replaced is
 * not called again. */
struct ObserverSlot final {
    std::mutex mutex;
    HostBatteryProvider::ChangeObserver observer;

    void set(HostBatteryProvider::ChangeObserver next)
    {
        std::lock_guard lock(mutex);
        observer = std::move(next);
    }

    void notify()
    {
        std::lock_guard lock(mutex);
        if (observer)
            observer();
    }
};

#if TARGET_OS_IPHONE

HostBatteryState readIOSBattery() noexcept
{
    UIDevice* device = UIDevice.currentDevice;
    device.batteryMonitoringEnabled = YES;
    const float level = device.batteryLevel;
    const UIDeviceBatteryState batteryState = device.batteryState;
    if (!std::isfinite(level) || level < 0.0F ||
        batteryState == UIDeviceBatteryStateUnknown) {
        return fallbackState();
    }

    HostBatteryState result;
    result.percentage = static_cast<std::uint8_t>(std::clamp(
        std::lround(static_cast<double>(level) * 100.0), 0L, 100L));
    switch (batteryState) {
    case UIDeviceBatteryStateCharging:
        result.status = result.percentage == 100
            ? HostBatteryStatus::full
            : HostBatteryStatus::charging;
        result.externalPower = true;
        break;
    case UIDeviceBatteryStateFull:
        result.status = HostBatteryStatus::full;
        result.externalPower = true;
        break;
    case UIDeviceBatteryStateUnplugged:
        result.status = HostBatteryStatus::discharging;
        result.externalPower = false;
        break;
    case UIDeviceBatteryStateUnknown:
        return fallbackState();
    }
    return result;
}

/*
 * UIDevice may only be read on the main thread, and the guest asks for the
 * battery from the device's service thread while a vCPU waits on the answer.
 * Waiting for the main thread there chains the guest to it: a main thread that
 * is itself waiting for the guest, as it does while quiescing on the way to
 * the background, then holds both until a timeout breaks the chain. The main
 * thread therefore keeps a copy of the state current from UIKit's battery
 * notifications, and the service thread only reads that copy.
 */
struct BatteryStateCache final {
    static_assert(std::atomic<HostBatteryState>::is_always_lock_free);

    std::atomic<HostBatteryState> state {fallbackState()};
    ObserverSlot changes;
    id levelObserver;
    id stateObserver;

    /* Main thread only. */
    void refresh()
    {
        state.store(readIOSBattery(), std::memory_order_relaxed);
        changes.notify();
    }
};

class AppleHostBatteryProvider final : public HostBatteryProvider {
public:
    /* Until the main thread first reads the battery, the state is the
     * documented fallback; that read is queued here and lands within one
     * pass of the main run loop. */
    AppleHostBatteryProvider()
        : cache_(std::make_shared<BatteryStateCache>())
    {
        const std::shared_ptr<BatteryStateCache> cache = cache_;
        dispatch_async(dispatch_get_main_queue(), ^{
          NSNotificationCenter* center = NSNotificationCenter.defaultCenter;
          NSOperationQueue* main = NSOperationQueue.mainQueue;
          cache->refresh();
          cache->levelObserver = [center
              addObserverForName:UIDeviceBatteryLevelDidChangeNotification
                          object:nil
                           queue:main
                      usingBlock:^(NSNotification*) {
                        cache->refresh();
                      }];
          cache->stateObserver = [center
              addObserverForName:UIDeviceBatteryStateDidChangeNotification
                          object:nil
                           queue:main
                      usingBlock:^(NSNotification*) {
                        cache->refresh();
                      }];
        });
    }

    ~AppleHostBatteryProvider() override
    {
        /* Queued behind the registration above, so it always finds it. */
        const std::shared_ptr<BatteryStateCache> cache = cache_;
        dispatch_async(dispatch_get_main_queue(), ^{
          NSNotificationCenter* center = NSNotificationCenter.defaultCenter;
          if (cache->levelObserver != nil)
              [center removeObserver:cache->levelObserver];
          if (cache->stateObserver != nil)
              [center removeObserver:cache->stateObserver];
          cache->levelObserver = nil;
          cache->stateObserver = nil;
        });
    }

    AppleHostBatteryProvider(const AppleHostBatteryProvider&) = delete;
    AppleHostBatteryProvider& operator=(
        const AppleHostBatteryProvider&) = delete;

    HostBatteryState state() noexcept override
    {
        return cache_->state.load(std::memory_order_relaxed);
    }

    void setChangeObserver(ChangeObserver observer) override
    {
        cache_->changes.set(std::move(observer));
    }

private:
    std::shared_ptr<BatteryStateCache> cache_;
};

#else

bool dictionaryBoolean(CFDictionaryRef dictionary, CFStringRef key) noexcept
{
    const auto value = static_cast<CFTypeRef>(
        CFDictionaryGetValue(dictionary, key));
    return value != nullptr && CFGetTypeID(value) == CFBooleanGetTypeID() &&
        CFBooleanGetValue(static_cast<CFBooleanRef>(value));
}

bool dictionaryInteger(
    CFDictionaryRef dictionary,
    CFStringRef key,
    int& result) noexcept
{
    const auto value = static_cast<CFTypeRef>(
        CFDictionaryGetValue(dictionary, key));
    return value != nullptr && CFGetTypeID(value) == CFNumberGetTypeID() &&
        CFNumberGetValue(
            static_cast<CFNumberRef>(value), kCFNumberIntType, &result);
}

class AppleHostBatteryProvider final : public HostBatteryProvider {
public:
    /* IOKit posts the notify(3) key on every change of a power source, its
     * charge among them. */
    AppleHostBatteryProvider()
        : changes_(std::make_shared<ObserverSlot>())
    {
        const std::shared_ptr<ObserverSlot> changes = changes_;
        registered_ = notify_register_dispatch(kIOPSNotifyAnyPowerSource, &token_,
                          dispatch_get_global_queue(QOS_CLASS_UTILITY, 0),
                          ^(int) {
                            changes->notify();
                          }) == NOTIFY_STATUS_OK;
    }

    ~AppleHostBatteryProvider() override
    {
        if (registered_)
            notify_cancel(token_);
    }

    AppleHostBatteryProvider(const AppleHostBatteryProvider&) = delete;
    AppleHostBatteryProvider& operator=(
        const AppleHostBatteryProvider&) = delete;

    void setChangeObserver(ChangeObserver observer) override
    {
        changes_->set(std::move(observer));
    }

    HostBatteryState state() noexcept override
    {
        const auto information = IOPSCopyPowerSourcesInfo();
        if (information == nullptr)
            return fallbackState();
        const auto sources = IOPSCopyPowerSourcesList(information);
        if (sources == nullptr) {
            CFRelease(information);
            return fallbackState();
        }

        HostBatteryState result = fallbackState();
        bool found = false;
        const CFIndex count = CFArrayGetCount(sources);
        for (CFIndex index = 0; index < count && !found; ++index) {
            const auto source = CFArrayGetValueAtIndex(sources, index);
            const auto description = IOPSGetPowerSourceDescription(
                information, source);
            if (description == nullptr)
                continue;
            const auto transport = static_cast<CFStringRef>(
                CFDictionaryGetValue(description, CFSTR(kIOPSTransportTypeKey)));
            if (transport == nullptr ||
                CFStringCompare(
                    transport, CFSTR(kIOPSInternalType), 0) !=
                    kCFCompareEqualTo) {
                continue;
            }

            int current {};
            int maximum {};
            if (!dictionaryInteger(
                    description, CFSTR(kIOPSCurrentCapacityKey), current) ||
                !dictionaryInteger(
                    description, CFSTR(kIOPSMaxCapacityKey), maximum) ||
                maximum <= 0) {
                continue;
            }
            result.percentage = static_cast<std::uint8_t>(std::clamp(
                (current * 100 + maximum / 2) / maximum, 0, 100));
            const auto powerState = static_cast<CFStringRef>(
                CFDictionaryGetValue(description, CFSTR(kIOPSPowerSourceStateKey)));
            result.externalPower = powerState != nullptr &&
                CFStringCompare(powerState, CFSTR(kIOPSACPowerValue), 0) ==
                    kCFCompareEqualTo;
            const bool charging = dictionaryBoolean(
                description, CFSTR(kIOPSIsChargingKey));
            result.status = charging
                ? HostBatteryStatus::charging
                : result.externalPower && result.percentage == 100
                ? HostBatteryStatus::full
                : result.externalPower
                ? HostBatteryStatus::notCharging
                : HostBatteryStatus::discharging;
            found = true;
        }
        CFRelease(sources);
        CFRelease(information);
        return found ? result : fallbackState();
    }

private:
    std::shared_ptr<ObserverSlot> changes_;
    int token_ {};
    bool registered_ {};
};

#endif

} // namespace

std::unique_ptr<HostBatteryProvider> makeAppleHostBatteryProvider()
{
    return std::make_unique<AppleHostBatteryProvider>();
}

} // namespace uml::platform
