// SPDX-License-Identifier: Apache-2.0
#define LOG_TAG "AndariumCodecLink"

#include "HostLink.h"

#include <errno.h>
#include <linux/vm_sockets.h>
#include <log/log.h>
#include <poll.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include <thread>

namespace andarium::audio_codec {
namespace {

bool read_all(int descriptor, uint8_t* data, size_t size) {
    size_t done = 0;
    while (done < size) {
        const ssize_t got = TEMP_FAILURE_RETRY(recv(descriptor, data + done, size - done, 0));
        if (got <= 0) return false;
        done += static_cast<size_t>(got);
    }
    return true;
}

bool write_all(int descriptor, const uint8_t* data, size_t size) {
    size_t done = 0;
    while (done < size) {
        const ssize_t sent =
                TEMP_FAILURE_RETRY(send(descriptor, data + done, size - done, MSG_NOSIGNAL));
        if (sent <= 0) return false;
        done += static_cast<size_t>(sent);
    }
    return true;
}

}  // namespace

HostLink& HostLink::instance() {
    static HostLink* link = new HostLink();
    return *link;
}

HostLink::HostLink() {
    std::thread([this] { listen_loop(); }).detach();
}

uint32_t HostLink::new_session() {
    std::lock_guard lock(mutex_);
    return next_session_++;
}

void HostLink::listen_loop() {
    for (;;) {
        const int server = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
        sockaddr_vm address{};
        address.svm_family = AF_VSOCK;
        address.svm_port = port;
        address.svm_cid = VMADDR_CID_ANY;
        if (server < 0 ||
            bind(server, reinterpret_cast<sockaddr*>(&address), sizeof(address)) != 0 ||
            listen(server, 2) != 0) {
            ALOGE("cannot listen on vsock port %u: %s", port, strerror(errno));
            if (server >= 0) close(server);
            std::this_thread::sleep_for(std::chrono::seconds(5));
            continue;
        }
        for (;;) {
            sockaddr_vm peer{};
            socklen_t length = sizeof(peer);
            const int client = TEMP_FAILURE_RETRY(
                    accept4(server, reinterpret_cast<sockaddr*>(&peer), &length, SOCK_CLOEXEC));
            if (client < 0) {
                ALOGE("accept failed: %s", strerror(errno));
                break;
            }
            if (peer.svm_cid != VMADDR_CID_HOST) {
                close(client);
                continue;
            }
            uint64_t generation;
            {
                std::lock_guard lock(mutex_);
                if (connection_ >= 0) shutdown(connection_, SHUT_RDWR);
                connection_ = client;
                generation = ++generation_;
            }
            changed_.notify_all();
            ALOGI("the host's codecs connected");
            std::thread([this, client, generation] { read_loop(client, generation); }).detach();
        }
        close(server);
    }
}

void HostLink::read_loop(int descriptor, uint64_t generation) {
    uint8_t head[header_size];
    std::vector<uint8_t> payload;
    for (;;) {
        if (!read_all(descriptor, head, sizeof(head))) break;
        const auto header = decode_header(head);
        if (!header) break;
        payload.resize(header->size);
        if (!read_all(descriptor, payload.data(), payload.size())) break;
        std::lock_guard lock(mutex_);
        const auto it = pending_.find(header->session);
        // A reply to a request that timed out finds no one.
        if (it != pending_.end() && generation == generation_) {
            it->second->done = true;
            it->second->status = header->status;
            it->second->payload.swap(payload);
            changed_.notify_all();
        }
    }
    {
        std::lock_guard lock(mutex_);
        if (generation == generation_ && connection_ == descriptor) {
            connection_ = -1;
            ++generation_;
            ALOGW("the host's codecs went away");
        }
    }
    changed_.notify_all();
    close(descriptor);
}

int HostLink::call(uint32_t session, Operation operation, uint16_t flags, const uint8_t* payload,
                   size_t size, std::vector<uint8_t>* reply, std::chrono::milliseconds connect_wait,
                   std::chrono::milliseconds timeout) {
    if (size > largest_payload) return -EMSGSIZE;
    Pending pending;
    int descriptor;
    uint64_t generation;
    {
        std::unique_lock lock(mutex_);
        if (!changed_.wait_for(lock, connect_wait, [this] { return connection_ >= 0; }))
            return -ENOTCONN;
        descriptor = connection_;
        generation = generation_;
        pending_[session] = &pending;
    }
    Header header;
    header.size = static_cast<uint32_t>(size);
    header.operation = operation;
    header.flags = flags;
    header.session = session;
    auto bytes = encode_header(header);
    bytes.insert(bytes.end(), payload, payload + size);
    bool sent;
    {
        std::lock_guard lock(write_mutex_);
        sent = write_all(descriptor, bytes.data(), bytes.size());
    }
    std::unique_lock lock(mutex_);
    int status = -ECONNRESET;
    if (sent) {
        const bool answered = changed_.wait_for(lock, timeout, [&] {
            return pending.done || generation != generation_;
        });
        if (pending.done) {
            status = pending.status;
            if (reply) reply->swap(pending.payload);
        } else if (!answered) {
            status = -ETIMEDOUT;
        }
    } else if (generation == generation_ && connection_ == descriptor) {
        shutdown(descriptor, SHUT_RDWR);
    }
    pending_.erase(session);
    return status;
}

}  // namespace andarium::audio_codec
