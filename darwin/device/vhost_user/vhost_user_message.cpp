// SPDX-License-Identifier: GPL-2.0-or-later

#include "vhost_user_message.hpp"

#include "platform/descriptor.hpp"
#include "descriptor_ceiling.hpp"

#ifndef UML_GPU_STOP_WAIT_TESTING
#define UML_GPU_STOP_WAIT_TESTING 0
#endif
#if UML_GPU_STOP_WAIT_TESTING
#include "vhost_user_message_testing.hpp"
#include <chrono>
#include <condition_variable>
#include <mutex>
#endif

#include <algorithm>
#include <array>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstddef>
#include <cstring>
#include <optional>
#include <poll.h>
#include <stdexcept>
#include <string>
#include <sys/socket.h>

namespace uml::gpu {
#if UML_GPU_STOP_WAIT_TESTING
namespace testing {
namespace {

std::mutex stopWaitMutex;
std::condition_variable stopWaitChanged;
std::uint64_t stopWaitCount;

void notifyStopWait() noexcept
{
    {
        std::lock_guard lock(stopWaitMutex);
        ++stopWaitCount;
    }
    stopWaitChanged.notify_all();
}

} // namespace

void resetStopWaitObserver() noexcept
{
    std::lock_guard lock(stopWaitMutex);
    stopWaitCount = 0;
}

bool waitForStopWaitCount(
    std::uint64_t count,
    std::uint32_t timeoutMilliseconds) noexcept
{
    std::unique_lock lock(stopWaitMutex);
    return stopWaitChanged.wait_for(
        lock,
        std::chrono::milliseconds {timeoutMilliseconds},
        [count] { return stopWaitCount >= count; });
}

} // namespace testing
#endif
namespace {

#ifndef UML_GPU_STOP_POLL_TIMEOUT_MILLISECONDS
#define UML_GPU_STOP_POLL_TIMEOUT_MILLISECONDS 100
#endif
constexpr int stopPollTimeoutMilliseconds =
    UML_GPU_STOP_POLL_TIMEOUT_MILLISECONDS;
static_assert(stopPollTimeoutMilliseconds > 0);
// Receive more than the protocol accepts so malformed over-limit bundles are
// still delivered to user space and can be closed deterministically. Darwin
// can install a trailing descriptor before reporting MSG_CTRUNC when the
// control buffer ends exactly at the accepted limit.
constexpr std::size_t maximumControlDescriptors =
    maximumVhostUserDescriptors * 4U;

void adoptReceivedDescriptors(
    msghdr& header,
    ReceivedDescriptors& destination);

/* A recvmsg on a Unix socket that cannot install the descriptors its message
 * carries fails with one of these, and with none of them for a message that
 * carries no descriptors. Darwin answers EMSGSIZE when the process's file
 * table holds no free slot at all and EMFILE when a slot exists above the
 * ceiling but allocating it would cross that ceiling, which is the same
 * exhaustion seen from a table that grew before the ceiling was lowered.
 * ENFILE is the machine's table rather than this process's.
 */
[[nodiscard]] bool descriptorTableIsFull(int error) noexcept
{
    return error == EMSGSIZE || error == EMFILE || error == ENFILE;
}

/* Say what that means, because "Message too long" reads as a protocol fault
 * and sends the reader after a defect that is not there.
 */
[[nodiscard]] std::string describeDescriptorRefusal()
{
    return "vhost-user read failed: the host file table is full, so the "
        "descriptors this message carries could not be installed (" +
        uml::platform::describeDescriptorCeiling() + ")";
}

/* What limits one receive: the allowance of a frame whose first byte has
 * arrived, and the budget of the wait it belongs to. */
class FrameClock final {
public:
    enum class Spent {
        none,
        wait,
        frame,
    };

    explicit FrameClock(const FrameBound* bound) noexcept : bound_(bound) {}

    [[nodiscard]] int watch() const noexcept
    {
        return bound_ != nullptr ? bound_->watch : -1;
    }

    /* Whether a budget runs, so that the polls are timed. */
    [[nodiscard]] bool timed() const noexcept
    {
        return frame_.has_value() ||
            (bound_ != nullptr && bound_->wait != nullptr);
    }

    void received()
    {
        if (bound_ == nullptr || frame_ ||
            bound_->allowance <= std::chrono::steady_clock::duration::zero()) {
            return;
        }
        frame_.emplace(
            bound_->allowance,
            "vhost-user frame incomplete: its remaining bytes did not arrive "
            "within " +
                describeWaitTime(bound_->allowance) + " of its first byte");
    }

    /* `timeout`, a poll's, cut so that the poll ends with the budget that
     * runs and, with one running, at least every interval: whoever stops the
     * receive is looked for then. */
    [[nodiscard]] int pollTimeout(int timeout) const noexcept
    {
        if (!timed())
            return timeout;
        int bounded = bound_->pollIntervalMilliseconds > 0
            ? bound_->pollIntervalMilliseconds
            : stopPollTimeoutMilliseconds;
        if (frame_)
            bounded = frame_->pollTimeout(bounded);
        if (bound_->wait != nullptr)
            bounded = bound_->wait->pollTimeout(bounded);
        return timeout < 0 ? bounded : std::min(timeout, bounded);
    }

    /* Which budget a poll that begins now finds spent: only a poll that found
     * nothing after that fails the receive, so a byte that is there is read
     * whatever the time and a late peer is not mistaken for a silent one. */
    [[nodiscard]] Spent spent() const noexcept
    {
        if (bound_ != nullptr && bound_->wait != nullptr &&
            bound_->wait->spent()) {
            return Spent::wait;
        }
        return frame_ && frame_->spent() ? Spent::frame : Spent::none;
    }

    void charge(
        std::chrono::steady_clock::duration elapsed,
        int askedMilliseconds) noexcept
    {
        if (frame_)
            frame_->charge(elapsed, askedMilliseconds);
        if (bound_->wait != nullptr)
            bound_->wait->charge(elapsed, askedMilliseconds);
    }

    [[noreturn]] void fail(Spent which) const
    {
        if (which == Spent::wait)
            bound_->wait->fail();
        frame_->fail();
    }

    [[nodiscard]] std::chrono::steady_clock::time_point now() const noexcept
    {
        return bound_->now != nullptr
            ? bound_->now()
            : std::chrono::steady_clock::now();
    }

private:
    const FrameBound* bound_;
    std::optional<WaitBudget> frame_;
};

[[nodiscard]] bool waitForInput(
    int descriptor,
    const std::atomic_bool* stopRequested,
    FrameClock& frame)
{
    for (;;) {
        if (stopRequested != nullptr &&
            stopRequested->load(std::memory_order_acquire)) {
            return false;
        }
        std::array<pollfd, 2> polled {{
            {.fd = descriptor, .events = POLLIN, .revents = 0},
            {.fd = frame.watch(), .events = POLLPRI, .revents = 0},
        }};
        const nfds_t count = frame.watch() >= 0 ? 2 : 1;
#if UML_GPU_STOP_WAIT_TESTING
        // Signal only when no byte is immediately readable. A notification
        // therefore proves that every fragment currently queued on the stream
        // has been consumed and the next production-shaped poll will block.
        pollfd readinessProbe = polled[0];
        if (::poll(&readinessProbe, 1, 0) == 0)
            testing::notifyStopWait();
#endif
        const bool timed = frame.timed();
        const auto spent = frame.spent();
        const int asked = frame.pollTimeout(
            stopRequested == nullptr ? -1 : stopPollTimeoutMilliseconds);
        const auto started = timed
            ? frame.now()
            : std::chrono::steady_clock::time_point {};
        const int result = ::poll(polled.data(), count, asked);
        if (timed)
            frame.charge(frame.now() - started, asked);
        if (result < 0) {
            if (errno == EINTR)
                continue;
            throw std::runtime_error(
                "vhost-user poll failed: " +
                std::string(std::strerror(errno)));
        }
        if (result == 0) {
            if (spent != FrameClock::Spent::none)
                frame.fail(spent);
            continue;
        }
        if (count == 2 && (polled[1].revents & POLLNVAL) != 0)
            throw std::runtime_error("invalid vhost-user descriptor");
        // The watched socket first: nothing it releases may be taken once its
        // peer has gone.
        if (count == 2 && (polled[1].revents & (POLLHUP | POLLERR)) != 0)
            throw VhostUserWatchedPeerEnded {};
        if ((polled[0].revents & POLLNVAL) != 0)
            throw std::runtime_error("invalid vhost-user descriptor");
        if (polled[0].revents == 0)
            continue;
        return true;
    }
}

bool receiveExact(
    int descriptor,
    void* destination,
    std::size_t length,
    ReceivedDescriptors& descriptors,
    const std::atomic_bool* stopRequested,
    FrameClock& frame)
{
    auto* bytes = static_cast<std::uint8_t*>(destination);
    while (length != 0) {
        if (!waitForInput(descriptor, stopRequested, frame))
            return false;
        alignas(cmsghdr) std::array<
            std::uint8_t,
            CMSG_SPACE(sizeof(int) * maximumControlDescriptors)> control {};
        iovec vector {
            .iov_base = bytes,
            .iov_len = length,
        };
        msghdr header {
            .msg_name = nullptr,
            .msg_namelen = 0,
            .msg_iov = &vector,
            .msg_iovlen = 1,
            .msg_control = control.data(),
            .msg_controllen = control.size(),
            .msg_flags = 0,
        };
        const auto count = ::recvmsg(descriptor, &header, MSG_DONTWAIT);
        if (count == 0)
            return false;
        if (count < 0) {
            if (errno == EINTR)
                continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK)
                continue;
            if (descriptorTableIsFull(errno))
                throw std::runtime_error(describeDescriptorRefusal());
            throw std::runtime_error(
                "vhost-user read failed: " +
                std::string(std::strerror(errno)));
        }
        adoptReceivedDescriptors(header, descriptors);
        frame.received();
        bytes += count;
        length -= static_cast<std::size_t>(count);
    }
    return true;
}

void adoptReceivedDescriptors(
    msghdr& header,
    ReceivedDescriptors& destination)
{
    bool malformed = (header.msg_flags & MSG_CTRUNC) != 0;
    int descriptorError = 0;
    for (cmsghdr* control = CMSG_FIRSTHDR(&header);
         control != nullptr;
         control = CMSG_NXTHDR(&header, control)) {
        if (control->cmsg_len < CMSG_LEN(0)) {
            malformed = true;
            continue;
        }
        if (control->cmsg_level != SOL_SOCKET ||
            control->cmsg_type != SCM_RIGHTS) {
            continue;
        }

        const std::size_t payloadSize =
            control->cmsg_len - CMSG_LEN(0);
        if (payloadSize % sizeof(int) != 0)
            malformed = true;
        const std::size_t descriptorCount = payloadSize / sizeof(int);
        const auto* descriptorBytes =
            reinterpret_cast<const std::uint8_t*>(CMSG_DATA(control));
        for (std::size_t index = 0; index < descriptorCount; ++index) {
            int rawDescriptor = -1;
            std::memcpy(
                &rawDescriptor,
                descriptorBytes + index * sizeof(rawDescriptor),
                sizeof(rawDescriptor));
            UniqueDescriptor owned(rawDescriptor);
            if (!uml::platform::configureDescriptor(
                    rawDescriptor, {.closeOnExec = true}) &&
                descriptorError == 0) {
                descriptorError = errno;
            }
            if (!destination.adopt(std::move(owned)))
                malformed = true;
        }
    }

    if (descriptorError != 0) {
        throw std::runtime_error(
            "configuring received vhost-user descriptor failed: " +
            std::string(std::strerror(descriptorError)));
    }
    if (malformed)
        throw std::runtime_error("truncated vhost-user descriptor list");
}

} // namespace

bool vhostUserPeerHasEnded(int socket) noexcept
{
    for (;;) {
        pollfd watched {.fd = socket, .events = POLLPRI, .revents = 0};
        const int result = ::poll(&watched, 1, 0);
        if (result < 0 && errno == EINTR)
            continue;
        return result > 0 && (watched.revents & (POLLHUP | POLLERR)) != 0;
    }
}

std::string describeWaitTime(std::chrono::steady_clock::duration allowance)
{
    const auto milliseconds =
        std::chrono::duration_cast<std::chrono::milliseconds>(allowance)
            .count();
    return milliseconds % 1000 == 0
        ? std::to_string(milliseconds / 1000) + " s"
        : std::to_string(milliseconds) + " ms";
}

bool receiveVhostUserMessage(
    int socket,
    VhostUserMessage& message,
    const std::atomic_bool* stopRequested,
    const FrameBound* bound)
{
    message = VhostUserMessage {};
    FrameClock frame {bound};
    // Every stream fragment uses recvmsg rather than falling back to recv.
    // SCM_RIGHTS may accompany any byte in a fragmented frame, and the kernel
    // installs those descriptors as soon as that fragment is consumed.
    if (!receiveExact(
            socket,
            &message.header,
            sizeof(message.header),
            message.descriptors,
            stopRequested,
            frame)) {
        return false;
    }
    if ((message.header.flags & protocol::vhostUserVersionMask) !=
        protocol::vhostUserVersion) {
        throw std::runtime_error("unsupported vhost-user protocol version");
    }
    if (message.header.size > maximumVhostUserMessagePayload)
        throw std::runtime_error("oversized vhost-user message");

    message.payload.resize(message.header.size);
    return receiveExact(
        socket,
        message.payload.data(),
        message.payload.size(),
        message.descriptors,
        stopRequested,
        frame);
}

bool writeFailureMeansPeerClosed(int error) noexcept
{
    return error == EPIPE || error == ECONNRESET || error == ENOTCONN;
}

} // namespace uml::gpu
