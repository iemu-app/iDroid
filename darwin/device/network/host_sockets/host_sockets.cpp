// SPDX-License-Identifier: GPL-2.0-or-later
#include "host_sockets.hpp"

#include "translation.hpp"

#include <net/if.h>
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

/* Restricts a listener to connections that arrive over loopback. */
[[nodiscard]] int bind_to_loopback(int descriptor, int family) noexcept
{
	const unsigned int loopback = ::if_nametoindex("lo0");
	if (loopback == 0)
		return failure();
	const int result = family == AF_INET6 ?
		::setsockopt(descriptor, IPPROTO_IPV6, IPV6_BOUND_IF,
			     &loopback, sizeof(loopback)) :
		::setsockopt(descriptor, IPPROTO_IP, IP_BOUND_IF,
			     &loopback, sizeof(loopback));
	return result == 0 ? 0 : failure();
}

/* IPV6_BOUND_IF narrows an IPv6 listener to loopback for IPv6 only: Darwin
 * still hands it IPv4 connections from the network, as IPv4-mapped peers, and
 * refuses IP_BOUND_IF on an IPv6 socket. So a narrowed listener of both
 * families takes IPv4 only from IPv4 loopback. */
[[nodiscard]] bool reaches_narrowed_listener(const sockaddr_storage &peer) noexcept
{
	if (peer.ss_family != AF_INET6)
		return true;
	const auto &address =
		reinterpret_cast<const sockaddr_in6 &>(peer).sin6_addr;
	return !IN6_IS_ADDR_V4MAPPED(&address) || address.s6_addr[12] == 127;
}

/* Closes a connection with a reset, as a refused one would end. */
void reset(int descriptor) noexcept
{
	const linger now{.l_onoff = 1, .l_linger = 0};
	(void)::setsockopt(descriptor, SOL_SOCKET, SO_LINGER, &now, sizeof(now));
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

HostSockets::HostSockets(HostSocketPolicy policy) noexcept : policy_{policy} {}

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
	queue_ = std::move(queue);
	notify_read_ = std::move(read_end);
	notify_write_ = std::move(write_end);
	worker_ = std::thread{[this] { run(); }};
	started_ = true;
	return 0;
}

void HostSockets::stop() noexcept
{
	if (started_) {
		struct kevent stop{};
		EV_SET(&stop, stop_event, EVFILT_USER, 0, NOTE_TRIGGER, 0, nullptr);
		(void)::kevent(queue_.get(), &stop, 1, nullptr, 0, nullptr);
		if (worker_.joinable())
			worker_.join();
		started_ = false;
	}
	{
		const std::lock_guard lock{table_mutex_};
		table_.clear();
	}
	{
		const std::lock_guard lock{events_mutex_};
		pending_.clear();
		pending_index_.clear();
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

std::shared_ptr<HostSockets::Entry> HostSockets::find(int socket) const noexcept
{
	const std::lock_guard lock{table_mutex_};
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
	const std::lock_guard lock{table_mutex_};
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
	entry->wildcard = is_wildcard(address);
	return 0;
}

int HostSockets::connect(int socket,
			 const darwin_uml_hsock_address &address) noexcept
{
	const auto entry = find(socket);
	if (!entry)
		return -linux_errno::ebadf;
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
	if (::connect(entry->descriptor.get(),
		      reinterpret_cast<const sockaddr *>(&storage), length) != 0)
		return failure();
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
	if (entry->wildcard && !policy_.wildcard_binds_reach_network) {
		if (const int error = bind_to_loopback(entry->descriptor.get(),
						       entry->family);
		    error != 0)
			return error;
	}
	if (::listen(entry->descriptor.get(), backlog) != 0)
		return failure();
	entry->listening = true;
	return 0;
}

int HostSockets::accept(int socket, darwin_uml_hsock_address *peer) noexcept
{
	const auto entry = find(socket);
	if (!entry)
		return -linux_errno::ebadf;
	const bool narrowed = entry->family == AF_INET6 && entry->wildcard &&
		!policy_.wildcard_binds_reach_network;
	sockaddr_storage storage{};
	socklen_t length = sizeof(storage);
	uml::platform::UniqueDescriptor accepted{::accept(
		entry->descriptor.get(), reinterpret_cast<sockaddr *>(&storage),
		&length)};
	/* A connection a narrowed listener should not have taken is ended
	 * here, and the guest is given the next one, if any. */
	while (accepted.get() >= 0 && narrowed &&
	       !reaches_narrowed_listener(storage)) {
		reset(accepted.get());
		length = sizeof(storage);
		accepted = uml::platform::UniqueDescriptor{::accept(
			entry->descriptor.get(),
			reinterpret_cast<sockaddr *>(&storage), &length)};
	}
	if (accepted.get() < 0)
		return failure();
	if (!configure(accepted.get()))
		return failure();
	std::shared_ptr<Entry> connection;
	try {
		connection = std::make_shared<Entry>();
	} catch (...) {
		return -linux_errno::enomem;
	}
	connection->descriptor = std::move(accepted);
	connection->family = entry->family;
	connection->type = entry->type;
	if (peer != nullptr)
		*peer = neutral_address(reinterpret_cast<const sockaddr *>(&storage),
					length);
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
	sockaddr_storage storage{};
	socklen_t address_length = 0;
	const bool addressed = to != nullptr && to->family != 0;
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
	unsigned long whole = 0;
	if (entry->type == SOCK_DGRAM) {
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
		return failure();
	if (from != nullptr)
		*from = neutral_address(reinterpret_cast<const sockaddr *>(&storage),
					message.msg_namelen);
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
	return ::shutdown(entry->descriptor.get(), how) == 0 ? 0 : failure();
}

int HostSockets::name(int socket, bool peer,
		      darwin_uml_hsock_address &address) noexcept
{
	const auto entry = find(socket);
	if (!entry)
		return -linux_errno::ebadf;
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
	} else {
		if (length < sizeof(std::int32_t))
			return -linux_errno::einval;
		std::int32_t integer = 0;
		std::memcpy(&integer, value, sizeof(integer));
		const int setting = integer;
		result = ::setsockopt(entry->descriptor.get(), darwin->level,
				      darwin->name, &setting, sizeof(setting));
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
			 &setting, &size) != 0)
		return failure();
	if (option == DARWIN_UML_HSOCK_OPT_ERROR && setting != 0)
		setting = linux_errno_from_darwin(setting);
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
	std::array<struct kevent, 2> changes{};
	int count = 0;
	void *const tag = reinterpret_cast<void *>(static_cast<intptr_t>(socket));
	const auto descriptor = static_cast<uintptr_t>(entry->descriptor.get());
	if ((ready & (DARWIN_UML_HSOCK_READABLE |
		      DARWIN_UML_HSOCK_READ_HANGUP)) != 0)
		EV_SET(&changes[static_cast<std::size_t>(count++)], descriptor,
		       EVFILT_READ, EV_ADD | EV_ONESHOT, 0, 0, tag);
	if ((ready & (DARWIN_UML_HSOCK_WRITABLE | DARWIN_UML_HSOCK_HANGUP |
		      DARWIN_UML_HSOCK_ERROR)) != 0)
		EV_SET(&changes[static_cast<std::size_t>(count++)], descriptor,
		       EVFILT_WRITE, EV_ADD | EV_ONESHOT, 0, 0, tag);
	if (count == 0)
		return 0;
	return ::kevent(queue_.get(), changes.data(), count, nullptr, 0,
			nullptr) == 0 ? 0 : failure();
}

} // namespace uml::network
