// SPDX-License-Identifier: Apache-2.0
//
// The device's fingerprint sensor, which is the host's own biometrics: when an
// application authenticates, the host asks the device owner (Face ID or Touch
// ID) and the sensor reports what the owner did. The sensor has one template
// exactly when the host can authenticate, named after the host's enrolled set,
// and so does the authenticator ID: a new set on the device is a new template
// and invalidates the keys bound to the old one. The HAL owns the enrollments
// (config_fingerprintHalOwnsEnrollments) and announces a change with an
// enumeration nobody asked for.
//
// Auth tokens carry the MAC of the shared secret the HAL negotiates with
// KeyMint and Gatekeeper (ISharedSecret/fingerprint), so the HAL never
// restarts on its own, and the user's secure ID once the framework hands it a
// Gatekeeper token, as it does after each credential check (resetLockout).
#define LOG_TAG "AndariumFingerprint"

// First: its keymaster:: names the library's namespace, which the AIDL
// headers' aidl::android::hardware::keymaster would hide inside aidl::.
#include "SharedSecret.h"

#include <aidl/android/hardware/biometrics/common/BnCancellationSignal.h>
#include <aidl/android/hardware/biometrics/fingerprint/BnFingerprint.h>
#include <aidl/android/hardware/biometrics/fingerprint/BnSession.h>
#include <aidl/android/hardware/biometrics/fingerprint/ISessionCallback.h>
#include <aidl/android/hardware/keymaster/HardwareAuthToken.h>
#include <android-base/logging.h>
#include <android-base/parseint.h>
#include <android-base/properties.h>
#include <android/binder_manager.h>
#include <android/binder_process.h>
#include <linux/vm_sockets.h>
#include <openssl/hmac.h>
#include <openssl/mem.h>
#include <openssl/rand.h>
#include <poll.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include <chrono>
#include <condition_variable>
#include <functional>
#include <future>
#include <map>
#include <mutex>
#include <optional>
#include <queue>
#include <string>
#include <thread>
#include <vector>

#include "authentication_protocol.hpp"

namespace aidl::android::hardware::biometrics::fingerprint {
namespace {

namespace protocol = ::andarium::authentication;
using ::aidl::android::hardware::biometrics::common::BnCancellationSignal;
using ::aidl::android::hardware::biometrics::common::ComponentInfo;
using ::aidl::android::hardware::biometrics::common::ICancellationSignal;
using ::aidl::android::hardware::biometrics::common::OperationContext;
using ::aidl::android::hardware::biometrics::common::OperationReason;
using ::aidl::android::hardware::biometrics::common::SensorStrength;
using ::aidl::android::hardware::keymaster::HardwareAuthenticatorType;
using ::aidl::android::hardware::keymaster::HardwareAuthToken;
using ::aidl::android::hardware::security::sharedsecret::SoftSharedSecret;
using Clock = std::chrono::steady_clock;

constexpr int32_t kSensorId = 1;
// How long an enumeration waits for the host's first state.
constexpr auto kStateWait = std::chrono::seconds(5);
// The users' secure IDs, which stay until the user's data does: a boot's first
// credential check can come before the framework mirrors the template, and
// only a check with a template hands the HAL a Gatekeeper token.
constexpr char kSecureIdProperty[] = "persist.vendor.andarium.fingerprint.sid.";

// Runs every task on one thread, in order: all of the sensor's state lives
// there, and no callback runs under a lock.
class Dispatcher {
  public:
    Dispatcher() : thread_([this] { run(); }) {}

    void post(std::function<void()> task) { postAt(Clock::now(), std::move(task)); }

    void postAt(Clock::time_point when, std::function<void()> task) {
        {
            std::lock_guard lock(mutex_);
            tasks_.push(Task{when, sequence_++, std::move(task)});
        }
        wake_.notify_one();
    }

  private:
    struct Task {
        Clock::time_point when;
        uint64_t sequence;
        std::function<void()> run;
        bool operator>(const Task& other) const {
            return when != other.when ? when > other.when : sequence > other.sequence;
        }
    };

    void run() {
        std::unique_lock lock(mutex_);
        for (;;) {
            if (tasks_.empty()) {
                wake_.wait(lock);
                continue;
            }
            const auto when = tasks_.top().when;
            if (Clock::now() < when) {
                wake_.wait_until(lock, when);
                continue;
            }
            auto task = std::move(const_cast<Task&>(tasks_.top()).run);
            tasks_.pop();
            lock.unlock();
            task();
            lock.lock();
        }
    }

    std::mutex mutex_;
    std::condition_variable wake_;
    std::priority_queue<Task, std::vector<Task>, std::greater<>> tasks_;
    uint64_t sequence_ = 0;
    std::thread thread_;
};

// The host's connection: the HAL listens, and a new connection from the host
// replaces the one before it. Frames and connection changes arrive on the
// dispatcher.
class HostLink {
  public:
    using Received = std::function<void(const protocol::Frame&)>;
    using Connected = std::function<void(bool)>;

    void start(Received received, Connected connected) {
        received_ = std::move(received);
        connected_ = std::move(connected);
        std::thread([this] { serve(); }).detach();
    }

    bool send(const protocol::Frame& frame) {
        const auto bytes = protocol::encode(frame);
        std::lock_guard lock(mutex_);
        if (client_ < 0) return false;
        const ssize_t sent = TEMP_FAILURE_RETRY(
                ::send(client_, bytes.data(), bytes.size(), MSG_NOSIGNAL | MSG_DONTWAIT));
        return sent == static_cast<ssize_t>(bytes.size());
    }

  private:
    static int listenSocket() {
        for (;;) {
            const int server = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
            sockaddr_vm address{};
            address.svm_family = AF_VSOCK;
            address.svm_port = protocol::port;
            address.svm_cid = VMADDR_CID_ANY;
            if (server >= 0 &&
                bind(server, reinterpret_cast<sockaddr*>(&address), sizeof(address)) == 0 &&
                listen(server, 1) == 0) {
                return server;
            }
            PLOG(ERROR) << "cannot listen on vsock port " << protocol::port;
            if (server >= 0) close(server);
            std::this_thread::sleep_for(std::chrono::seconds(5));
        }
    }

    void serve() {
        const int server = listenSocket();
        int client = -1;
        std::vector<uint8_t> partial;
        for (;;) {
            pollfd fds[2] = {{server, POLLIN, 0}, {client, POLLIN, 0}};
            if (TEMP_FAILURE_RETRY(poll(fds, client >= 0 ? 2 : 1, -1)) < 0) {
                PLOG(FATAL) << "poll";
            }
            if (fds[0].revents & POLLIN) {
                sockaddr_vm peer{};
                socklen_t length = sizeof(peer);
                const int accepted = TEMP_FAILURE_RETRY(
                        accept4(server, reinterpret_cast<sockaddr*>(&peer), &length, SOCK_CLOEXEC));
                if (accepted >= 0 && peer.svm_cid == VMADDR_CID_HOST) {
                    if (client >= 0) drop(client);
                    client = accepted;
                    partial.clear();
                    {
                        std::lock_guard lock(mutex_);
                        client_ = client;
                    }
                    connected_(true);
                } else if (accepted >= 0) {
                    close(accepted);
                }
                continue;
            }
            if (client < 0 || fds[1].revents == 0) continue;
            uint8_t buffer[256];
            const ssize_t count = TEMP_FAILURE_RETRY(recv(client, buffer, sizeof(buffer), 0));
            bool good = count > 0;
            if (good) partial.insert(partial.end(), buffer, buffer + count);
            while (good && partial.size() >= protocol::frame_size) {
                const auto frame =
                        protocol::decode(std::span(partial).first(protocol::frame_size));
                partial.erase(partial.begin(), partial.begin() + protocol::frame_size);
                if (frame) {
                    received_(*frame);
                } else {
                    LOG(ERROR) << "the host sent a malformed frame";
                    good = false;
                }
            }
            if (!good) {
                drop(client);
                client = -1;
                partial.clear();
            }
        }
    }

    void drop(int client) {
        {
            std::lock_guard lock(mutex_);
            if (client_ == client) client_ = -1;
        }
        close(client);
        connected_(false);
    }

    Received received_;
    Connected connected_;
    std::mutex mutex_;
    int client_ = -1;
};

int64_t bootMillis() {
    timespec now{};
    clock_gettime(CLOCK_BOOTTIME, &now);
    return int64_t(now.tv_sec) * 1000 + now.tv_nsec / 1000000;
}

// What the framework is told: the one template and its authenticator ID, or
// none.
struct View {
    bool enrolled = false;
    int32_t enrollment = 0;
    int64_t authenticator = 0;
    bool operator==(const View&) const = default;
};

// The sensor. Every method runs on the dispatcher.
class Sensor {
  public:
    Sensor(Dispatcher& dispatcher, HostLink& link, std::shared_ptr<SoftSharedSecret> secret)
        : dispatcher_(dispatcher), link_(link), secret_(std::move(secret)) {}

    void start() {
        link_.start([this](const protocol::Frame& frame) {
            dispatcher_.post([this, frame] { received(frame); });
        }, [this](bool connected) {
            dispatcher_.post([this, connected] { connection(connected); });
        });
        // An enumeration waits for the host at most kStateWait from now.
        dispatcher_.postAt(Clock::now() + kStateWait, [this] {
            stateTimedOut_ = true;
            answerWaiting();
        });
    }

    uint64_t openSession(int32_t user, std::shared_ptr<ISessionCallback> callback) {
        const uint64_t id = nextSession_++;
        sessions_[id] = {user, std::move(callback)};
        return id;
    }

    void closeSession(uint64_t session) {
        const auto found = sessions_.find(session);
        if (found == sessions_.end()) return;
        auto callback = found->second.callback;
        if (current_ && current_->session == session) cancel(current_->id);
        sessions_.erase(found);
        callback->onSessionClosed();
    }

    void enumerate(uint64_t session) {
        whenStateKnown(session, [this](const std::shared_ptr<ISessionCallback>& callback) {
            const View view = publish();
            callback->onEnrollmentsEnumerated(view.enrolled ? std::vector<int32_t>{view.enrollment}
                                                            : std::vector<int32_t>{});
        });
    }

    void authenticatorId(uint64_t session) {
        whenStateKnown(session, [this](const std::shared_ptr<ISessionCallback>& callback) {
            callback->onAuthenticatorIdRetrieved(publish().authenticator);
        });
    }

    // There is one sensor, so only the framework's own credential changes ask
    // this, and the host's enrolled set alone names the ID.
    void invalidateAuthenticatorId(uint64_t session) {
        whenStateKnown(session, [this](const std::shared_ptr<ISessionCallback>& callback) {
            callback->onAuthenticatorIdInvalidated(publish().authenticator);
        });
    }

    // Starts an authentication (or, with `authenticate` false, the detection of
    // a finger the sensor never reports). Only the reasons an application or
    // BiometricPrompt has ask the host; the keyguard's wait until canceled.
    uint64_t begin(uint64_t session, int64_t challenge, bool authenticate, bool ask) {
        const uint64_t id = nextOperation_++;
        const auto found = sessions_.find(session);
        if (found == sessions_.end()) return id;
        if (current_) cancel(current_->id);
        current_ = Operation{id, session, found->second.user, found->second.callback, challenge};
        if (!authenticate || !ask) return id;
        const View view = currentView();
        if (!view.enrolled) {
            finish()->onError(Error::UNABLE_TO_PROCESS, 0);
        } else if (host_ && host_->locked_out) {
            finish()->onLockoutPermanent();
        } else {
            askHost();
        }
        return id;
    }

    void cancel(uint64_t operation) {
        if (!current_ || current_->id != operation) return;
        if (current_->request != 0) {
            link_.send({protocol::Kind::cancel, current_->request});
        }
        finish()->onError(Error::CANCELED, 0);
    }

    void resetLockout(uint64_t session, const HardwareAuthToken& token) {
        const auto found = sessions_.find(session);
        if (found == sessions_.end()) return;
        const auto& callback = found->second.callback;
        if (!genuine(token)) {
            LOG(WARNING) << "a lockout reset came with a token the HAL cannot verify";
            callback->onError(Error::UNABLE_TO_PROCESS, 0);
            return;
        }
        if ((static_cast<uint32_t>(token.authenticatorType) &
             static_cast<uint32_t>(HardwareAuthenticatorType::PASSWORD)) != 0) {
            rememberSecureId(found->second.user, token.userId);
        }
        callback->onLockoutCleared();
    }

  private:
    struct SessionEntry {
        int32_t user;
        std::shared_ptr<ISessionCallback> callback;
    };

    struct Operation {
        uint64_t id;
        uint64_t session;
        int32_t user;
        std::shared_ptr<ISessionCallback> callback;
        int64_t challenge;
        uint32_t request = 0;  // the host request that runs, if any
    };

    View currentView() const {
        if (!host_ || !host_->enrolled) return {};
        return {true, protocol::enrollment_id(host_->digest),
                protocol::authenticator_id(host_->digest)};
    }

    View publish() {
        published_ = currentView();
        return *published_;
    }

    void whenStateKnown(uint64_t session,
                        std::function<void(const std::shared_ptr<ISessionCallback>&)> answer) {
        waiting_.push_back({session, std::move(answer)});
        answerWaiting();
    }

    void answerWaiting() {
        if (!host_ && !stateTimedOut_) return;
        auto waiting = std::move(waiting_);
        waiting_.clear();
        for (auto& [session, answer] : waiting) {
            const auto found = sessions_.find(session);
            if (found != sessions_.end()) answer(found->second.callback);
        }
    }

    void askHost() {
        current_->request = nextRequest_++;
        if (nextRequest_ == 0) nextRequest_ = 1;
        if (!link_.send({protocol::Kind::authenticate, current_->request})) {
            finish()->onError(Error::HW_UNAVAILABLE, 0);
        }
    }

    // Ends the operation that runs, and returns its callback for the last word.
    std::shared_ptr<ISessionCallback> finish() {
        auto callback = current_->callback;
        current_.reset();
        return callback;
    }

    void received(const protocol::Frame& frame) {
        if (frame.kind == protocol::Kind::state) {
            if (const auto state = protocol::host_state(frame)) {
                hostState(*state);
            } else {
                LOG(ERROR) << "the host sent a malformed state";
            }
        } else if (frame.kind == protocol::Kind::result) {
            if (const auto outcome = protocol::outcome(frame)) {
                result(frame.request, *outcome);
            } else {
                LOG(ERROR) << "the host sent a malformed result";
            }
        } else {
            LOG(ERROR) << "the host sent a request of its own";
        }
    }

    void hostState(const protocol::HostState& state) {
        const bool wasLockedOut = host_ && host_->locked_out;
        host_ = state;
        answerWaiting();
        const View view = currentView();
        if (published_ && *published_ != view) {
            LOG(INFO) << "the host's enrolled biometrics changed";
            published_.reset();
            const auto ids = view.enrolled ? std::vector<int32_t>{view.enrollment}
                                           : std::vector<int32_t>{};
            for (const auto& [id, entry] : sessions_) entry.callback->onEnrollmentsEnumerated(ids);
        }
        if (wasLockedOut && !state.locked_out) {
            for (const auto& [id, entry] : sessions_) entry.callback->onLockoutCleared();
        }
    }

    void connection(bool connected) {
        if (connected || !current_ || current_->request == 0) return;
        finish()->onError(Error::HW_UNAVAILABLE, 0);
    }

    void result(uint32_t request, protocol::Outcome outcome) {
        if (!current_ || current_->request != request) return;  // a canceled request's
        switch (outcome) {
            case protocol::Outcome::accepted: {
                const auto token = authToken(current_->challenge, current_->user);
                if (!token) {
                    LOG(ERROR) << "no shared secret to sign an auth token with";
                    finish()->onError(Error::HW_UNAVAILABLE, 0);
                    return;
                }
                AuthenticateSuccess success;
                success.enrollmentId = currentView().enrollment;
                success.hat = std::move(*token);
                finish()->onAuthenticationSucceededWithResult(success);
                return;
            }
            case protocol::Outcome::rejected:
                // The sensor keeps listening, as a fingerprint sensor does: the
                // host asks again until the owner cancels or it locks out.
                current_->callback->onAuthenticationFailed();
                askHost();
                return;
            case protocol::Outcome::canceled:
                finish()->onError(Error::CANCELED, 0);
                return;
            case protocol::Outcome::locked_out:
                if (host_) host_->locked_out = true;
                finish()->onLockoutPermanent();
                return;
            case protocol::Outcome::unavailable:
                finish()->onError(Error::HW_UNAVAILABLE, 0);
                return;
        }
    }

    std::optional<std::vector<uint8_t>> mac(const HardwareAuthToken& token) const {
        const auto key = secret_->HmacKey();
        if (key.key_material_size == 0) return std::nullopt;
        const auto input = protocol::token_mac_input(
                token.challenge, token.userId, token.authenticatorId,
                static_cast<uint32_t>(token.authenticatorType), token.timestamp.milliSeconds);
        std::vector<uint8_t> out(32);
        unsigned int length = out.size();
        if (HMAC(EVP_sha256(), key.key_material, key.key_material_size, input.data(), input.size(),
                 out.data(), &length) == nullptr ||
            length != out.size()) {
            return std::nullopt;
        }
        return out;
    }

    std::optional<HardwareAuthToken> authToken(int64_t challenge, int32_t user) const {
        HardwareAuthToken token;
        token.challenge = challenge;
        token.userId = secureId(user);
        token.authenticatorId = currentView().authenticator;
        token.authenticatorType = HardwareAuthenticatorType::FINGERPRINT;
        token.timestamp.milliSeconds = bootMillis();
        auto signature = mac(token);
        if (!signature) return std::nullopt;
        token.mac = std::move(*signature);
        return token;
    }

    bool genuine(const HardwareAuthToken& token) const {
        const auto expected = mac(token);
        return expected && token.mac.size() == expected->size() &&
               CRYPTO_memcmp(token.mac.data(), expected->data(), expected->size()) == 0;
    }

    void rememberSecureId(int32_t user, int64_t secureId) {
        if (secureId == 0 || secureIds_[user] == secureId) return;
        secureIds_[user] = secureId;
        ::android::base::SetProperty(kSecureIdProperty + std::to_string(user),
                                     std::to_string(secureId));
    }

    int64_t secureId(int32_t user) const {
        if (const auto found = secureIds_.find(user); found != secureIds_.end()) {
            return found->second;
        }
        int64_t value = 0;
        ::android::base::ParseInt(
                ::android::base::GetProperty(kSecureIdProperty + std::to_string(user), ""), &value);
        return value;
    }

    Dispatcher& dispatcher_;
    HostLink& link_;
    std::shared_ptr<SoftSharedSecret> secret_;
    std::optional<protocol::HostState> host_;
    bool stateTimedOut_ = false;
    std::optional<View> published_;
    std::vector<std::pair<uint64_t,
                          std::function<void(const std::shared_ptr<ISessionCallback>&)>>>
            waiting_;
    std::map<uint64_t, SessionEntry> sessions_;
    std::map<int32_t, int64_t> secureIds_;
    std::optional<Operation> current_;
    uint64_t nextSession_ = 1;
    uint64_t nextOperation_ = 1;
    uint32_t nextRequest_ = 1;
};

class Cancellation : public BnCancellationSignal {
  public:
    Cancellation(Dispatcher& dispatcher, Sensor& sensor, std::shared_ptr<uint64_t> operation)
        : dispatcher_(dispatcher), sensor_(sensor), operation_(std::move(operation)) {}

    ndk::ScopedAStatus cancel() override {
        dispatcher_.post([sensor = &sensor_, operation = operation_] { sensor->cancel(*operation); });
        return ndk::ScopedAStatus::ok();
    }

  private:
    Dispatcher& dispatcher_;
    Sensor& sensor_;
    std::shared_ptr<uint64_t> operation_;
};

class Session : public BnSession {
  public:
    Session(Dispatcher& dispatcher, Sensor& sensor, uint64_t id,
            std::shared_ptr<ISessionCallback> callback)
        : dispatcher_(dispatcher), sensor_(sensor), id_(id), callback_(std::move(callback)) {}

    ndk::ScopedAStatus generateChallenge() override {
        dispatcher_.post([callback = callback_] {
            int64_t challenge = 0;
            RAND_bytes(reinterpret_cast<uint8_t*>(&challenge), sizeof(challenge));
            callback->onChallengeGenerated(challenge);
        });
        return ndk::ScopedAStatus::ok();
    }

    ndk::ScopedAStatus revokeChallenge(int64_t challenge) override {
        dispatcher_.post([callback = callback_, challenge] {
            callback->onChallengeRevoked(challenge);
        });
        return ndk::ScopedAStatus::ok();
    }

    // The host's settings enroll; Android cannot.
    ndk::ScopedAStatus enroll(const HardwareAuthToken&,
                              std::shared_ptr<ICancellationSignal>* out) override {
        dispatcher_.post([callback = callback_] {
            callback->onError(Error::UNABLE_TO_PROCESS, 0);
        });
        *out = ndk::SharedRefBase::make<Cancellation>(dispatcher_, sensor_,
                                                      std::make_shared<uint64_t>(0));
        return ndk::ScopedAStatus::ok();
    }

    ndk::ScopedAStatus enrollWithContext(const HardwareAuthToken& token, const OperationContext&,
                                         std::shared_ptr<ICancellationSignal>* out) override {
        return enroll(token, out);
    }

    ndk::ScopedAStatus authenticate(int64_t operationId,
                                    std::shared_ptr<ICancellationSignal>* out) override {
        return start(operationId, true, true, out);
    }

    ndk::ScopedAStatus authenticateWithContext(int64_t operationId,
                                               const OperationContext& context,
                                               std::shared_ptr<ICancellationSignal>* out) override {
        return start(operationId, true, context.reason != OperationReason::KEYGUARD, out);
    }

    ndk::ScopedAStatus detectInteraction(std::shared_ptr<ICancellationSignal>* out) override {
        return start(0, false, false, out);
    }

    ndk::ScopedAStatus detectInteractionWithContext(
            const OperationContext&, std::shared_ptr<ICancellationSignal>* out) override {
        return start(0, false, false, out);
    }

    ndk::ScopedAStatus enumerateEnrollments() override {
        dispatcher_.post([sensor = &sensor_, id = id_] { sensor->enumerate(id); });
        return ndk::ScopedAStatus::ok();
    }

    // The template is the host's: it stays, and comes back with the next
    // enumeration while the host has it.
    ndk::ScopedAStatus removeEnrollments(const std::vector<int32_t>& ids) override {
        dispatcher_.post([callback = callback_, ids] { callback->onEnrollmentsRemoved(ids); });
        return ndk::ScopedAStatus::ok();
    }

    ndk::ScopedAStatus getAuthenticatorId() override {
        dispatcher_.post([sensor = &sensor_, id = id_] { sensor->authenticatorId(id); });
        return ndk::ScopedAStatus::ok();
    }

    ndk::ScopedAStatus invalidateAuthenticatorId() override {
        dispatcher_.post([sensor = &sensor_, id = id_] { sensor->invalidateAuthenticatorId(id); });
        return ndk::ScopedAStatus::ok();
    }

    ndk::ScopedAStatus resetLockout(const HardwareAuthToken& token) override {
        dispatcher_.post([sensor = &sensor_, id = id_, token] { sensor->resetLockout(id, token); });
        return ndk::ScopedAStatus::ok();
    }

    ndk::ScopedAStatus close() override {
        dispatcher_.post([sensor = &sensor_, id = id_] { sensor->closeSession(id); });
        return ndk::ScopedAStatus::ok();
    }

    // The sensor is not on a display.
    ndk::ScopedAStatus onPointerDown(int32_t, int32_t, int32_t, float, float) override {
        return ndk::ScopedAStatus::ok();
    }
    ndk::ScopedAStatus onPointerUp(int32_t) override { return ndk::ScopedAStatus::ok(); }
    ndk::ScopedAStatus onUiReady() override { return ndk::ScopedAStatus::ok(); }
    ndk::ScopedAStatus onPointerDownWithContext(const PointerContext&) override {
        return ndk::ScopedAStatus::ok();
    }
    ndk::ScopedAStatus onPointerUpWithContext(const PointerContext&) override {
        return ndk::ScopedAStatus::ok();
    }
    ndk::ScopedAStatus onContextChanged(const OperationContext&) override {
        return ndk::ScopedAStatus::ok();
    }
    ndk::ScopedAStatus onPointerCancelWithContext(const PointerContext&) override {
        return ndk::ScopedAStatus::ok();
    }
    ndk::ScopedAStatus setIgnoreDisplayTouches(bool) override { return ndk::ScopedAStatus::ok(); }

  private:
    ndk::ScopedAStatus start(int64_t operationId, bool authenticate, bool ask,
                             std::shared_ptr<ICancellationSignal>* out) {
        // The operation's number exists once the dispatcher begins it, and a
        // cancel posted after this call runs after that.
        auto operation = std::make_shared<uint64_t>(0);
        dispatcher_.post([sensor = &sensor_, id = id_, operationId, authenticate, ask, operation] {
            *operation = sensor->begin(id, operationId, authenticate, ask);
        });
        *out = ndk::SharedRefBase::make<Cancellation>(dispatcher_, sensor_, operation);
        return ndk::ScopedAStatus::ok();
    }

    Dispatcher& dispatcher_;
    Sensor& sensor_;
    const uint64_t id_;
    const std::shared_ptr<ISessionCallback> callback_;
};

class Fingerprint : public BnFingerprint {
  public:
    Fingerprint(Dispatcher& dispatcher, Sensor& sensor) : dispatcher_(dispatcher), sensor_(sensor) {}

    ndk::ScopedAStatus getSensorProps(std::vector<SensorProps>* out) override {
        SensorProps props;
        props.commonProps.sensorId = kSensorId;
        props.commonProps.sensorStrength = SensorStrength::STRONG;
        props.commonProps.maxEnrollmentsPerUser = 1;
        ComponentInfo component;
        component.componentId = "host";
        component.softwareVersion = "1";
        props.commonProps.componentInfo = {component};
        props.sensorType = FingerprintSensorType::REAR;
        props.sensorLocations = {SensorLocation{}};
        props.supportsNavigationGestures = false;
        props.supportsDetectInteraction = false;
        *out = {props};
        return ndk::ScopedAStatus::ok();
    }

    ndk::ScopedAStatus createSession(int32_t sensorId, int32_t userId,
                                     const std::shared_ptr<ISessionCallback>& callback,
                                     std::shared_ptr<ISession>* out) override {
        if (sensorId != kSensorId || callback == nullptr) {
            return ndk::ScopedAStatus::fromExceptionCode(EX_ILLEGAL_ARGUMENT);
        }
        // The session exists once the dispatcher opens it; its calls queue behind that.
        auto id = std::make_shared<std::promise<uint64_t>>();
        auto opened = id->get_future();
        dispatcher_.post([sensor = &sensor_, userId, callback, id] {
            id->set_value(sensor->openSession(userId, callback));
        });
        *out = ndk::SharedRefBase::make<Session>(dispatcher_, sensor_, opened.get(), callback);
        return ndk::ScopedAStatus::ok();
    }

  private:
    Dispatcher& dispatcher_;
    Sensor& sensor_;
};

}  // namespace
}  // namespace aidl::android::hardware::biometrics::fingerprint

int main(int, char** argv) {
    using namespace aidl::android::hardware::biometrics::fingerprint;
    ::android::base::InitLogging(argv, ::android::base::LogdLogger());
    ABinderProcess_setThreadPoolMaxThreadCount(0);

    auto secret = ndk::SharedRefBase::make<SoftSharedSecret>();
    const std::string secretInstance = SoftSharedSecret::descriptor + std::string("/fingerprint");
    CHECK_EQ(AServiceManager_addService(secret->asBinder().get(), secretInstance.c_str()),
             STATUS_OK);

    // The process's lifetime: none of these is ever destroyed.
    auto* dispatcher = new Dispatcher();
    auto* link = new HostLink();
    auto* sensor = new Sensor(*dispatcher, *link, secret);
    sensor->start();

    auto fingerprint = ndk::SharedRefBase::make<Fingerprint>(*dispatcher, *sensor);
    const std::string instance = Fingerprint::descriptor + std::string("/default");
    CHECK_EQ(AServiceManager_addService(fingerprint->asBinder().get(), instance.c_str()),
             STATUS_OK);

    ABinderProcess_joinThreadPool();
    return EXIT_FAILURE;
}
