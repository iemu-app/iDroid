// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "uml_darwin_network.h"
#include "memory/mmu/word_shared_mutex.hpp"
#include "platform/descriptor.hpp"

#include <sys/socket.h>

#include <array>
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

class HostResolver;

/*
 * The host side of the guest's host sockets: each guest TCP or UDP socket is
 * a non-blocking Darwin socket in this table, named by an identifier the
 * guest kernel holds. One thread waits in a kqueue for the one-shot
 * readiness the kernel arms, merges what fires per socket, and keeps the
 * notification descriptor readable while any is pending.
 *
 * Every method returns a non-negative result or a negated Linux errno and is
 * safe to call from any vCPU carrier at once; none blocks on the network.
 *
 * With a name server, the run's DNS stays on the host: a socket connected or
 * sending to its port 53 is answered by the host's resolver (mDNSResponder)
 * over a Unix socket pair, and a TCP connection to any other of its ports
 * is refused.
 *
 * A port forward (port_forwards.hpp) enters the sockets it takes for the
 * guest's own network here and queues them for the kernel's proxy, which
 * carries each into the guest as a flow from its peer (darwin_uml_hsock_
 * inbound() in uml_darwin_network.h).
 */
struct HostSocketPolicy final {
	/* A guest listener bound to 0.0.0.0 or :: listens on the host's
	 * 127.0.0.1 and ::1 unless this is set, so a guest service is
	 * reachable from this device and refuses its network. */
	bool wildcard_binds_reach_network{};
	/* The IPv4 address the host answers DNS on, or zero for none. */
	std::array<std::uint8_t, 4> name_server{};
};

class HostSockets final {
public:
	explicit HostSockets(HostSocketPolicy policy = {}) noexcept;
	~HostSockets();

	HostSockets(const HostSockets &) = delete;
	HostSockets &operator=(const HostSockets &) = delete;

	/* A started run's table, which the port forwards reach from their
	 * own thread; none between runs. */
	[[nodiscard]] static std::shared_ptr<HostSockets> active() noexcept;
	static void publish(std::shared_ptr<HostSockets> sockets) noexcept;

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

	/* Gives the guest back what the host took while it had the process
	 * suspended: iOS disconnects every Internet socket of a suspended
	 * application, and tells neither a waiter nor a kqueue of a listener.
	 * A datagram socket or a listener so lost would stay readable with
	 * nothing to read, or silent, for ever; each gets a new host socket
	 * with its options, address and peer. The guest hears of what cannot
	 * come back, as of a socket its own system destroyed (SOCK_DESTROY). A
	 * connection is over: its next read says ECONNRESET. An address or port
	 * that another application has now, or the device no longer has, is
	 * lost: a datagram socket says ECONNABORTED once and is then unbound, a
	 * listener hangs up and refuses to accept. Wakes whoever waits on any
	 * of them. Call it when the process runs again. */
	void renew() noexcept;

	/* The inbound sockets the kernel has not taken yet, at most. */
	static constexpr std::size_t inbound_limit = 256;
	/* Enters `descriptor`, a connection (DARWIN_UML_HSOCK_STREAM) or a
	 * datagram socket of one peer (_DGRAM) that a port forward took from
	 * `peer`, and queues it for the kernel to carry to the guest's `port`
	 * (network byte order). Returns the socket's identifier, or a negated
	 * errno (-ENOBUFS when the queue is full, -ENODEV when the table is
	 * stopped) after closing the descriptor. */
	int queue_inbound(uml::platform::UniqueDescriptor descriptor, int type,
			  const darwin_uml_hsock_address &peer,
			  std::uint16_t port) noexcept;
	/* darwin_uml_hsock_inbound(). */
	int take_inbound(struct darwin_uml_hsock_inbound *inbound,
			 unsigned int capacity) noexcept;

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
		/* The host has carried the socket's traffic: it can no longer
		 * become the resolver's. */
		std::atomic<bool> used{};
		/* A port forward's UDP peer: one end of a Unix pair. */
		bool unix_pair{};
		/* A connection the host took away. */
		std::atomic<bool> reset{};
		/* A datagram socket that lost its address, until the guest is
		 * told, and a listener that did, until it listens again. */
		std::atomic<bool> aborted{};
		std::atomic<bool> ended{};
		/* What a new host socket for this one needs to be told, under
		 * `name_mutex`, which also keeps the calls that change it off a
		 * renewal: the address bound and the peer connected to (family 0:
		 * none), a listener's backlog and the ways shut down. */
		std::mutex name_mutex;
		darwin_uml_hsock_address bound{};
		darwin_uml_hsock_address peer{};
		int backlog{};
		std::array<bool, 2> shut{};
		/* A renewed socket whose peer had no route yet: the next send
		 * connects it. */
		std::atomic<bool> connect_owed{};
		/* Answered by the host's resolver: the descriptor is one end
		 * of a Unix socket pair and the guest sees `resolver_peer` at
		 * the other. A datagram socket's answers are written into
		 * `answers`; a stream's other end is the resolver's. Set
		 * once, under resolver_mutex, before `resolver`. */
		std::atomic<bool> resolver{};
		std::mutex resolver_mutex;
		std::shared_ptr<uml::platform::UniqueDescriptor> answers;
		darwin_uml_hsock_address resolver_peer{};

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

	/* Whether the socket was lost; a socket that can go on has a new host
	 * socket then. */
	bool renew(Entry &entry) noexcept;
	/* Puts a renewed listener, and its companion if it has one, back at
	 * `port` (network byte order); false when that is not to be had. */
	static bool listen_again(Entry &entry, std::uint16_t port,
				 int companion) noexcept;
	/* Connects a renewed socket to the peer it had; false, with the
	 * connection owed, when it cannot be. */
	static bool connect_again(Entry &entry) noexcept;
	/* Binds a wildcard socket again until Darwin picks a port that is free
	 * on the loopback addresses too. */
	static int settle_port(Entry &entry, const sockaddr_storage &storage,
			       socklen_t length) noexcept;
	/* Moves a wildcard listener to the host's loopback addresses. */
	int narrow(Entry &entry, int backlog) noexcept;
	[[nodiscard]] bool addresses_name_server(
		const darwin_uml_hsock_address &address) const noexcept;
	/* Makes the socket the resolver's, its peer `peer`. */
	int attach_resolver(Entry &entry,
			    const darwin_uml_hsock_address &peer) noexcept;
	long resolve(Entry &entry, int socket, const void *buffer,
		     std::size_t length) noexcept;
	[[nodiscard]] std::shared_ptr<Entry> find(int socket) const noexcept;
	int insert(std::shared_ptr<Entry> entry) noexcept;
	void run() noexcept;
	void post(int socket, std::uint32_t ready) noexcept;

	HostSocketPolicy policy_;
	std::unique_ptr<HostResolver> resolver_;
	/* Every call on a socket looks it up here, from whichever vCPU makes it,
	 * and only open and close change the table: lookups share the lock. */
	mutable uml::memory::WordSharedMutex table_mutex_;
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
	/* Queued for the kernel, under events_mutex_. */
	std::deque<struct darwin_uml_hsock_inbound> inbound_;
	/* Between start() and stop(): inbound sockets enter. */
	std::atomic<bool> accepting_{};
	std::thread worker_;
	bool started_{};
};

} // namespace uml::network
