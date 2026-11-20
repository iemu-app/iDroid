// SPDX-License-Identifier: Apache-2.0
//
// The device's vibrator: the platform's example vibrator keeps the timing and
// the callbacks, and every vibration also goes to the host, which plays it on
// the device's haptics. The vibrator offers one-shot vibrations with
// amplitude control and the predefined effects the host plays.
#define LOG_TAG "AndariumVibrator"

#include <android-base/logging.h>
#include <android/binder_manager.h>
#include <android/binder_process.h>
#include <linux/vm_sockets.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <mutex>
#include <thread>

#include "vibration_protocol.hpp"
#include "vibrator-impl/Vibrator.h"

namespace aidl::android::hardware::vibrator {
namespace {

using andarium::vibration::encode;
using andarium::vibration::Operation;

// The host's one connection: a thread accepts it, and a later one replaces it.
class HostLink {
  public:
    HostLink() {
        std::thread([this] { listenLoop(); }).detach();
    }

    void send(Operation operation, uint32_t a, uint32_t b) {
        const auto frame = encode(operation, a, b);
        std::lock_guard lock(mutex_);
        if (connection_ < 0) return;
        const ssize_t sent = TEMP_FAILURE_RETRY(
                ::send(connection_, frame.data(), frame.size(), MSG_NOSIGNAL | MSG_DONTWAIT));
        if (sent != static_cast<ssize_t>(frame.size())) {
            // A stalled or gone host loses the command, never the vibrator's timing.
            close(connection_);
            connection_ = -1;
        }
    }

  private:
    void listenLoop() {
        for (;;) {
            const int server = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
            sockaddr_vm address{};
            address.svm_family = AF_VSOCK;
            address.svm_port = andarium::vibration::port;
            address.svm_cid = VMADDR_CID_ANY;
            if (server < 0 ||
                bind(server, reinterpret_cast<sockaddr*>(&address), sizeof(address)) != 0 ||
                listen(server, 1) != 0) {
                PLOG(ERROR) << "cannot listen on vsock port " << andarium::vibration::port;
                if (server >= 0) close(server);
                std::this_thread::sleep_for(std::chrono::seconds(5));
                continue;
            }
            for (;;) {
                sockaddr_vm peer{};
                socklen_t length = sizeof(peer);
                const int client = TEMP_FAILURE_RETRY(accept4(
                        server, reinterpret_cast<sockaddr*>(&peer), &length, SOCK_CLOEXEC));
                if (client < 0) break;
                if (peer.svm_cid != VMADDR_CID_HOST) {
                    close(client);
                    continue;
                }
                std::lock_guard lock(mutex_);
                if (connection_ >= 0) close(connection_);
                connection_ = client;
            }
            close(server);
        }
    }

    std::mutex mutex_;
    int connection_ = -1;
};

class HostVibrator : public Vibrator {
  public:
    ndk::ScopedAStatus getCapabilities(int32_t* _aidl_return) override {
        *_aidl_return = static_cast<int32_t>(IVibrator::CAP_ON_CALLBACK) |
                        static_cast<int32_t>(IVibrator::CAP_PERFORM_CALLBACK) |
                        static_cast<int32_t>(IVibrator::CAP_AMPLITUDE_CONTROL);
        return ndk::ScopedAStatus::ok();
    }

    ndk::ScopedAStatus on(int32_t timeoutMs,
                          const std::shared_ptr<IVibratorCallback>& callback) override {
        if (timeoutMs <= 0) {
            return ndk::ScopedAStatus::fromExceptionCode(EX_ILLEGAL_ARGUMENT);
        }
        uint32_t amplitude;
        {
            std::lock_guard lock(mutex_);
            amplitude = amplitude_;
        }
        link_.send(Operation::on, static_cast<uint32_t>(timeoutMs), amplitude);
        return Vibrator::on(timeoutMs, callback);
    }

    ndk::ScopedAStatus off() override {
        link_.send(Operation::off, 0, 0);
        return Vibrator::off();
    }

    ndk::ScopedAStatus perform(Effect effect, EffectStrength strength,
                               const std::shared_ptr<IVibratorCallback>& callback,
                               int32_t* _aidl_return) override {
        const int32_t duration = effectMillis(effect);
        if (duration == 0) {
            return ndk::ScopedAStatus::fromExceptionCode(EX_UNSUPPORTED_OPERATION);
        }
        if (strength != EffectStrength::LIGHT && strength != EffectStrength::MEDIUM &&
            strength != EffectStrength::STRONG) {
            return ndk::ScopedAStatus::fromExceptionCode(EX_UNSUPPORTED_OPERATION);
        }
        link_.send(Operation::effect, static_cast<uint32_t>(effect),
                   static_cast<uint32_t>(strength));
        // The example vibrator times the effect and calls back at its end.
        auto status = Vibrator::on(duration, callback);
        if (!status.isOk()) return status;
        *_aidl_return = duration;
        return ndk::ScopedAStatus::ok();
    }

    ndk::ScopedAStatus getSupportedEffects(std::vector<Effect>* _aidl_return) override {
        *_aidl_return = {Effect::CLICK, Effect::DOUBLE_CLICK, Effect::TICK,
                         Effect::THUD,  Effect::POP,          Effect::HEAVY_CLICK};
        return ndk::ScopedAStatus::ok();
    }

    ndk::ScopedAStatus setAmplitude(float amplitude) override {
        if (!(amplitude > 0.0f) || amplitude > 1.0f) {
            return ndk::ScopedAStatus::fromExceptionCode(EX_ILLEGAL_ARGUMENT);
        }
        const auto value =
                static_cast<uint32_t>(std::clamp(std::lround(amplitude * 255.0f), 1L, 255L));
        {
            std::lock_guard lock(mutex_);
            amplitude_ = value;
        }
        link_.send(Operation::amplitude, value, 0);
        return ndk::ScopedAStatus::ok();
    }

  private:
    // How long the host's rendition of each effect lasts.
    static int32_t effectMillis(Effect effect) {
        switch (effect) {
            case Effect::TICK: return 10;
            case Effect::CLICK: return 20;
            case Effect::POP: return 20;
            case Effect::HEAVY_CLICK: return 30;
            case Effect::THUD: return 40;
            case Effect::DOUBLE_CLICK: return 150;
            default: return 0;
        }
    }

    HostLink link_;
    std::mutex mutex_;
    uint32_t amplitude_ = 0;
};

}  // namespace
}  // namespace aidl::android::hardware::vibrator

int main() {
    using aidl::android::hardware::vibrator::HostVibrator;
    ABinderProcess_setThreadPoolMaxThreadCount(0);
    auto vibrator = ndk::SharedRefBase::make<HostVibrator>();
    const binder_status_t status = AServiceManager_addService(
            vibrator->asBinder().get(), HostVibrator::makeServiceName("default").c_str());
    CHECK_EQ(status, STATUS_OK);
    ABinderProcess_joinThreadPool();
    return EXIT_FAILURE;
}
