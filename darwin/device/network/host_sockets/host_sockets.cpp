// SPDX-License-Identifier: GPL-2.0-or-later
#include "host_sockets.hpp"

#include "translation.hpp"

#include "dns_resolver.hpp"

#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <sys/event.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstring>
#include <shared_mutex>
#include <span>
#include <utility>

namespace uml::network {
namespace {

using namespace host_sockets;

/* The stop request's EVFILT_USER identifier. */
constexpr uintptr_t stop_event = 0;

/* What an ICMP socket keeps for a guest that does not read it. */
constexpr std::size_t icmp_reply_limit = 256;
constexpr std::size_t icmp_error_limit = 64;
constexpr std::size_t icmp_datagram_limit = 65536;
/* The port a UDP route check to port 0 connects to instead (discard). */
constexpr std::uint16_t route_check_port = 9;
constexpr std::uint16_t dns_port = 53;
/* Room for any answer in a resolver socket pair: Darwin caps a Unix
 * datagram at the sender's send buffer, 2 KiB by default. */
constexpr int resolver_buffer = 256 * 1024;

[[nodiscard]] int failure() noexcept
{
	return -linux_errno_from_darwin(errno);
}

[[nodiscard]] int darwin_family(int family) noexcept
{
	if (family == DARWIN_UML_HSOCK_INET)
		return AF_INET;
	if (family == DARWIN_UML_HSOCK_INET6)
		return AF_INET6;
	return -1;
}

[[nodiscard]] int darwin_type(int type) noexcept
{
	if (type == DARWIN_UML_HSOCK_STREAM)
		return SOCK_STREAM;
	if (type == DARWIN_UML_HSOCK_DGRAM)
		return SOCK_DGRAM;
	return -1;
}

[[nodiscard]] bool configure(int descriptor) noexcept
{
	return uml::platform::configureDescriptor(descriptor,
		{.closeOnExec = true, .nonblocking = true, .noSigpipe = true});
}

/* The options a guest may set on a socket, which one that takes its place (a
 * listener narrowed to loopback, a socket the host took back) carries on and
 * a listener's connections inherit. One of the other family's level fails on
 * either side and carries nothing. */
constexpr std::array carried_options{
	DARWIN_UML_HSOCK_OPT_REUSEADDR, DARWIN_UML_HSOCK_OPT_REUSEPORT,
	DARWIN_UML_HSOCK_OPT_BROADCAST,
	DARWIN_UML_HSOCK_OPT_KEEPALIVE, DARWIN_UML_HSOCK_OPT_RCVBUF,
	DARWIN_UML_HSOCK_OPT_SNDBUF, DARWIN_UML_HSOCK_OPT_OOBINLINE,
	DARWIN_UML_HSOCK_OPT_TCP_NODELAY, DARWIN_UML_HSOCK_OPT_TCP_KEEPIDLE,
	DARWIN_UML_HSOCK_OPT_TCP_KEEPINTVL, DARWIN_UML_HSOCK_OPT_TCP_KEEPCNT,
	DARWIN_UML_HSOCK_OPT_IP_TOS, DARWIN_UML_HSOCK_OPT_IP_TTL,
	DARWIN_UML_HSOCK_OPT_IP_MULTICAST_TTL,
	DARWIN_UML_HSOCK_OPT_IP_MULTICAST_LOOP,
	DARWIN_UML_HSOCK_OPT_IPV6_TCLASS, DARWIN_UML_HSOCK_OPT_IPV6_UNICAST_HOPS,
	DARWIN_UML_HSOCK_OPT_IPV6_MULTICAST_HOPS,
	DARWIN_UML_HSOCK_OPT_IPV6_MULTICAST_LOOP};

void copy_options(int from, int to) noexcept
{
	for (const int option : carried_options) {
		const auto darwin = darwin_option(option);
		int value = 0;
		socklen_t size = sizeof(value);
		if (darwin && ::getsockopt(from, darwin->level, darwin->name,
					   &value, &size) == 0)
			(void)::setsockopt(to, darwin->level, darwin->name, &value,
					   sizeof(value));
	}
	linger setting{};
	socklen_t size = sizeof(setting);
	if (::getsockopt(from, SOL_SOCKET, SO_LINGER, &setting, &size) == 0)
		(void)::setsockopt(to, SOL_SOCKET, SO_LINGER, &setting,
				   sizeof(setting));
}

/* Puts a new socket with `descriptor`'s options in its place, unbound: dup2
 * closes the old one, which frees its port, and leaves the number naming the
 * new one; close-on-exec belongs to the number, so it is set again. */
[[nodiscard]] int replace_socket(int descriptor, int family, int type,
				 int protocol) noexcept
{
	const uml::platform::UniqueDescriptor replacement{
		::socket(family, type, protocol)};
	if (replacement.get() < 0 || !configure(replacement.get()))
		return failure();
	copy_options(descriptor, replacement.get());
	if (family == AF_INET6 && protocol == 0) {
		int v6only = 0;
		socklen_t size = sizeof(v6only);
		if (::getsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &v6only,
				 &size) == 0)
			(void)::setsockopt(replacement.get(), IPPROTO_IPV6,
					   IPV6_V6ONLY, &v6only, sizeof(v6only));
	}
	if (::dup2(replacement.get(), descriptor) < 0)
		return failure();
	(void)::fcntl(descriptor, F_SETFD, FD_CLOEXEC);
	return 0;
}

/* Whether nothing can come of `descriptor` any more. Darwin's poll says so of
 * a datagram socket or a listener only once the system has disconnected it. */
[[nodiscard]] bool hung_up(int descriptor) noexcept
{
	pollfd entry{.fd = descriptor, .events = POLLIN | POLLOUT, .revents = 0};
	return ::poll(&entry, 1, 0) > 0 && (entry.revents & POLLHUP) != 0;
}

/* Writes the host's loopback address of `family` at `port` (network byte
 * order) to `storage` and returns its length. */
socklen_t loopback(int family, std::uint16_t port,
		   sockaddr_storage &storage) noexcept
{
	if (family == AF_INET6) {
		auto &address = reinterpret_cast<sockaddr_in6 &>(storage);
		address.sin6_len = sizeof(address);
		address.sin6_family = AF_INET6;
		address.sin6_port = port;
		address.sin6_addr = in6addr_loopback;
		return sizeof(address);
	}
	auto &address = reinterpret_cast<sockaddr_in &>(storage);
	address.sin_len = sizeof(address);
	address.sin_family = AF_INET;
	address.sin_port = port;
	address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	return sizeof(address);
}

/* Binds `descriptor` to the host's loopback address of `family` at `port`
 * (network byte order; 0 picks one) and listens. */
[[nodiscard]] int listen_on_loopback(int descriptor, int family,
				     std::uint16_t port, int backlog) noexcept
{
	sockaddr_storage storage{};
	const auto length = loopback(family, port, storage);
	if (::bind(descriptor, reinterpret_cast<const sockaddr *>(&storage),
		   length) != 0 ||
	    ::listen(descriptor, backlog) != 0)
		return failure();
	return 0;
}

/* The port a Darwin socket is bound to, network byte order. */
[[nodiscard]] int bound_port(int descriptor, std::uint16_t &port) noexcept
{
	sockaddr_storage storage{};
	socklen_t length = sizeof(storage);
	if (::getsockname(descriptor, reinterpret_cast<sockaddr *>(&storage),
			  &length) != 0)
		return failure();
	port = storage.ss_family == AF_INET6 ?
		reinterpret_cast<const sockaddr_in6 &>(storage).sin6_port :
		reinterpret_cast<const sockaddr_in &>(storage).sin_port;
	return 0;
}

/* Whether an IPv6 socket serves IPv4 as well. */
[[nodiscard]] bool serves_both(int descriptor, int family) noexcept
{
	int v6only = 1;
	socklen_t size = sizeof(v6only);
	return family == AF_INET6 &&
		::getsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &v6only,
			     &size) == 0 &&
		v6only == 0;
}

/* How often a port that Darwin picked is given back for another one. */
constexpr int port_attempts = 32;

/* Whether another program holds `port` on the loopback address of `family`.
 * With SO_REUSEADDR a wildcard socket at the port, such as the one that asks,
 * is no obstacle, and only one bound to the very address is. */
[[nodiscard]] bool taken_on_loopback(int family, std::uint16_t port) noexcept
{
	const uml::platform::UniqueDescriptor probe{
		::socket(family, SOCK_STREAM, 0)};
	const int on = 1;
	if (probe.get() < 0 ||
	    ::setsockopt(probe.get(), SOL_SOCKET, SO_REUSEADDR, &on,
			 sizeof(on)) != 0)
		return false;
	sockaddr_storage storage{};
	const auto length = loopback(family, port, storage);
	return ::bind(probe.get(), reinterpret_cast<const sockaddr *>(&storage),
		      length) != 0 &&
		errno == EADDRINUSE;
}

/* An IPv4 address as an IPv6 socket of the guest's sees it: IPv4-mapped. */
[[nodiscard]] darwin_uml_hsock_address mapped(
	const darwin_uml_hsock_address &address) noexcept
{
	if (address.family != DARWIN_UML_HSOCK_INET)
		return address;
	darwin_uml_hsock_address result{};
	result.family = DARWIN_UML_HSOCK_INET6;
	result.port = address.port;
	result.address[10] = 0xff;
	result.address[11] = 0xff;
	std::memcpy(result.address + 12, address.address, 4);
	return result;
}

[[nodiscard]] std::uint32_t readiness(int descriptor, int type,
				      bool listening) noexcept
{
	pollfd entry{.fd = descriptor, .events = POLLIN | POLLOUT | POLLPRI,
		     .revents = 0};
	if (::poll(&entry, 1, 0) < 0)
		return DARWIN_UML_HSOCK_ERROR;
	std::uint32_t ready = 0;
	if ((entry.revents & (POLLIN | POLLPRI)) != 0)
		ready |= DARWIN_UML_HSOCK_READABLE;
	if ((entry.revents & POLLOUT) != 0)
		ready |= DARWIN_UML_HSOCK_WRITABLE;
	if ((entry.revents & POLLERR) != 0)
		ready |= DARWIN_UML_HSOCK_ERROR;
	if ((entry.revents & POLLHUP) != 0)
		ready |= DARWIN_UML_HSOCK_HANGUP | DARWIN_UML_HSOCK_READ_HANGUP;
	/* Darwin's poll has no POLLRDHUP: a readable stream whose next read
	 * would return end of file has had its peer shut down. */
	if (type == SOCK_STREAM && !listening &&
	    (ready & DARWIN_UML_HSOCK_READABLE) != 0 &&
	    (ready & DARWIN_UML_HSOCK_HANGUP) == 0) {
		char byte;
		if (::recv(descriptor, &byte, 1, MSG_PEEK | MSG_DONTWAIT) == 0)
			ready |= DARWIN_UML_HSOCK_READ_HANGUP;
	}
	return ready;
}

} // namespace

namespace {

std::mutex active_mutex;
std::shared_ptr<HostSockets> active_sockets;

} // namespace

HostSockets::HostSockets(HostSocketPolicy policy) noexcept : policy_{policy} {}

std::shared_ptr<HostSockets> HostSockets::active() noexcept
{
	const std::lock_guard lock{active_mutex};
	return active_sockets;
}

void HostSockets::publish(std::shared_ptr<HostSockets> sockets) noexcept
{
	const std::lock_guard lock{active_mutex};
	active_sockets = std::move(sockets);
}

HostSockets::~HostSockets() { stop(); }

int HostSockets::start()
{
	if (started_)
		return 0;
	uml::platform::UniqueDescriptor queue{::kqueue()};
	if (queue.get() < 0)
		return failure();
	std::array<int, 2> pipe_ends{-1, -1};
	if (::pipe(pipe_ends.data()) != 0)
		return failure();
	uml::platform::UniqueDescriptor read_end{pipe_ends[0]};
	uml::platform::UniqueDescriptor write_end{pipe_ends[1]};
	if (!uml::platform::configureDescriptor(read_end.get(),
			{.closeOnExec = true, .nonblocking = true}) ||
	    !uml::platform::configureDescriptor(write_end.get(),
			{.closeOnExec = true, .nonblocking = true, .noSigpipe = true}))
		return failure();
	struct kevent stop{};
	EV_SET(&stop, stop_event, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, nullptr);
	if (::kevent(queue.get(), &stop, 1, nullptr, 0, nullptr) != 0)
		return failure();
	if (policy_.name_server != std::array<std::uint8_t, 4>{}) {
		try {
			resolver_ = std::make_unique<HostResolver>();
		} catch (...) {
			return -linux_errno::enomem;
		}
		if (const int error = resolver_->start({}); error != 0) {
			resolver_.reset();
			return -linux_errno_from_darwin(-error);
		}
	}
	queue_ = std::move(queue);
	notify_read_ = std::move(read_end);
	notify_write_ = std::move(write_end);
	worker_ = std::thread{[this] { run(); }};
	started_ = true;
	accepting_ = true;
	return 0;
}

void HostSockets::stop() noexcept
{
	accepting_ = false;
	if (started_) {
		struct kevent stop{};
		EV_SET(&stop, stop_event, EVFILT_USER, 0, NOTE_TRIGGER, 0, nullptr);
		(void)::kevent(queue_.get(), &stop, 1, nullptr, 0, nullptr);
		if (worker_.joinable())
			worker_.join();
		started_ = false;
	}
	if (resolver_) {
		resolver_->stop();
		resolver_.reset();
	}
	{
		const std::lock_guard lock{table_mutex_};
		table_.clear();
	}
	{
		const std::lock_guard lock{events_mutex_};
		pending_.clear();
		pending_index_.clear();
		inbound_.clear();
		notified_ = false;
	}
	queue_.reset();
	notify_read_.reset();
	notify_write_.reset();
}

int HostSockets::irq_fd() const noexcept
{
	return notify_read_.get() >= 0 ? notify_read_.get() :
		-linux_errno::enosys;
}

void HostSockets::run() noexcept
{
	(void)::pthread_setname_np("uml-host-sockets");
	std::array<struct kevent, 64> fired{};
	for (;;) {
		const int count = ::kevent(queue_.get(), nullptr, 0, fired.data(),
					   static_cast<int>(fired.size()), nullptr);
		if (count < 0) {
			if (errno == EINTR)
				continue;
			return;
		}
		for (int index = 0; index < count; ++index) {
			const auto &event = fired[static_cast<std::size_t>(index)];
			if (event.filter == EVFILT_USER)
				return;
			const auto socket = static_cast<int>(
				reinterpret_cast<intptr_t>(event.udata));
			std::uint32_t ready = 0;
			if (event.filter == EVFILT_READ) {
				ready |= DARWIN_UML_HSOCK_READABLE;
				if ((event.flags & EV_EOF) != 0)
					ready |= DARWIN_UML_HSOCK_READ_HANGUP;
			} else if (event.filter == EVFILT_WRITE) {
				ready |= DARWIN_UML_HSOCK_WRITABLE;
				if ((event.flags & EV_EOF) != 0)
					ready |= DARWIN_UML_HSOCK_HANGUP;
			}
			if ((event.flags & EV_EOF) != 0 && event.fflags != 0)
				ready |= DARWIN_UML_HSOCK_ERROR;
			if ((event.flags & EV_ERROR) != 0)
				ready |= DARWIN_UML_HSOCK_ERROR;
			post(socket, ready);
		}
	}
}

void HostSockets::post(int socket, std::uint32_t ready) noexcept
{
	bool notify = false;
	{
		const std::lock_guard lock{events_mutex_};
		try {
			if (const auto found = pending_index_.find(socket);
			    found != pending_index_.end()) {
				pending_[found->second].ready |= ready;
			} else {
				pending_index_.emplace(socket, pending_.size());
				pending_.push_back({.socket = socket, .ready = ready});
			}
		} catch (...) {
			/* Out of memory: the socket's waiter keeps its arm and
			 * is woken by its next poll. */
		}
		if (!notified_) {
			notified_ = true;
			notify = true;
		}
	}
	if (notify) {
		const char byte = 1;
		(void)::write(notify_write_.get(), &byte, 1);
	}
}

int HostSockets::events(darwin_uml_hsock_event *events,
			unsigned int capacity) noexcept
{
	if (events == nullptr && capacity != 0)
		return -linux_errno::efault;
	const std::lock_guard lock{events_mutex_};
	const std::size_t count =
		std::min<std::size_t>(capacity, pending_.size());
	std::copy_n(pending_.begin(), count, events);
	pending_.erase(pending_.begin(),
		       pending_.begin() + static_cast<std::ptrdiff_t>(count));
	pending_index_.clear();
	for (std::size_t index = 0; index < pending_.size(); ++index)
		pending_index_[pending_[index].socket] = index;
	if (pending_.empty() && notified_) {
		std::array<char, 64> drain{};
		while (::read(notify_read_.get(), drain.data(), drain.size()) > 0) {
		}
		notified_ = false;
	}
	return static_cast<int>(count);
}

int HostSockets::queue_inbound(uml::platform::UniqueDescriptor descriptor,
				int type, const darwin_uml_hsock_address &peer,
				std::uint16_t port) noexcept
{
	const int kind = darwin_type(type);
	const int domain = darwin_family(peer.family);
	if (kind < 0 || domain < 0 || descriptor.get() < 0)
		return -linux_errno::einval;
	if (!accepting_.load(std::memory_order_acquire))
		return -linux_errno::enodev;
	{
		const std::lock_guard lock{events_mutex_};
		if (inbound_.size() >= inbound_limit)
			return -linux_errno::enobufs;
	}
	if (!configure(descriptor.get()))
		return failure();
	std::shared_ptr<Entry> entry;
	try {
		entry = std::make_shared<Entry>();
	} catch (...) {
		return -linux_errno::enomem;
	}
	entry->descriptor = std::move(descriptor);
	entry->family = domain;
	entry->type = kind;
	entry->wildcard = false;
	/* Its traffic is the forward's peer's, never the resolver's. */
	entry->used = true;
	entry->unix_pair = kind == SOCK_DGRAM;
	const int socket = insert(std::move(entry));
	if (socket < 0)
		return socket;
	{
		const std::lock_guard lock{events_mutex_};
		try {
			inbound_.push_back({.socket = socket,
					    .type = static_cast<std::uint32_t>(type),
					    .peer = peer,
					    .port = port});
		} catch (...) {
			(void)close(socket);
			return -linux_errno::enomem;
		}
	}
	post(DARWIN_UML_HSOCK_INBOUND_QUEUE, DARWIN_UML_HSOCK_READABLE);
	return socket;
}

int HostSockets::take_inbound(struct darwin_uml_hsock_inbound *inbound,
			      unsigned int capacity) noexcept
{
	if (inbound == nullptr && capacity != 0)
		return -linux_errno::efault;
	const std::lock_guard lock{events_mutex_};
	const std::size_t count =
		std::min<std::size_t>(capacity, inbound_.size());
	std::copy_n(inbound_.begin(), count, inbound);
	inbound_.erase(inbound_.begin(),
		       inbound_.begin() + static_cast<std::ptrdiff_t>(count));
	return static_cast<int>(count);
}

std::shared_ptr<HostSockets::Entry> HostSockets::find(int socket) const noexcept
{
	const std::shared_lock lock{table_mutex_};
	const auto found = table_.find(socket);
	return found == table_.end() ? nullptr : found->second;
}

int HostSockets::insert(std::shared_ptr<Entry> entry) noexcept
{
	const std::lock_guard lock{table_mutex_};
	try {
		/* Identifiers are not reused soon, so a late event for a closed
		 * socket wakes nobody it could mislead. */
		for (int attempt = 0; attempt < 1024; ++attempt) {
			const int identifier = next_identifier_;
			next_identifier_ = next_identifier_ == INT32_MAX ?
				1 : next_identifier_ + 1;
			if (table_.contains(identifier))
				continue;
			table_.emplace(identifier, std::move(entry));
			return identifier;
		}
	} catch (...) {
		return -linux_errno::enomem;
	}
	return -linux_errno::emfile;
}

std::size_t HostSockets::open_sockets() const noexcept
{
	const std::shared_lock lock{table_mutex_};
	return table_.size();
}

int HostSockets::open(int family, int type) noexcept
{
	const int domain = darwin_family(family);
	const bool icmp = type == DARWIN_UML_HSOCK_ICMP;
	const int kind = icmp ? SOCK_DGRAM : darwin_type(type);
	if (domain < 0)
		return -linux_errno::eafnosupport;
	if (kind < 0)
		return -linux_errno::eprotonosupport;
	const int protocol = !icmp ? 0 :
		domain == AF_INET6 ? IPPROTO_ICMPV6 : IPPROTO_ICMP;
	uml::platform::UniqueDescriptor descriptor{
		::socket(domain, kind, protocol)};
	if (descriptor.get() < 0 || !configure(descriptor.get()))
		return failure();
	if (domain == AF_INET6 && !icmp) {
		/* Linux's default (bindv6only 0): an IPv6 socket also serves
		 * IPv4 through mapped addresses. */
		const int off = 0;
		(void)::setsockopt(descriptor.get(), IPPROTO_IPV6, IPV6_V6ONLY,
				   &off, sizeof(off));
	}
	std::shared_ptr<Entry> entry;
	try {
		entry = std::make_shared<Entry>();
	} catch (...) {
		return -linux_errno::enomem;
	}
	entry->descriptor = std::move(descriptor);
	entry->family = domain;
	entry->type = kind;
	entry->icmp = icmp;
	if (icmp) {
		const int identifier = allocate_identifier(0);
		if (identifier < 0)
			return identifier;
		entry->identifier = static_cast<std::uint16_t>(identifier);
		try {
			entry->scratch.resize(icmp_datagram_limit);
		} catch (...) {
			release_identifier(entry->identifier);
			return -linux_errno::enomem;
		}
	}
	const std::uint16_t identifier = entry->identifier;
	const int inserted = insert(std::move(entry));
	if (inserted < 0 && icmp)
		release_identifier(identifier);
	return inserted;
}

int HostSockets::allocate_identifier(std::uint16_t requested) noexcept
{
	const std::lock_guard lock{table_mutex_};
	try {
		if (requested != 0) {
			if (!echo_identifiers_.insert(requested).second)
				return -linux_errno::eaddrinuse;
			return requested;
		}
		if (next_echo_identifier_ == 0)
			next_echo_identifier_ = static_cast<std::uint16_t>(
				(static_cast<std::uint32_t>(::getpid()) * 2654435761U) >> 16);
		for (unsigned attempt = 0; attempt < 65536U; ++attempt) {
			const std::uint16_t candidate = htons(next_echo_identifier_++);
			if (candidate != 0 && echo_identifiers_.insert(candidate).second)
				return candidate;
		}
	} catch (...) {
		return -linux_errno::enomem;
	}
	return -linux_errno::eaddrinuse;
}

void HostSockets::release_identifier(std::uint16_t identifier) noexcept
{
	const std::lock_guard lock{table_mutex_};
	echo_identifiers_.erase(identifier);
}

int HostSockets::close(int socket) noexcept
{
	std::shared_ptr<Entry> entry;
	{
		const std::lock_guard lock{table_mutex_};
		const auto found = table_.find(socket);
		if (found == table_.end())
			return -linux_errno::ebadf;
		entry = std::move(found->second);
		table_.erase(found);
	}
	if (entry->icmp)
		release_identifier(entry->identifier);
	/* The descriptor closes when the last caller using it lets go. */
	return 0;
}

int HostSockets::bind(int socket, const darwin_uml_hsock_address &address) noexcept
{
	const auto entry = find(socket);
	if (!entry)
		return -linux_errno::ebadf;
	const std::lock_guard named{entry->name_mutex};
	darwin_uml_hsock_address local = address;
	if (entry->icmp) {
		/* An ICMP socket's port is its echo identifier. */
		if (address.port != 0 && address.port != entry->identifier) {
			const int identifier = allocate_identifier(address.port);
			if (identifier < 0)
				return identifier;
			release_identifier(entry->identifier);
			entry->identifier = static_cast<std::uint16_t>(identifier);
		}
		local.port = 0;
	}
	sockaddr_storage storage{};
	socklen_t length = 0;
	if (!darwin_address(local, storage, length))
		return -linux_errno::eafnosupport;
	if (::bind(entry->descriptor.get(),
		   reinterpret_cast<const sockaddr *>(&storage), length) != 0)
		return failure();
	entry->bound = local;
	entry->wildcard = is_wildcard(address);
	if (entry->type == SOCK_STREAM && entry->wildcard && address.port == 0 &&
	    !policy_.wildcard_binds_reach_network)
		return settle_port(*entry, storage, length);
	return 0;
}

/* Darwin picks a port that is free at the wildcard address, which another
 * program may hold on loopback all the same (a server on 127.0.0.1 is none
 * of an IPv6 socket's conflicts). A listener is narrowed to the loopback
 * addresses, so such a port is given back for another one, before the guest
 * has seen it. */
int HostSockets::settle_port(Entry &entry, const sockaddr_storage &storage,
			     socklen_t length) noexcept
{
	const int descriptor = entry.descriptor.get();
	for (int attempt = 1; attempt < port_attempts; ++attempt) {
		std::uint16_t port = 0;
		if (const int error = bound_port(descriptor, port); error != 0)
			return error;
		if (!taken_on_loopback(entry.family, port) &&
		    (!serves_both(descriptor, entry.family) ||
		     !taken_on_loopback(AF_INET, port)))
			return 0;
		if (const int error = replace_socket(descriptor, entry.family,
						     SOCK_STREAM, 0);
		    error != 0)
			return error;
		if (::bind(descriptor, reinterpret_cast<const sockaddr *>(&storage),
			   length) != 0)
			return failure();
	}
	return 0;
}

int HostSockets::connect(int socket,
			 const darwin_uml_hsock_address &address) noexcept
{
	const auto entry = find(socket);
	if (!entry)
		return -linux_errno::ebadf;
	if (!entry->icmp && addresses_name_server(address)) {
		if (ntohs(address.port) == dns_port)
			return attach_resolver(*entry, address);
		/* The name server serves DNS alone. */
		if (entry->type == SOCK_STREAM)
			return -linux_errno::econnrefused;
	}
	if (entry->resolver.load(std::memory_order_acquire))
		return -linux_errno::eisconn;
	darwin_uml_hsock_address peer = address;
	/* Linux connects UDP to port 0 as a route check, which Darwin refuses:
	 * the host connects to a stand-in port, which picks the same route and
	 * source and sends nothing. */
	const bool route_check = entry->type == SOCK_DGRAM && !entry->icmp &&
		address.port == 0;
	if (route_check)
		peer.port = htons(route_check_port);
	if (entry->icmp)
		peer.port = 0;
	sockaddr_storage storage{};
	socklen_t length = 0;
	if (!darwin_address(peer, storage, length))
		return -linux_errno::eafnosupport;
	const std::lock_guard named{entry->name_mutex};
	entry->used = true;
	if (::connect(entry->descriptor.get(),
		      reinterpret_cast<const sockaddr *>(&storage), length) != 0)
		return failure();
	entry->peer = peer;
	entry->connect_owed = false;
	entry->peer_port_zero = route_check;
	if (entry->icmp) {
		const std::lock_guard lock{entry->icmp_mutex};
		entry->connected = true;
	}
	return 0;
}

int HostSockets::listen(int socket, int backlog) noexcept
{
	const auto entry = find(socket);
	if (!entry)
		return -linux_errno::ebadf;
	if (entry->type != SOCK_STREAM)
		return -linux_errno::eopnotsupp;
	if (entry->resolver.load(std::memory_order_acquire))
		return -linux_errno::einval;
	const std::lock_guard named{entry->name_mutex};
	entry->used = true;
	if (entry->wildcard && !policy_.wildcard_binds_reach_network &&
	    !entry->listening) {
		if (const int error = narrow(*entry, backlog); error != 0)
			return error;
	} else {
		/* Listening again only changes the backlog, of both sockets. */
		if (::listen(entry->descriptor.get(), backlog) != 0)
			return failure();
		if (entry->narrowed.load(std::memory_order_acquire) &&
		    entry->loopback4.get() >= 0)
			(void)::listen(entry->loopback4.get(), backlog);
	}
	entry->backlog = backlog;
	entry->ended = false;
	entry->listening = true;
	return 0;
}

/* Darwin enforces a listener's loopback address at the handshake, which it
 * does not do for the interface IP_BOUND_IF names: an IPv4 connection from
 * the network reaches a socket bound to lo0 that way, and IPV6_BOUND_IF lets
 * an IPv6 socket take such connections as IPv4-mapped. So the wildcard host
 * socket is replaced, under the same descriptor number, by one listening on
 * 127.0.0.1 or ::1, and one that also serves IPv4 gains a companion on
 * 127.0.0.1 at the same port. A connection from the network is refused, as
 * on Linux. */
int HostSockets::narrow(Entry &entry, int backlog) noexcept
{
	const int descriptor = entry.descriptor.get();
	std::uint16_t port = 0;
	if (const int error = bound_port(descriptor, port); error != 0)
		return error;
	const bool both = serves_both(descriptor, entry.family);
	for (int attempt = 1;; ++attempt) {
		if (const int error = replace_socket(descriptor, entry.family,
						     SOCK_STREAM, 0);
		    error != 0)
			return error;
		const int on = 1;
		if (entry.family == AF_INET6 &&
		    ::setsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &on,
				 sizeof(on)) != 0)
			return failure();
		if (const int error = listen_on_loopback(
			    descriptor, entry.family, port, backlog);
		    error != 0)
			return error;
		if (!both)
			break;
		std::uint16_t shared = 0;
		if (const int error = bound_port(descriptor, shared); error != 0)
			return error;
		uml::platform::UniqueDescriptor companion{
			::socket(AF_INET, SOCK_STREAM, 0)};
		if (companion.get() < 0 || !configure(companion.get()))
			return failure();
		copy_options(descriptor, companion.get());
		const int error = listen_on_loopback(companion.get(), AF_INET,
						     shared, backlog);
		if (error == 0) {
			entry.loopback4 = std::move(companion);
			break;
		}
		/* A port the guest did not bind is any that both can have. */
		if (port != 0 || error != -linux_errno::eaddrinuse ||
		    attempt == port_attempts)
			return error;
	}
	entry.narrowed.store(true, std::memory_order_release);
	return 0;
}

bool HostSockets::connect_again(Entry &entry) noexcept
{
	sockaddr_storage storage{};
	socklen_t length = 0;
	const bool connected = darwin_address(entry.peer, storage, length) &&
		::connect(entry.descriptor.get(),
			  reinterpret_cast<const sockaddr *>(&storage),
			  length) == 0;
	entry.connect_owed = !connected;
	return connected;
}

bool HostSockets::listen_again(Entry &entry, std::uint16_t port,
			       int companion) noexcept
{
	const int descriptor = entry.descriptor.get();
	if (entry.narrowed.load(std::memory_order_acquire))
		return listen_on_loopback(descriptor, entry.family, port,
					  entry.backlog) == 0 &&
			(companion < 0 ||
			 (replace_socket(companion, AF_INET, SOCK_STREAM, 0) == 0 &&
			  listen_on_loopback(companion, AF_INET, port,
					     entry.backlog) == 0));
	darwin_uml_hsock_address local = entry.bound;
	if (local.family == 0)
		local.family = entry.family == AF_INET6 ? DARWIN_UML_HSOCK_INET6 :
							  DARWIN_UML_HSOCK_INET;
	local.port = port;
	sockaddr_storage storage{};
	socklen_t length = 0;
	return darwin_address(local, storage, length) &&
		::bind(descriptor, reinterpret_cast<const sockaddr *>(&storage),
		       length) == 0 &&
		::listen(descriptor, entry.backlog) == 0;
}

bool HostSockets::renew(Entry &entry) noexcept
{
	/* The system leaves a Unix pair alone. */
	if (entry.unix_pair || entry.resolver.load(std::memory_order_acquire))
		return false;
	const std::lock_guard named{entry.name_mutex};
	const int descriptor = entry.descriptor.get();
	const bool narrowed = entry.narrowed.load(std::memory_order_acquire);
	if (!hung_up(descriptor))
		return false;
	if (entry.type == SOCK_STREAM && !entry.listening && entry.used) {
		/* A connection both sides have closed hangs up too, and still
		 * has its end of file to read. */
		char byte;
		if (::recv(descriptor, &byte, 1, MSG_PEEK | MSG_DONTWAIT) < 0 &&
		    errno == ENOTCONN)
			entry.reset = true;
		return true;
	}
	/* The port is still the socket's, the address no longer. */
	std::uint16_t port = 0;
	(void)bound_port(descriptor, port);
	const int protocol = !entry.icmp ? 0 :
		entry.family == AF_INET6 ? IPPROTO_ICMPV6 : IPPROTO_ICMP;
	if (replace_socket(descriptor, entry.family, entry.type, protocol) != 0)
		return true;
	if (entry.listening) {
		const int companion = narrowed ? entry.loopback4.get() : -1;
		if (listen_again(entry, port, companion))
			return true;
		/* Neither half goes on without the other, and what is left is a
		 * socket the guest may listen on anew, of both families if it
		 * was. */
		(void)replace_socket(descriptor, entry.family, SOCK_STREAM, 0);
		if (companion >= 0) {
			const int off = 0;
			(void)replace_socket(companion, AF_INET, SOCK_STREAM, 0);
			(void)::setsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY,
					   &off, sizeof(off));
		}
		entry.bound = {};
		entry.ended = true;
		entry.listening = false;
		entry.wildcard = true;
		entry.narrowed = false;
		return true;
	}
	darwin_uml_hsock_address local = entry.bound;
	if (local.family == 0)
		local.family = entry.family == AF_INET6 ? DARWIN_UML_HSOCK_INET6 :
							  DARWIN_UML_HSOCK_INET;
	if (!entry.icmp)
		local.port = port;
	sockaddr_storage storage{};
	socklen_t length = 0;
	if ((entry.bound.family != 0 || local.port != 0) &&
	    (!darwin_address(local, storage, length) ||
	     ::bind(descriptor, reinterpret_cast<const sockaddr *>(&storage),
		    length) != 0) &&
	    entry.bound.family != 0) {
		/* A port the guest did not ask for may be another now. */
		entry.bound = {};
		entry.peer = {};
		entry.shut = {};
		entry.aborted = true;
		return true;
	}
	if (entry.peer.family != 0)
		(void)connect_again(entry);
	if (entry.shut[0] || entry.shut[1])
		(void)::shutdown(descriptor, !entry.shut[1] ? SHUT_RD :
				 entry.shut[0] ? SHUT_RDWR : SHUT_WR);
	return true;
}

void HostSockets::renew() noexcept
{
	std::vector<std::pair<int, std::shared_ptr<Entry>>> entries;
	{
		const std::shared_lock lock{table_mutex_};
		try {
			entries.assign(table_.begin(), table_.end());
		} catch (...) {
			return;
		}
	}
	for (const auto &[socket, entry] : entries)
		if (renew(*entry))
			post(socket, DARWIN_UML_HSOCK_READABLE |
				     DARWIN_UML_HSOCK_WRITABLE);
}

int HostSockets::accept(int socket, darwin_uml_hsock_address *peer) noexcept
{
	const auto entry = find(socket);
	if (!entry)
		return -linux_errno::ebadf;
	sockaddr_storage storage{};
	socklen_t length = sizeof(storage);
	int taken = ::accept(entry->descriptor.get(),
			     reinterpret_cast<sockaddr *>(&storage), &length);
	bool through_ipv4 = false;
	if (taken < 0 && errno == EAGAIN &&
	    entry->narrowed.load(std::memory_order_acquire) &&
	    entry->loopback4.get() >= 0) {
		length = sizeof(storage);
		taken = ::accept(entry->loopback4.get(),
				 reinterpret_cast<sockaddr *>(&storage), &length);
		through_ipv4 = taken >= 0;
	}
	if (taken < 0)
		return failure();
	uml::platform::UniqueDescriptor accepted{taken};
	if (!configure(accepted.get()))
		return failure();
	std::shared_ptr<Entry> connection;
	try {
		connection = std::make_shared<Entry>();
	} catch (...) {
		return -linux_errno::enomem;
	}
	connection->descriptor = std::move(accepted);
	connection->family = through_ipv4 ? AF_INET : entry->family;
	connection->type = entry->type;
	connection->mapped = through_ipv4;
	connection->used = true;
	if (peer != nullptr) {
		*peer = neutral_address(reinterpret_cast<const sockaddr *>(&storage),
					length);
		if (through_ipv4)
			*peer = mapped(*peer);
	}
	return insert(std::move(connection));
}

long HostSockets::send(int socket, const void *buffer, std::size_t length,
		       unsigned int flags,
		       const darwin_uml_hsock_address *to) noexcept
{
	const auto entry = find(socket);
	if (!entry)
		return -linux_errno::ebadf;
	const auto darwin_flags = darwin_message_flags(flags);
	if (!darwin_flags)
		return -linux_errno::eopnotsupp;
	const bool to_name_server = to != nullptr && to->family != 0 &&
		!entry->icmp && entry->type == SOCK_DGRAM &&
		addresses_name_server(*to) && ntohs(to->port) == dns_port;
	if (to_name_server && !entry->resolver.load(std::memory_order_acquire)) {
		if (const int error = attach_resolver(*entry, *to); error != 0)
			return error;
	}
	if (entry->resolver.load(std::memory_order_acquire)) {
		if (entry->type == SOCK_DGRAM) {
			if (to != nullptr && to->family != 0 && !to_name_server)
				return -linux_errno::enetunreach;
			return resolve(*entry, socket, buffer, length);
		}
		/* A stream: the pair carries the guest's DNS over TCP. */
		const ssize_t sent = ::send(entry->descriptor.get(), buffer,
					    length, *darwin_flags);
		return sent < 0 ? failure() : static_cast<long>(sent);
	}
	entry->used = true;
	if (entry->aborted.exchange(false))
		return -linux_errno::econnaborted;
	if (entry->connect_owed) {
		const std::lock_guard named{entry->name_mutex};
		if (entry->connect_owed && !connect_again(*entry))
			return failure();
	}
	sockaddr_storage storage{};
	socklen_t address_length = 0;
	/* A connected stream ignores an address, as Linux's does, and one
	 * carried by a mapped connection is of the other family. */
	const bool addressed = to != nullptr && to->family != 0 &&
		!entry->mapped;
	if (addressed && !darwin_address(*to, storage, address_length))
		return -linux_errno::eafnosupport;
	/* What Linux sends to port 0 reaches no one. */
	if (!addressed && entry->peer_port_zero)
		return static_cast<long>(length);
	if (entry->icmp) {
		/* As a Linux ping socket: an echo request, which carries the
		 * socket's identifier and, over IPv4, the host's checksum
		 * (Darwin computes ICMPv6's itself). */
		const auto *bytes = static_cast<const std::uint8_t *>(buffer);
		const std::uint8_t request = entry->family == AF_INET6 ? 128 : 8;
		if (length < 8 || length > icmp_datagram_limit ||
		    bytes[0] != request || bytes[1] != 0)
			return -linux_errno::einval;
		std::vector<std::uint8_t> message;
		try {
			message.assign(bytes, bytes + length);
		} catch (...) {
			return -linux_errno::enomem;
		}
		std::memcpy(message.data() + 4, &entry->identifier, 2);
		message[2] = 0;
		message[3] = 0;
		if (entry->family == AF_INET) {
			const std::uint16_t checksum = internet_checksum(message);
			std::memcpy(message.data() + 2, &checksum, 2);
		}
		if (addressed) {
			auto *port = entry->family == AF_INET6 ?
				&reinterpret_cast<sockaddr_in6 *>(&storage)->sin6_port :
				&reinterpret_cast<sockaddr_in *>(&storage)->sin_port;
			*port = 0;
		}
		const ssize_t sent = ::sendto(entry->descriptor.get(),
			message.data(), message.size(), *darwin_flags,
			addressed ? reinterpret_cast<const sockaddr *>(&storage) :
				    nullptr,
			address_length);
		return sent < 0 ? failure() : static_cast<long>(sent);
	}
	const ssize_t sent = ::sendto(entry->descriptor.get(), buffer, length,
		*darwin_flags,
		address_length == 0 ? nullptr :
			reinterpret_cast<const sockaddr *>(&storage),
		address_length);
	return sent < 0 ? failure() : static_cast<long>(sent);
}

long HostSockets::receive(int socket, void *buffer, std::size_t capacity,
			  unsigned int flags, darwin_uml_hsock_address *from,
			  unsigned int *flags_out,
			  unsigned long *length_out) noexcept
{
	const auto entry = find(socket);
	if (!entry)
		return -linux_errno::ebadf;
	const auto darwin_flags = darwin_message_flags(flags);
	if (!darwin_flags)
		return -linux_errno::eopnotsupp;
	if (entry->icmp) {
		const std::lock_guard lock{entry->icmp_mutex};
		collect_icmp(*entry);
		if (entry->replies.empty()) {
			const int error = std::exchange(entry->pending_error, 0);
			return error != 0 ? -error : -linux_errno::eagain;
		}
		const auto &reply = entry->replies.front();
		const std::size_t size = reply.message.size();
		const std::size_t taken = std::min(capacity, size);
		std::copy_n(reply.message.data(), taken,
			    static_cast<std::uint8_t *>(buffer));
		if (from != nullptr)
			*from = reply.from;
		if (flags_out != nullptr)
			*flags_out = taken < size ? DARWIN_UML_HSOCK_MSG_TRUNCATED : 0;
		if (length_out != nullptr)
			*length_out = size;
		if ((flags & DARWIN_UML_HSOCK_MSG_PEEK) == 0)
			entry->replies.pop_front();
		return static_cast<long>(taken);
	}
	if (entry->aborted.exchange(false))
		return -linux_errno::econnaborted;
	const bool resolver = entry->resolver.load(std::memory_order_acquire);
	unsigned long whole = 0;
	if (entry->type == SOCK_DGRAM && !resolver) {
		/* SO_NREAD is the first datagram's length. */
		int next = 0;
		socklen_t size = sizeof(next);
		if (::getsockopt(entry->descriptor.get(), SOL_SOCKET, SO_NREAD,
				 &next, &size) == 0 && next > 0)
			whole = static_cast<unsigned long>(next);
	}
	sockaddr_storage storage{};
	iovec vector{.iov_base = buffer, .iov_len = capacity};
	msghdr message{};
	message.msg_name = &storage;
	message.msg_namelen = sizeof(storage);
	message.msg_iov = &vector;
	message.msg_iovlen = 1;
	const ssize_t received = ::recvmsg(entry->descriptor.get(), &message,
					   *darwin_flags);
	if (received < 0)
		return entry->reset && errno == ENOTCONN ?
			-linux_errno::econnreset : failure();
	if (from != nullptr && resolver) {
		*from = entry->resolver_peer;
	} else if (from != nullptr) {
		*from = neutral_address(reinterpret_cast<const sockaddr *>(&storage),
					message.msg_namelen);
		if (entry->mapped)
			*from = mapped(*from);
	}
	if (flags_out != nullptr)
		*flags_out = (message.msg_flags & MSG_TRUNC) != 0 ?
			DARWIN_UML_HSOCK_MSG_TRUNCATED : 0;
	if (length_out != nullptr)
		*length_out = std::max(whole, static_cast<unsigned long>(received));
	return static_cast<long>(received);
}

int HostSockets::shutdown(int socket, int how) noexcept
{
	const auto entry = find(socket);
	if (!entry)
		return -linux_errno::ebadf;
	if (how < 0 || how > 2)
		return -linux_errno::einval;
	const std::lock_guard named{entry->name_mutex};
	if (::shutdown(entry->descriptor.get(), how) != 0)
		return failure();
	entry->shut[0] = entry->shut[0] || how != SHUT_WR;
	entry->shut[1] = entry->shut[1] || how != SHUT_RD;
	if (entry->narrowed.load(std::memory_order_acquire) &&
	    entry->loopback4.get() >= 0)
		(void)::shutdown(entry->loopback4.get(), how);
	return 0;
}

int HostSockets::name(int socket, bool peer,
		      darwin_uml_hsock_address &address) noexcept
{
	const auto entry = find(socket);
	if (!entry)
		return -linux_errno::ebadf;
	if (entry->resolver.load(std::memory_order_acquire)) {
		/* The pair has no Internet name: the peer is the name server,
		 * and the socket a wildcard address with a port of its own. */
		if (peer) {
			address = entry->resolver_peer;
		} else {
			address = {};
			address.family = entry->resolver_peer.family;
			address.port = htons(static_cast<std::uint16_t>(
				49152 + static_cast<unsigned int>(socket) % 16384));
		}
		return 0;
	}
	sockaddr_storage storage{};
	socklen_t length = sizeof(storage);
	const int result = peer ?
		::getpeername(entry->descriptor.get(),
			      reinterpret_cast<sockaddr *>(&storage), &length) :
		::getsockname(entry->descriptor.get(),
			      reinterpret_cast<sockaddr *>(&storage), &length);
	if (result != 0)
		return failure();
	address = neutral_address(reinterpret_cast<const sockaddr *>(&storage),
				  length);
	if (entry->mapped)
		address = mapped(address);
	/* The guest bound the wildcard, which the host's loopback stands for. */
	if (!peer && entry->narrowed.load(std::memory_order_acquire))
		std::memset(address.address, 0, sizeof(address.address));
	if (!peer && entry->icmp)
		address.port = entry->identifier;
	if (peer && (entry->peer_port_zero || entry->icmp))
		address.port = 0;
	return 0;
}

int HostSockets::set_option(int socket, int option, const void *value,
			    unsigned int length) noexcept
{
	const auto entry = find(socket);
	if (!entry)
		return -linux_errno::ebadf;
	if (value == nullptr)
		return -linux_errno::efault;
	if (option == DARWIN_UML_HSOCK_OPT_RECVERR) {
		if (length < sizeof(std::int32_t))
			return -linux_errno::einval;
		std::int32_t enabled = 0;
		std::memcpy(&enabled, value, sizeof(enabled));
		entry->receive_errors = enabled != 0;
		return 0;
	}
	const auto darwin = darwin_option(option);
	if (!darwin || option == DARWIN_UML_HSOCK_OPT_ERROR)
		return -linux_errno::enoprotoopt;
	/* A resolver's pair takes no Internet option, and needs none. */
	if (entry->resolver.load(std::memory_order_acquire))
		return 0;
	/* Linux keeps an IPv6 option of an IPv4-mapped connection, which its
	 * IPv4 packets do not use; the host's IPv4 socket has no such level. */
	if (entry->mapped && darwin->level == IPPROTO_IPV6)
		return 0;
	/* A narrowed listener's companion takes what the listener does, for
	 * the connections it accepts. */
	const int companion =
		entry->narrowed.load(std::memory_order_acquire) ?
			entry->loopback4.get() : -1;
	int result = 0;
	if (option == DARWIN_UML_HSOCK_OPT_LINGER) {
		if (length < sizeof(darwin_uml_hsock_linger))
			return -linux_errno::einval;
		darwin_uml_hsock_linger neutral{};
		std::memcpy(&neutral, value, sizeof(neutral));
		const linger setting{.l_onoff = neutral.enabled,
				     .l_linger = neutral.seconds};
		result = ::setsockopt(entry->descriptor.get(), darwin->level,
				      darwin->name, &setting, sizeof(setting));
		if (result == 0 && companion >= 0)
			(void)::setsockopt(companion, darwin->level, darwin->name,
					   &setting, sizeof(setting));
	} else {
		if (length < sizeof(std::int32_t))
			return -linux_errno::einval;
		std::int32_t integer = 0;
		std::memcpy(&integer, value, sizeof(integer));
		const int setting = integer;
		result = ::setsockopt(entry->descriptor.get(), darwin->level,
				      darwin->name, &setting, sizeof(setting));
		if (result == 0 && companion >= 0)
			(void)::setsockopt(companion, darwin->level, darwin->name,
					   &setting, sizeof(setting));
	}
	return result == 0 ? 0 : failure();
}

int HostSockets::get_option(int socket, int option, void *value,
			    unsigned int *length) noexcept
{
	const auto entry = find(socket);
	if (!entry)
		return -linux_errno::ebadf;
	if (value == nullptr || length == nullptr)
		return -linux_errno::efault;
	if (option == DARWIN_UML_HSOCK_OPT_RECVERR) {
		if (*length < sizeof(std::int32_t))
			return -linux_errno::einval;
		const std::int32_t enabled = entry->receive_errors ? 1 : 0;
		std::memcpy(value, &enabled, sizeof(enabled));
		*length = sizeof(enabled);
		return 0;
	}
	const auto darwin = darwin_option(option);
	if (!darwin)
		return -linux_errno::enoprotoopt;
	if (option == DARWIN_UML_HSOCK_OPT_LINGER) {
		if (*length < sizeof(darwin_uml_hsock_linger))
			return -linux_errno::einval;
		linger setting{};
		socklen_t size = sizeof(setting);
		if (::getsockopt(entry->descriptor.get(), darwin->level,
				 darwin->name, &setting, &size) != 0)
			return failure();
		const darwin_uml_hsock_linger neutral{
			.enabled = setting.l_onoff, .seconds = setting.l_linger};
		std::memcpy(value, &neutral, sizeof(neutral));
		*length = sizeof(neutral);
		return 0;
	}
	if (*length < sizeof(std::int32_t))
		return -linux_errno::einval;
	int setting = 0;
	socklen_t size = sizeof(setting);
	if (::getsockopt(entry->descriptor.get(), darwin->level, darwin->name,
			 &setting, &size) != 0) {
		/* A resolver's pair has no Internet level: as set, 0. */
		if (!entry->resolver.load(std::memory_order_acquire))
			return failure();
		setting = 0;
	}
	/* EBADF is Darwin's word for a socket it took back. */
	if (option == DARWIN_UML_HSOCK_OPT_ERROR && setting != 0)
		setting = setting == EBADF ? linux_errno::econnreset :
					     linux_errno_from_darwin(setting);
	const std::int32_t integer = setting;
	std::memcpy(value, &integer, sizeof(integer));
	*length = sizeof(integer);
	return 0;
}

int HostSockets::pending(int socket) noexcept
{
	const auto entry = find(socket);
	if (!entry)
		return -linux_errno::ebadf;
	if (entry->icmp) {
		const std::lock_guard lock{entry->icmp_mutex};
		collect_icmp(*entry);
		return entry->replies.empty() ? 0 :
			static_cast<int>(entry->replies.front().message.size());
	}
	int count = 0;
	socklen_t size = sizeof(count);
	if (::getsockopt(entry->descriptor.get(), SOL_SOCKET, SO_NREAD, &count,
			 &size) != 0)
		return failure();
	return std::max(count, 0);
}

int HostSockets::poll(int socket) noexcept
{
	const auto entry = find(socket);
	if (!entry)
		return -linux_errno::ebadf;
	std::uint32_t ready = readiness(entry->descriptor.get(), entry->type,
					entry->listening);
	if (entry->narrowed.load(std::memory_order_acquire) &&
	    entry->loopback4.get() >= 0)
		ready |= readiness(entry->loopback4.get(), entry->type, true);
	if (entry->icmp) {
		/* Darwin's readability counts every ICMP message the host gets. */
		ready &= ~(DARWIN_UML_HSOCK_READABLE | DARWIN_UML_HSOCK_ERROR);
		const std::lock_guard lock{entry->icmp_mutex};
		collect_icmp(*entry);
		if (!entry->replies.empty())
			ready |= DARWIN_UML_HSOCK_READABLE;
		if (!entry->errors.empty())
			ready |= DARWIN_UML_HSOCK_ERROR_QUEUED;
		if (entry->pending_error != 0)
			ready |= DARWIN_UML_HSOCK_ERROR;
	}
	/* The guest learns of a lost address by reading. */
	if (entry->aborted)
		ready |= DARWIN_UML_HSOCK_READABLE;
	if (entry->ended)
		ready = DARWIN_UML_HSOCK_READABLE | DARWIN_UML_HSOCK_READ_HANGUP |
			DARWIN_UML_HSOCK_HANGUP | DARWIN_UML_HSOCK_ERROR;
	return static_cast<int>(ready);
}

void HostSockets::collect_icmp(Entry &entry) noexcept
{
	if (entry.scratch.empty())
		return;
	while (entry.replies.size() < icmp_reply_limit) {
		sockaddr_storage storage{};
		socklen_t length = sizeof(storage);
		const ssize_t received = ::recvfrom(entry.descriptor.get(),
			entry.scratch.data(), entry.scratch.size(), MSG_DONTWAIT,
			reinterpret_cast<sockaddr *>(&storage), &length);
		if (received < 0)
			return;
		const std::span<const std::uint8_t> datagram{
			entry.scratch.data(), static_cast<std::size_t>(received)};
		const auto found = classify_icmp(datagram,
			entry.family == AF_INET6, entry.identifier);
		const auto from = neutral_address(
			reinterpret_cast<const sockaddr *>(&storage), length);
		try {
			if (found.kind == IcmpClassification::Kind::reply) {
				entry.replies.push_back({
					.message = {datagram.begin() +
							static_cast<std::ptrdiff_t>(found.offset),
						    datagram.end()},
					.from = from});
			} else if (found.kind == IcmpClassification::Kind::error) {
				/* As ping_err(): a socket with IP_RECVERR queues
				 * every error and reports it through SO_ERROR; one
				 * without hears only a fatal error once connected. */
				if (entry.receive_errors) {
					Entry::QueuedError queued{.error = found.error};
					queued.error.offender = from;
					queued.quoted.assign(datagram.begin() +
						static_cast<std::ptrdiff_t>(found.offset),
						datagram.end());
					if (entry.errors.size() == icmp_error_limit)
						entry.errors.pop_front();
					entry.errors.push_back(std::move(queued));
					entry.pending_error = found.error.error;
				} else if (found.fatal && entry.connected) {
					entry.pending_error = found.error.error;
				}
			}
		} catch (...) {
			return;
		}
	}
}

long HostSockets::receive_error(int socket, darwin_uml_hsock_error &error,
				void *buffer, std::size_t capacity) noexcept
{
	const auto entry = find(socket);
	if (!entry)
		return -linux_errno::ebadf;
	if (buffer == nullptr && capacity != 0)
		return -linux_errno::efault;
	const std::lock_guard lock{entry->icmp_mutex};
	if (entry->icmp)
		collect_icmp(*entry);
	if (entry->errors.empty())
		return -linux_errno::eagain;
	auto queued = std::move(entry->errors.front());
	entry->errors.pop_front();
	/* As sock_dequeue_err_skb(): SO_ERROR now reports the next error. */
	entry->pending_error = entry->errors.empty() ? 0 :
		entry->errors.front().error.error;
	error = queued.error;
	const std::size_t taken = std::min(capacity, queued.quoted.size());
	std::copy_n(queued.quoted.data(), taken,
		    static_cast<std::uint8_t *>(buffer));
	return static_cast<long>(taken);
}

int HostSockets::arm(int socket, unsigned int ready) noexcept
{
	const auto entry = find(socket);
	if (!entry)
		return -linux_errno::ebadf;
	std::array<struct kevent, 3> changes{};
	int count = 0;
	void *const tag = reinterpret_cast<void *>(static_cast<intptr_t>(socket));
	const auto descriptor = static_cast<uintptr_t>(entry->descriptor.get());
	if ((ready & (DARWIN_UML_HSOCK_READABLE |
		      DARWIN_UML_HSOCK_READ_HANGUP)) != 0) {
		EV_SET(&changes[static_cast<std::size_t>(count++)], descriptor,
		       EVFILT_READ, EV_ADD | EV_ONESHOT, 0, 0, tag);
		/* A connection may arrive at either socket of a narrowed
		 * listener; the one that does not fire stays armed and wakes
		 * the guest's next look at most once more. */
		if (entry->narrowed.load(std::memory_order_acquire) &&
		    entry->loopback4.get() >= 0)
			EV_SET(&changes[static_cast<std::size_t>(count++)],
			       static_cast<uintptr_t>(entry->loopback4.get()),
			       EVFILT_READ, EV_ADD | EV_ONESHOT, 0, 0, tag);
	}
	if ((ready & (DARWIN_UML_HSOCK_WRITABLE | DARWIN_UML_HSOCK_HANGUP |
		      DARWIN_UML_HSOCK_ERROR)) != 0)
		EV_SET(&changes[static_cast<std::size_t>(count++)], descriptor,
		       EVFILT_WRITE, EV_ADD | EV_ONESHOT, 0, 0, tag);
	if (count == 0)
		return 0;
	return ::kevent(queue_.get(), changes.data(), count, nullptr, 0,
			nullptr) == 0 ? 0 : failure();
}

bool HostSockets::addresses_name_server(
	const darwin_uml_hsock_address &address) const noexcept
{
	const auto &server = policy_.name_server;
	if (server == std::array<std::uint8_t, 4>{})
		return false;
	if (address.family == DARWIN_UML_HSOCK_INET)
		return std::memcmp(address.address, server.data(), 4) == 0;
	static constexpr std::array<std::uint8_t, 12> mapped_prefix{
		0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff};
	return address.family == DARWIN_UML_HSOCK_INET6 &&
		std::memcmp(address.address, mapped_prefix.data(),
			    mapped_prefix.size()) == 0 &&
		std::memcmp(address.address + 12, server.data(), 4) == 0;
}

int HostSockets::attach_resolver(Entry &entry,
				 const darwin_uml_hsock_address &peer) noexcept
{
	if (!resolver_)
		return -linux_errno::enetunreach;
	const std::lock_guard lock{entry.resolver_mutex};
	if (entry.resolver.load(std::memory_order_acquire))
		return 0;
	if (entry.used || entry.listening)
		return entry.type == SOCK_STREAM ? -linux_errno::eisconn :
			-linux_errno::enetunreach;
	std::array<int, 2> pair{-1, -1};
	if (::socketpair(AF_UNIX, entry.type, 0, pair.data()) != 0)
		return failure();
	uml::platform::UniqueDescriptor near{pair[0]};
	uml::platform::UniqueDescriptor far{pair[1]};
	if (!configure(near.get()) || !configure(far.get()))
		return failure();
	if (entry.type == SOCK_DGRAM) {
		(void)::setsockopt(far.get(), SOL_SOCKET, SO_SNDBUF,
				   &resolver_buffer, sizeof(resolver_buffer));
		(void)::setsockopt(near.get(), SOL_SOCKET, SO_RCVBUF,
				   &resolver_buffer, sizeof(resolver_buffer));
	}
	std::shared_ptr<uml::platform::UniqueDescriptor> answers;
	if (entry.type == SOCK_DGRAM) {
		try {
			answers = std::make_shared<uml::platform::UniqueDescriptor>(
				std::move(far));
		} catch (...) {
			return -linux_errno::enomem;
		}
	}
	/* The socket keeps its number, which the guest and the readiness
	 * queue hold. */
	if (::dup2(near.get(), entry.descriptor.get()) < 0)
		return failure();
	(void)::fcntl(entry.descriptor.get(), F_SETFD, FD_CLOEXEC);
	entry.resolver_peer = peer;
	entry.answers = std::move(answers);
	if (entry.type == SOCK_STREAM) {
		try {
			resolver_->adopt_stream(std::move(far));
		} catch (...) {
			/* The guest's connection reads an end of file. */
		}
	}
	entry.resolver.store(true, std::memory_order_release);
	return 0;
}

long HostSockets::resolve(Entry &entry, int socket, const void *buffer,
			  std::size_t length) noexcept
{
	if (length > 65535)
		return -linux_errno::emsgsize;
	auto answers = entry.answers;
	if (!answers || !resolver_)
		return -linux_errno::enetunreach;
	try {
		resolver_->submit(static_cast<std::uint64_t>(socket),
			{static_cast<const std::uint8_t *>(buffer), length},
			[answers](std::span<const std::uint8_t> answer) {
				/* A socket the guest closed meanwhile takes
				 * nothing; the answer is dropped. */
				(void)::send(answers->get(), answer.data(),
					     answer.size(), 0);
			});
	} catch (...) {
		return -linux_errno::enomem;
	}
	return static_cast<long>(length);
}

} // namespace uml::network
