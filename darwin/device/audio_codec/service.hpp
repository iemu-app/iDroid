// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <functional>
#include <mutex>
#include <thread>

namespace uml::audio_codec {

/* Serves the guest's AAC components on a thread named "uml-audio-codec". The
 * host only opens vsock connections, so the service keeps dialling the
 * guest's port through `connect` (which returns a connected stream the
 * service then owns, or a negated errno) until the guest's service answers,
 * waiting longer between tries up to `longestRetry`, and dials again when a
 * connection ends. A connected service sleeps in poll until the guest asks. */
class Service final {
public:
    using Connect = std::function<int()>;

    explicit Service(Connect connect,
        std::chrono::milliseconds firstRetry = std::chrono::seconds(1),
        std::chrono::milliseconds longestRetry = std::chrono::seconds(10));
    ~Service();
    Service(const Service&) = delete;
    Service& operator=(const Service&) = delete;

    /* Ends the connection and the thread. */
    void stop() noexcept;

    [[nodiscard]] std::uint64_t connections() const { return connections_.load(); }

private:
    void run();
    void serve(int descriptor);

    Connect connect_;
    const std::chrono::milliseconds firstRetry_;
    const std::chrono::milliseconds longestRetry_;
    std::mutex mutex_;
    std::condition_variable wake_;
    bool stopping_ {};
    /* Written to end a poll. */
    int stopWrite_ {-1};
    int stopRead_ {-1};
    std::atomic<std::uint64_t> connections_ {};
    std::thread thread_;
};

/* Answers the requests of one connected stream until it ends or `stop`
 * becomes readable. Returns when either happens; the caller closes. */
void serveConnection(int descriptor, int stop);

} // namespace uml::audio_codec
