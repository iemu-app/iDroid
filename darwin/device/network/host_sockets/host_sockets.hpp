// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "uml_darwin_network.h"
#include "platform/descriptor.hpp"

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <mutex>
#include <thread>
#include <unordered_map>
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
	/* A guest bind to 0.0.0.0 or :: binds the host's loopback unless this
	 * is set, so a guest service is reachable from this device and not
	 * from its network. */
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
		std::atomic<bool> wildcard{};
		std::atomic<bool> listening{};
	};

	[[nodiscard]] std::shared_ptr<Entry> find(int socket) const noexcept;
	int insert(std::shared_ptr<Entry> entry) noexcept;
	void run() noexcept;
	void post(int socket, std::uint32_t ready) noexcept;

	HostSocketPolicy policy_;
	mutable std::mutex table_mutex_;
	std::unordered_map<int, std::shared_ptr<Entry>> table_;
	int next_identifier_{1};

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
