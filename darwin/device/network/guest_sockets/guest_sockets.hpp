// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "uml_darwin_network.h"
#include "platform/descriptor.hpp"

#include <chrono>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <thread>
#include <vector>

namespace uml::network {

/*
 * Guest sockets (darwin_uml_gsock_*): TCP and UDP sockets of the guest's own
 * network stack that the host opens as a Linux user of the guest. The host
 * side of each is a descriptor the caller hands over: a stream or datagram
 * socket (one end of a socket pair, or a connection the host accepted). The
 * guest socket's bytes go to it, and what is read from it goes to the guest
 * socket; the descriptor's end of stream shuts the guest socket's sending
 * side, the peer's end of stream shuts the descriptor's, and the descriptor
 * closes once the guest socket has closed and all it sent is written.
 *
 * One thread waits in a kqueue on the descriptors and keeps the
 * notification descriptor readable while the kernel has events to read.
 * Darwin reports no event when the peer of a datagram socket pair closes,
 * only a read's ECONNRESET, so while datagram sockets are open the thread
 * also reads each of them once a second.
 * Every bridge method returns a non-negative result or a negated Linux
 * errno and never blocks.
 */
class GuestSockets final {
public:
	/* What one direction holds before it stops reading its source. */
	static constexpr std::size_t buffer_limit = 256 * 1024;
	static constexpr std::size_t datagram_limit = 64;

	GuestSockets() noexcept;
	~GuestSockets();

	GuestSockets(const GuestSockets &) = delete;
	GuestSockets &operator=(const GuestSockets &) = delete;

	/* Creates the kqueue and the notification pipe and starts the thread.
	 * Call it with the guest timer blocked, as for any host thread. */
	int start();
	void stop() noexcept;

	/* Opens a guest socket of `type` (DARWIN_UML_HSOCK_STREAM or _DGRAM)
	 * as Linux user `uid`, connected to `peer`, and carries it on
	 * `descriptor`, which it takes. Blocks until the guest's connect ends
	 * or `timeout` passes. Returns 0, or a negated Linux errno:
	 * -ENODEV when not started, -ETIMEDOUT, or the guest's own. */
	int connect(uml::platform::UniqueDescriptor descriptor, std::uint32_t uid,
		    std::uint32_t type, const darwin_uml_hsock_address &peer,
		    std::chrono::milliseconds timeout) noexcept;
	/* Carries `descriptor`, a connection or the datagrams of `source`, a
	 * peer of this host, into the guest through hostnet0 to `port` (host
	 * order) of the guest's address (DARWIN_UML_GSOCK_INBOUND): the guest
	 * receives them as the network's, from source's address. Blocks and
	 * returns as connect() does; -ENETUNREACH outside tproxy mode. */
	int inbound(uml::platform::UniqueDescriptor descriptor, std::uint32_t type,
		    const darwin_uml_hsock_address &source, std::uint16_t port,
		    std::chrono::milliseconds timeout) noexcept;

	/* The bridge's entries, called by the guest kernel. */
	[[nodiscard]] int irq_fd() const noexcept;
	int events(darwin_uml_hsock_event *events, unsigned int capacity) noexcept;
	int request(int socket, struct darwin_uml_gsock_request *request) noexcept;
	int connected(int socket, int result) noexcept;
	long read(int socket, void *buffer, std::size_t capacity) noexcept;
	long write(int socket, const void *buffer, std::size_t length) noexcept;
	int shutdown(int socket) noexcept;
	int end(int socket, int error) noexcept;

	/* Open guest sockets, for tests. */
	[[nodiscard]] std::size_t open_sockets() const noexcept;

	/* The guest sockets of the run under way, which the runtime and the
	 * launchers reach outside the guest's calls; null between runs. */
	[[nodiscard]] static std::shared_ptr<GuestSockets> active() noexcept;
	static void publish(std::shared_ptr<GuestSockets> sockets) noexcept;

private:
	enum class State { waiting, open, failed };

	struct Entry final {
		uml::platform::UniqueDescriptor descriptor;
		struct darwin_uml_gsock_request request{};
		bool stream{};
		State state{State::waiting};
		int result{};
		/* The kernel read the request, and the caller gave up on the
		 * connect. */
		bool requested{};
		bool abandoned{};
		/* Toward the guest: a stream's bytes, or whole datagrams. */
		std::vector<std::uint8_t> inbound;
		std::size_t inbound_offset{};
		std::deque<std::vector<std::uint8_t>> inbound_datagrams;
		bool inbound_end{};
		/* From the guest, waiting for the descriptor. */
		std::vector<std::uint8_t> outbound;
		std::size_t outbound_offset{};
		/* The peer ended its stream; the guest socket closed. */
		bool guest_ended{};
		bool kernel_done{};
		bool shut{};
		bool reading{};
		bool writing{};
		/* Counted among the open datagram sockets. */
		bool swept{};
	};

	int open(uml::platform::UniqueDescriptor descriptor,
		 const struct darwin_uml_gsock_request &request,
		 std::chrono::milliseconds timeout) noexcept;
	void run() noexcept;
	void post(int socket, std::uint32_t ready) noexcept;
	/* With mutex_ held. */
	void watch_locked(int socket, Entry &entry) noexcept;
	void fill_locked(int socket, Entry &entry, bool closed) noexcept;
	void flush_locked(int socket, Entry &entry) noexcept;
	void finish_locked(int socket, Entry &entry) noexcept;
	void erase_locked(int socket) noexcept;
	void sweep_locked() noexcept;
	[[nodiscard]] std::size_t inbound_size(const Entry &entry) const noexcept;

	mutable std::mutex mutex_;
	std::condition_variable decided_;
	std::map<int, std::unique_ptr<Entry>> table_;
	int next_identifier_{1};
	std::size_t datagrams_{};
	bool sweeping_{};

	uml::platform::UniqueDescriptor queue_;
	uml::platform::UniqueDescriptor notify_read_;
	uml::platform::UniqueDescriptor notify_write_;
	std::mutex events_mutex_;
	std::vector<darwin_uml_hsock_event> pending_;
	std::map<int, std::size_t> pending_index_;
	bool notified_{};
	std::thread worker_;
	bool started_{};
};

} // namespace uml::network
