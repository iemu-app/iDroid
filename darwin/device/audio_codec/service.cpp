// SPDX-License-Identifier: GPL-2.0-or-later
#include "service.hpp"

#include "protocol.hpp"
#include "sessions.hpp"

#include <algorithm>
#include <array>
#include <cerrno>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <sys/socket.h>
#include <unistd.h>
#include <vector>

namespace uml::audio_codec {
namespace {

/* Waits until the stream has data (true) or the stop pipe is readable or the
 * stream failed (false). */
bool waitReadable(int descriptor, int stop)
{
    for (;;) {
        std::array<pollfd, 2> fds {{{descriptor, POLLIN, 0}, {stop, POLLIN, 0}}};
        const int ready = ::poll(fds.data(), stop >= 0 ? 2 : 1, -1);
        if (ready < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (stop >= 0 && fds[1].revents) return false;
        if (fds[0].revents & (POLLIN | POLLHUP | POLLERR)) return true;
    }
}

bool waitWritable(int descriptor, int stop)
{
    for (;;) {
        std::array<pollfd, 2> fds {{{descriptor, POLLOUT, 0}, {stop, POLLIN, 0}}};
        const int ready = ::poll(fds.data(), stop >= 0 ? 2 : 1, -1);
        if (ready < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (stop >= 0 && fds[1].revents) return false;
        if (fds[0].revents & (POLLHUP | POLLERR)) return false;
        if (fds[0].revents & POLLOUT) return true;
    }
}

/* Reads exactly `bytes.size()` bytes. False at the stream's end, a failure
 * or a stop. */
bool readAll(int descriptor, int stop, std::uint8_t* data, std::size_t size)
{
    std::size_t done = 0;
    while (done < size) {
        if (!waitReadable(descriptor, stop)) return false;
        const ssize_t got = ::recv(descriptor, data + done, size - done, MSG_DONTWAIT);
        if (got == 0) return false;
        if (got < 0) {
            if (errno == EINTR || errno == EAGAIN) continue;
            return false;
        }
        done += static_cast<std::size_t>(got);
    }
    return true;
}

bool writeAll(int descriptor, int stop, const std::uint8_t* data, std::size_t size)
{
    std::size_t done = 0;
    while (done < size) {
        const ssize_t sent = ::send(descriptor, data + done, size - done, MSG_DONTWAIT);
        if (sent < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN) {
                if (!waitWritable(descriptor, stop)) return false;
                continue;
            }
            return false;
        }
        done += static_cast<std::size_t>(sent);
    }
    return true;
}

} // namespace

void serveConnection(int descriptor, int stop)
{
    int one = 1;
    (void)::setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    Sessions sessions;
    std::array<std::uint8_t, protocol::headerSize> head {};
    std::vector<std::uint8_t> payload;
    for (;;) {
        if (!readAll(descriptor, stop, head.data(), head.size())) return;
        const auto header = protocol::decodeHeader(head);
        if (!header) return;
        payload.resize(header->size);
        if (!readAll(descriptor, stop, payload.data(), payload.size())) return;
        const auto reply = sessions.handle(*header, payload);
        auto out = protocol::encodeHeader(reply.header);
        out.insert(out.end(), reply.payload.begin(), reply.payload.end());
        if (!writeAll(descriptor, stop, out.data(), out.size())) return;
    }
}

Service::Service(Connect connect, std::chrono::milliseconds firstRetry,
    std::chrono::milliseconds longestRetry)
    : connect_(std::move(connect)), firstRetry_(firstRetry), longestRetry_(longestRetry)
{
    int pipe[2];
    if (::pipe(pipe) == 0) {
        stopRead_ = pipe[0];
        stopWrite_ = pipe[1];
        ::fcntl(stopRead_, F_SETFD, FD_CLOEXEC);
        ::fcntl(stopWrite_, F_SETFD, FD_CLOEXEC);
    }
    thread_ = std::thread([this] { run(); });
}

Service::~Service()
{
    stop();
    if (stopRead_ >= 0) ::close(stopRead_);
    if (stopWrite_ >= 0) ::close(stopWrite_);
}

void Service::stop() noexcept
{
    {
        std::lock_guard lock(mutex_);
        if (stopping_ && !thread_.joinable()) return;
        stopping_ = true;
    }
    wake_.notify_all();
    if (stopWrite_ >= 0) {
        const char byte = 0;
        (void)::write(stopWrite_, &byte, 1);
    }
    if (thread_.joinable() && thread_.get_id() != std::this_thread::get_id()) thread_.join();
}

void Service::run()
{
    pthread_setname_np("uml-audio-codec");
    auto retry = firstRetry_;
    for (;;) {
        {
            std::lock_guard lock(mutex_);
            if (stopping_) return;
        }
        const int descriptor = connect_();
        if (descriptor >= 0) {
            connections_.fetch_add(1);
            serveConnection(descriptor, stopRead_);
            ::close(descriptor);
            retry = firstRetry_;
        } else {
            retry = std::min(retry * 2, longestRetry_);
        }
        std::unique_lock lock(mutex_);
        wake_.wait_for(lock, descriptor >= 0 ? firstRetry_ : retry, [this] { return stopping_; });
    }
}

} // namespace uml::audio_codec
