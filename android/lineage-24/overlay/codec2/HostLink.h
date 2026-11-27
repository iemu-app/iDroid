// SPDX-License-Identifier: Apache-2.0
#pragma once

#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <map>
#include <mutex>
#include <vector>

#include "audio_codec_protocol.hpp"

namespace andarium::audio_codec {

// The service's one connection to the host's codecs. A thread listens on
// vsock 5563 and accepts only the host (CID 2); a connection the host opens
// again replaces the one before, and the requests waiting on the old one fail.
// Each session has at most one request in flight.
class HostLink {
public:
    static HostLink& instance();

    uint32_t new_session();

    // Sends a request and waits for its reply. Answers the reply's status, or
    // -ENOTCONN when no host is connected within `connect_wait`, -ECONNRESET
    // when the connection ends first, or -ETIMEDOUT.
    int call(uint32_t session, Operation operation, uint16_t flags, const uint8_t* payload,
             size_t size, std::vector<uint8_t>* reply,
             std::chrono::milliseconds connect_wait = std::chrono::seconds(2),
             std::chrono::milliseconds timeout = std::chrono::seconds(10));

private:
    HostLink();
    void listen_loop();
    void read_loop(int descriptor, uint64_t generation);

    struct Pending {
        bool done = false;
        int status = 0;
        std::vector<uint8_t> payload;
    };

    std::mutex mutex_;
    std::condition_variable changed_;
    int connection_ = -1;
    uint64_t generation_ = 0;
    std::map<uint32_t, Pending*> pending_;
    std::mutex write_mutex_;
    uint32_t next_session_ = 1;
};

}  // namespace andarium::audio_codec
