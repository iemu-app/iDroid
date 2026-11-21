// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "uml_darwin_network.h"
#include "platform/descriptor.hpp"

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <memory>
#include <mutex>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace uml::network {

/*
 * The host side of the guest's host sockets: each guest TCP or UDP socket is
 * a non-blocking Darwin socket in this table, named by an identifier the
 * guest kernel holds. One thread waits in a kqueue for the one-shot
 * readiness the kernel arms, merges what fires per socket, and keeps the
 * notification descriptor readable while any is pending.
 *
 * Every method returns a non-negative result or a negated Linux errno and is
 * safe to call from any vCPU carrier at once; none blocks on the network.
 */
struct HostSocketPolicy final {
	/* A guest listener bound to 0.0.0.0 or :: listens on the host's
	 * 127.0.0.1 and ::1 unless this is set, so a guest service is
	 * reachable from this device and refuses its network. */
	bool wildcard_binds_reach_network{};
};

class HostSockets final {
public:
	explicit HostSockets(HostSocketPolicy policy = {}) noexcept;
	~HostSockets();

	HostSockets(const HostSockets &) = delete;
	HostSockets &operator=(const HostSockets &) = delete;

	/* Creates the kqueue and the notification pipe and starts the thread.
	 * Call it with the guest timer blocked, as for any host thread. */
	int start();
	/* Joins the thread and closes every socket. */
	void stop() noexcept;

	[[nodiscard]] int irq_fd() const noexcept;
	int events(darwin_uml_hsock_event *events, unsigned int capacity) noexcept;

	int open(int family, int type) noexcept;
	int close(int socket) noexcept;
	int bind(int socket, const darwin_uml_hsock_address &address) noexcept;
	int connect(int socket, const darwin_uml_hsock_address &address) noexcept;
	int listen(int socket, int backlog) noexcept;
	int accept(int socket, darwin_uml_hsock_address *peer) noexcept;
	long send(int socket, const void *buffer, std::size_t length,
		  unsigned int flags, const darwin_uml_hsock_address *to) noexcept;
	long receive(int socket, void *buffer, std::size_t capacity,
		     unsigned int flags, darwin_uml_hsock_address *from,
		     unsigned int *flags_out, unsigned long *length_out) noexcept;
	int shutdown(int socket, int how) noexcept;
	int name(int socket, bool peer, darwin_uml_hsock_address &address) noexcept;
	int set_option(int socket, int option, const void *value,
		       unsigned int length) noexcept;
	int get_option(int socket, int option, void *value,
		       unsigned int *length) noexcept;
	long receive_error(int socket, darwin_uml_hsock_error &error,
			   void *buffer, std::size_t capacity) noexcept;
	int pending(int socket) noexcept;
	int poll(int socket) noexcept;
	int arm(int socket, unsigned int ready) noexcept;

	[[nodiscard]] std::size_t open_sockets() const noexcept;

private:
	struct Entry final {
		uml::platform::UniqueDescriptor descriptor;
		int family{};
		int type{};
		/* Bound to 0.0.0.0 or ::, which a listener narrows to loopback
		 * unless the policy says otherwise. */
		std::atomic<bool> wildcard{true};
		std::atomic<bool> listening{};
		/* A wildcard listener narrowed to loopback: the host socket
		 * listens on 127.0.0.1 or ::1, and one of both families also on
		 * 127.0.0.1 through loopback4. Set once loopback4 is. */
		std::atomic<bool> narrowed{};
		uml::platform::UniqueDescriptor loopback4;
		/* Accepted through loopback4: an IPv4 connection that the
		 * guest's IPv6 socket sees through IPv4-mapped addresses. */
		bool mapped{};
		/* A UDP socket connected to port 0, which Linux allows as a route
		 * check: the host connects to a stand-in port and the guest is
		 * told port 0. */
		std::atomic<bool> peer_port_zero{};

		/* ICMP echo sockets. */
		bool icmp{};
		std::atomic<bool> receive_errors{};
		std::mutex icmp_mutex;
		/* The echo identifier, network byte order: the socket's port. */
		std::uint16_t identifier{};
		/* Replies for the guest, demultiplexed from everything Darwin
		 * hands the socket, and the buffer Darwin's datagrams land in:
		 * the bridge runs on a guest kernel stack, which has no room. */
		struct Reply final {
			std::vector<std::uint8_t> message;
			darwin_uml_hsock_address from{};
		};
		std::deque<Reply> replies;
		std::vector<std::uint8_t> scratch;
		struct QueuedError final {
			darwin_uml_hsock_error error{};
			std::vector<std::uint8_t> quoted;
		};
		std::deque<QueuedError> errors;
		/* A fatal error for a socket without IP_RECVERR, or the error
		 * the newest queued one reports through SO_ERROR. */
		int pending_error{};
		bool connected{};
	};

	/* Reads what Darwin queued on an ICMP socket into its reply and error
	 * queue. The caller holds the entry's icmp_mutex. */
	void collect_icmp(Entry &entry) noexcept;
	int allocate_identifier(std::uint16_t requested) noexcept;
	void release_identifier(std::uint16_t identifier) noexcept;

	/* Moves a wildcard listener to the host's loopback addresses. */
	int narrow(Entry &entry, int backlog) noexcept;
	[[nodiscard]] std::shared_ptr<Entry> find(int socket) const noexcept;
	int insert(std::shared_ptr<Entry> entry) noexcept;
	void run() noexcept;
	void post(int socket, std::uint32_t ready) noexcept;

	HostSocketPolicy policy_;
	mutable std::mutex table_mutex_;
	std::unordered_map<int, std::shared_ptr<Entry>> table_;
	int next_identifier_{1};
	std::unordered_set<std::uint16_t> echo_identifiers_;
	std::uint16_t next_echo_identifier_{};

	uml::platform::UniqueDescriptor queue_;
	uml::platform::UniqueDescriptor notify_read_;
	uml::platform::UniqueDescriptor notify_write_;
	std::mutex events_mutex_;
	/* Pending readiness per socket, in arrival order of first event. */
	std::vector<darwin_uml_hsock_event> pending_;
	std::unordered_map<int, std::size_t> pending_index_;
	bool notified_{};
	std::thread worker_;
	bool started_{};
};

} // namespace uml::network
