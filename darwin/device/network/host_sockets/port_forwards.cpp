// SPDX-License-Identifier: GPL-2.0-or-later
#include "port_forwards.hpp"

#include "host_sockets.hpp"
#include "platform/descriptor.hpp"
#include "platform/guest_timer_mask.hpp"

#include <arpa/inet.h>
#include <ifaddrs.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/event.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <charconv>
#include <cstdio>
#include <cstring>
#include <map>
#include <mutex>
#include <thread>
#include <utility>

namespace uml::network {
namespace {

using uml::platform::UniqueDescriptor;
using Clock = std::chrono::steady_clock;

constexpr std::array<std::uint8_t, 2> protocols{GuestPortForwards::tcp,
						 GuestPortForwards::udp};
/* Darwin's TCP_CONNECTION_INFO reports TCPS_LISTEN as 1. The iOS SDK
 * publishes the query but omits the TCP state constants. */
constexpr int tcp_listen_state = 1;
/* A datagram socket pair carries a whole UDP datagram: Darwin's local
 * datagrams are bounded by the sender's buffer, 2 KiB by default. */
constexpr int pair_send_buffer = 65536 + 512;
constexpr int pair_receive_buffer = 256 * 1024;
constexpr std::size_t datagram_size = 65536;
constexpr std::uintptr_t stop_event = 1;
constexpr std::uintptr_t sweep_timer = 2;

[[nodiscard]] const char *protocol_name(std::uint8_t protocol) noexcept
{
	return protocol == GuestPortForwards::tcp ? "TCP" : "UDP";
}

[[nodiscard]] bool valid(const GuestPortForward &forward,
			 std::uint16_t reserved) noexcept
{
	return forward.id != 0 && forward.host_port != 0 &&
		forward.guest_port != 0 && forward.protocols != 0 &&
		(forward.protocols &
		 ~(GuestPortForwards::tcp | GuestPortForwards::udp)) == 0 &&
		forward.enabled <= 1 && forward.external <= 1 &&
		(reserved == 0 || forward.host_port != reserved ||
		 (forward.protocols & GuestPortForwards::tcp) == 0);
}

[[nodiscard]] int tcp_state(int descriptor) noexcept
{
	tcp_connection_info info{};
	socklen_t size = sizeof(info);
	if (::getsockopt(descriptor, IPPROTO_TCP, TCP_CONNECTION_INFO, &info,
			 &size) < 0)
		return -1;
	return info.tcpi_state;
}

[[nodiscard]] int probe_address(in_addr address, std::uint16_t port) noexcept
{
	const UniqueDescriptor probe{::socket(AF_INET, SOCK_STREAM, 0)};
	if (probe.get() < 0)
		return errno;
	const int reuse = 1;
	if (::setsockopt(probe.get(), SOL_SOCKET, SO_REUSEADDR, &reuse,
			 sizeof(reuse)) < 0)
		return errno;
	sockaddr_in local{};
	local.sin_len = sizeof(local);
	local.sin_family = AF_INET;
	local.sin_addr = address;
	local.sin_port = htons(port);
	if (::bind(probe.get(), reinterpret_cast<const sockaddr *>(&local),
		   sizeof(local)) == 0)
		return 0;
	/* macOS refuses an ordinary process a port below 1024 on one address
	 * before it looks for a holder, which only a privileged process can be
	 * there: the probe finds none. */
	return errno == EACCES && address.s_addr != htonl(INADDR_ANY) ? 0 : errno;
}

/* A listener binds with SO_REUSEADDR, so that a port the last listener's
 * connections hold in TIME_WAIT binds again at once; Darwin then lets a
 * wildcard bind share a port that another socket holds on one address, and
 * one address share a port that another holds on the wildcard. A probe of
 * the other side first finds such a holder. */
[[nodiscard]] int probe_tcp(in_addr address, std::uint16_t port) noexcept
{
	if (address.s_addr != htonl(INADDR_ANY))
		return probe_address({htonl(INADDR_ANY)}, port);
	int error = probe_address({htonl(INADDR_LOOPBACK)}, port);
	if (error != 0)
		return error;
	ifaddrs *interfaces = nullptr;
	if (::getifaddrs(&interfaces) < 0)
		return errno;
	for (auto *entry = interfaces; entry != nullptr; entry = entry->ifa_next) {
		if (entry->ifa_addr == nullptr ||
		    entry->ifa_addr->sa_family != AF_INET)
			continue;
		const auto *local =
			reinterpret_cast<const sockaddr_in *>(entry->ifa_addr);
		if (local->sin_addr.s_addr == htonl(INADDR_LOOPBACK))
			continue;
		error = probe_address(local->sin_addr, port);
		if (error != 0)
			break;
	}
	::freeifaddrs(interfaces);
	return error;
}

[[nodiscard]] bool same_peer(const sockaddr_in &left,
			     const sockaddr_in &right) noexcept
{
	return left.sin_addr.s_addr == right.sin_addr.s_addr &&
		left.sin_port == right.sin_port;
}

[[nodiscard]] bool on_loopback(const sockaddr_in &peer) noexcept
{
	return (ntohl(peer.sin_addr.s_addr) >> 24) == IN_LOOPBACKNET;
}

/* macOS binds a port below 1024 on a single address only for a privileged
 * process, and on the wildcard for any; iOS binds it for any. */
[[nodiscard]] bool privileged(std::uint16_t port) noexcept
{
	return port < IPPORT_RESERVED;
}

[[nodiscard]] std::optional<std::uint16_t> parse_port(std::string_view text) noexcept
{
	unsigned value = 0;
	const auto *end = text.data() + text.size();
	const auto [stop, error] = std::from_chars(text.data(), end, value);
	if (error != std::errc{} || stop != end || value == 0 || value > 65535)
		return std::nullopt;
	return static_cast<std::uint16_t>(value);
}

} // namespace

std::optional<GuestPortForward> parse_port_forward(std::string_view text,
						   std::uint64_t id,
						   std::string &error)
{
	const auto first = text.find(':');
	const auto second = first == std::string_view::npos ?
		std::string_view::npos : text.find(':', first + 1);
	if (second == std::string_view::npos) {
		error = "--port-forward takes PROTOCOLS:HOSTPORT:GUESTPORT";
		return std::nullopt;
	}
	const auto protocols = text.substr(0, first);
	GuestPortForward forward{.id = id, .enabled = 1};
	if (protocols == "tcp")
		forward.protocols = GuestPortForwards::tcp;
	else if (protocols == "udp")
		forward.protocols = GuestPortForwards::udp;
	else if (protocols == "tcp+udp")
		forward.protocols = GuestPortForwards::tcp | GuestPortForwards::udp;
	if (forward.protocols == 0) {
		error = "--port-forward protocols are tcp, udp or tcp+udp";
		return std::nullopt;
	}
	const auto host = parse_port(text.substr(first + 1, second - first - 1));
	const auto guest = parse_port(text.substr(second + 1));
	if (!host || !guest) {
		error = "--port-forward ports are 1 to 65535";
		return std::nullopt;
	}
	forward.host_port = *host;
	forward.guest_port = *guest;
	return forward;
}

struct GuestPortForwards::Impl final {
	enum class Kind : std::uint8_t { stream, datagram, peer };

	struct Target final {
		std::uint64_t id{};
		Kind kind{};
	};

	struct Peer final {
		sockaddr_in address{};
		UniqueDescriptor local;
		std::uint64_t token{};
		Clock::time_point last{};
	};

	struct Record final {
		GuestPortForwardState state;
		UniqueDescriptor stream;
		std::uint64_t stream_token{};
		UniqueDescriptor datagram;
		std::uint64_t datagram_token{};
		std::vector<Peer> peers;
		/* A forward for this device alone on a privileged port holds
		 * the wildcard, and turns away peers off the loopback. */
		bool screened{};
	};

	[[nodiscard]] static in_addr bound_address(const Record &record) noexcept
	{
		return {htonl(record.state.forward.external != 0 || record.screened ?
			      INADDR_ANY : INADDR_LOOPBACK)};
	}

	explicit Impl(Options chosen) : options{chosen}
	{
		queue = UniqueDescriptor{::kqueue()};
		if (queue.get() < 0 ||
		    !uml::platform::configureDescriptor(queue.get(),
							{.closeOnExec = true}))
			return;
		struct kevent change{};
		EV_SET(&change, stop_event, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0,
		       nullptr);
		if (::kevent(queue.get(), &change, 1, nullptr, 0, nullptr) != 0)
			return;
		try {
			const uml::platform::ScopedGuestTimerBlock block{
				"port forwards"};
			worker = std::thread{[this] { run(); }};
		} catch (...) {
		}
	}

	~Impl()
	{
		{
			const std::lock_guard lock{mutex};
			stopping = true;
		}
		if (worker.joinable()) {
			struct kevent change{};
			EV_SET(&change, stop_event, EVFILT_USER, 0, NOTE_TRIGGER, 0,
			       nullptr);
			(void)::kevent(queue.get(), &change, 1, nullptr, 0, nullptr);
			worker.join();
		}
	}

	Impl(const Impl &) = delete;
	Impl &operator=(const Impl &) = delete;

	[[nodiscard]] bool active_locked() const noexcept
	{
		return serving && enabled;
	}

	[[nodiscard]] Record *find_locked(std::uint64_t id) noexcept
	{
		const auto found = std::ranges::find_if(records, [=](const auto &record) {
			return record.state.forward.id == id;
		});
		return found == records.end() ? nullptr : &*found;
	}

	/* -EINVAL, -ESTALE, -ENOSPC, -EEXIST or -EADDRINUSE, or zero. */
	[[nodiscard]] int validate_locked(const GuestPortForward *before,
					  const GuestPortForward *after) noexcept
	{
		if ((before == nullptr && after == nullptr) ||
		    (before != nullptr && before->id == 0) ||
		    (after != nullptr && !valid(*after, options.reserved_port)) ||
		    (before != nullptr && after != nullptr &&
		     before->id != after->id))
			return -EINVAL;
		if (before != nullptr) {
			const auto *saved = find_locked(before->id);
			if (saved == nullptr || saved->state.forward != *before)
				return -ESTALE;
		}
		if (after == nullptr)
			return 0;
		if (before == nullptr && find_locked(0) == nullptr)
			return -ENOSPC;
		for (const auto &record : records) {
			const auto &other = record.state.forward;
			if (other.id == 0 || (before != nullptr && other.id == before->id))
				continue;
			if (other.id == after->id)
				return -EEXIST;
			if ((other.protocols & after->protocols) != 0 &&
			    other.host_port == after->host_port)
				return -EADDRINUSE;
			/* A peer of two UDP forwards to one guest port would be
			 * two flows of one address and port: the guest's answer
			 * could not tell which forward it answers. */
			if ((other.protocols & after->protocols & udp) != 0 &&
			    other.guest_port == after->guest_port)
				return -EADDRINUSE;
		}
		return 0;
	}

	[[nodiscard]] std::uint64_t watch_locked(int descriptor, Target target) noexcept
	{
		const auto token = next_token++;
		struct kevent change{};
		EV_SET(&change, static_cast<std::uintptr_t>(descriptor), EVFILT_READ,
		       EV_ADD, 0, 0,
		       reinterpret_cast<void *>(static_cast<std::uintptr_t>(token)));
		if (queue.get() < 0 || !worker.joinable() ||
		    ::kevent(queue.get(), &change, 1, nullptr, 0, nullptr) != 0)
			return 0;
		try {
			targets.emplace(token, target);
		} catch (...) {
			return 0;
		}
		return token;
	}

	/* Closing a descriptor takes it out of the kqueue; an event already
	 * read for it names a token no longer here. */
	void close_locked(Record &record) noexcept
	{
		targets.erase(record.stream_token);
		targets.erase(record.datagram_token);
		record.stream.reset();
		record.datagram.reset();
		record.stream_token = 0;
		record.datagram_token = 0;
		for (const auto &peer : record.peers)
			targets.erase(peer.token);
		record.peers.clear();
		record.state.listening = 0;
	}

	/* The socket of one protocol, or a positive errno. */
	[[nodiscard]] int open_locked(Record &record, std::uint8_t protocol) noexcept
	{
		const auto &forward = record.state.forward;
		const bool stream = protocol == tcp;
		const in_addr host = bound_address(record);
		if (stream) {
			if (const int busy = probe_tcp(host, forward.host_port); busy != 0)
				return busy;
		}
		UniqueDescriptor socket{
			::socket(AF_INET, stream ? SOCK_STREAM : SOCK_DGRAM, 0)};
		if (socket.get() < 0)
			return errno;
		const int on = 1;
		sockaddr_in address{};
		address.sin_len = sizeof(address);
		address.sin_family = AF_INET;
		address.sin_port = htons(forward.host_port);
		address.sin_addr = host;
		if (!uml::platform::configureDescriptor(socket.get(),
			    {.closeOnExec = true, .nonblocking = true,
			     .noSigpipe = true}) ||
		    (stream && ::setsockopt(socket.get(), SOL_SOCKET, SO_REUSEADDR,
					    &on, sizeof(on)) != 0) ||
		    ::bind(socket.get(), reinterpret_cast<const sockaddr *>(&address),
			   sizeof(address)) != 0 ||
		    (stream && ::listen(socket.get(), SOMAXCONN) != 0))
			return errno != 0 ? errno : EIO;
		const auto token = watch_locked(
			socket.get(), {forward.id, stream ? Kind::stream : Kind::datagram});
		if (token == 0)
			return EIO;
		if (stream) {
			record.stream = std::move(socket);
			record.stream_token = token;
		} else {
			record.datagram = std::move(socket);
			record.datagram_token = token;
		}
		return 0;
	}

	/* Opens the sockets of every protocol of the forward; on a refusal
	 * closes them and returns the errno, with the protocol refused. */
	[[nodiscard]] int open_all_locked(Record &record,
					  std::uint8_t &refused) noexcept
	{
		for (const auto protocol : protocols) {
			if ((record.state.forward.protocols & protocol) == 0)
				continue;
			const int error = open_locked(record, protocol);
			if (error == 0)
				continue;
			close_locked(record);
			refused = protocol;
			return error;
		}
		return 0;
	}

	void bind_locked(Record &record) noexcept
	{
		close_locked(record);
		auto &state = record.state;
		state.error = 0;
		state.failed_protocol = 0;
		record.screened = false;
		std::uint8_t refused = 0;
		int error = open_all_locked(record, refused);
		if (error == EACCES && state.forward.external == 0 &&
		    privileged(state.forward.host_port)) {
			record.screened = true;
			error = open_all_locked(record, refused);
		}
		if (error != 0) {
			record.screened = false;
			state.error = error;
			state.failed_protocol = refused;
			std::fprintf(stderr,
				"Port forward of %s port %u to %u refused (errno %d)\n",
				protocol_name(refused),
				static_cast<unsigned>(state.forward.host_port),
				static_cast<unsigned>(state.forward.guest_port), error);
			return;
		}
		state.listening = 1;
	}

	/* Brings every saved forward's sockets to what is served now. */
	void apply_locked() noexcept
	{
		for (auto &record : records) {
			if (record.state.forward.id == 0)
				continue;
			if (active_locked() && record.state.forward.enabled != 0) {
				if (record.state.listening == 0)
					bind_locked(record);
			} else {
				close_locked(record);
				record.state.error = 0;
				record.state.failed_protocol = 0;
			}
		}
	}

	/* A UDP socket's SO_ERROR is a peer's ICMP answer, which ends no
	 * socket, so only a listener's is read. */
	[[nodiscard]] bool healthy(int descriptor, const Record &record,
				   bool stream) const noexcept
	{
		const auto &forward = record.state.forward;
		sockaddr_in address{};
		socklen_t size = sizeof(address);
		if (::getsockname(descriptor, reinterpret_cast<sockaddr *>(&address),
				  &size) != 0 ||
		    address.sin_family != AF_INET ||
		    address.sin_port != htons(forward.host_port) ||
		    address.sin_addr.s_addr != bound_address(record).s_addr)
			return false;
		/* A UDP socket iOS took back keeps its name and is readable
		 * with nothing to read. */
		pollfd entry{.fd = descriptor, .events = POLLIN, .revents = 0};
		if (::poll(&entry, 1, 0) < 0 || (entry.revents & POLLHUP) != 0)
			return false;
		if (!stream)
			return true;
		int error = 0;
		socklen_t error_size = sizeof(error);
		return ::getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error,
				    &error_size) == 0 &&
			error == 0 && tcp_state(descriptor) == tcp_listen_state;
	}

	[[nodiscard]] bool healthy(const Record &record) const noexcept
	{
		const auto wanted = record.state.forward.protocols;
		return ((wanted & tcp) == 0 ||
			(record.stream.get() >= 0 &&
			 healthy(record.stream.get(), record, true))) &&
			((wanted & udp) == 0 ||
			 (record.datagram.get() >= 0 &&
			  healthy(record.datagram.get(), record, false)));
	}

	/* Hands `descriptor`, the connection or datagram socket of `from`, to
	 * the run's host sockets, whose kernel carries it into the guest
	 * through hostnet0 to the forward's guest port, from `from`'s address.
	 * False, with the descriptor closed, when there is no run to take it. */
	bool hand_in_locked(UniqueDescriptor descriptor, bool stream,
			    const GuestPortForward &forward,
			    const sockaddr_in &from) noexcept
	{
		const auto sockets = HostSockets::active();
		if (sockets == nullptr)
			return false;
		if (options.wake != nullptr)
			options.wake();
		darwin_uml_hsock_address peer{};
		peer.family = DARWIN_UML_HSOCK_INET;
		peer.port = from.sin_port;
		std::memcpy(peer.address, &from.sin_addr, sizeof(from.sin_addr));
		const int socket = sockets->queue_inbound(std::move(descriptor),
			stream ? DARWIN_UML_HSOCK_STREAM : DARWIN_UML_HSOCK_DGRAM,
			peer, htons(forward.guest_port));
		if (socket >= 0)
			return true;
		std::fprintf(stderr,
			"Port forward of %s port %u to %u: not handed in (%d)\n",
			protocol_name(stream ? tcp : udp),
			static_cast<unsigned>(forward.host_port),
			static_cast<unsigned>(forward.guest_port), -socket);
		return false;
	}

	void accept_locked(Record &record) noexcept
	{
		for (;;) {
			sockaddr_in from{};
			socklen_t length = sizeof(from);
			const int taken = ::accept(record.stream.get(),
				reinterpret_cast<sockaddr *>(&from), &length);
			if (taken < 0) {
				if (errno == EINTR || errno == ECONNABORTED)
					continue;
				return;
			}
			UniqueDescriptor connection{taken};
			if (from.sin_family != AF_INET ||
			    (record.screened && !on_loopback(from))) {
				/* Reset, as a refused connect is. */
				const linger reset{.l_onoff = 1, .l_linger = 0};
				(void)::setsockopt(connection.get(), SOL_SOCKET,
						   SO_LINGER, &reset, sizeof(reset));
				continue;
			}
			(void)hand_in_locked(std::move(connection), true,
					     record.state.forward, from);
		}
	}

	void drop_peer_locked(Record &record, std::uint64_t token) noexcept
	{
		targets.erase(token);
		std::erase_if(record.peers,
			      [=](const Peer &peer) { return peer.token == token; });
	}

	void arm_sweep_locked() noexcept
	{
		if (sweeping)
			return;
		const auto seconds = std::clamp<std::int64_t>(
			options.datagram_idle.count() / 2, 1, 15);
		struct kevent change{};
		EV_SET(&change, sweep_timer, EVFILT_TIMER, EV_ADD, NOTE_SECONDS,
		       seconds, nullptr);
		sweeping = ::kevent(queue.get(), &change, 1, nullptr, 0, nullptr) == 0;
	}

	void sweep_locked() noexcept
	{
		const auto now = Clock::now();
		bool any = false;
		for (auto &record : records) {
			std::erase_if(record.peers, [&](const Peer &peer) {
				if (now - peer.last < options.datagram_idle)
					return false;
				targets.erase(peer.token);
				return true;
			});
			any = any || !record.peers.empty();
		}
		if (any)
			return;
		struct kevent change{};
		EV_SET(&change, sweep_timer, EVFILT_TIMER, EV_DELETE, 0, 0, nullptr);
		(void)::kevent(queue.get(), &change, 1, nullptr, 0, nullptr);
		sweeping = false;
	}

	/* A peer's own datagram socket pair, whose other end the run's host
	 * sockets take; the peer quiet the longest makes room. */
	[[nodiscard]] Peer *add_peer_locked(Record &record,
					    const sockaddr_in &from) noexcept
	{
		if (record.peers.size() >= options.datagram_peers &&
		    !record.peers.empty()) {
			const auto oldest = std::ranges::min_element(
				record.peers, {}, &Peer::last);
			drop_peer_locked(record, oldest->token);
		}
		std::array<int, 2> ends{-1, -1};
		if (::socketpair(AF_UNIX, SOCK_DGRAM, 0, ends.data()) != 0)
			return nullptr;
		UniqueDescriptor guest{ends[0]};
		UniqueDescriptor local{ends[1]};
		for (const int end : ends) {
			if (::setsockopt(end, SOL_SOCKET, SO_SNDBUF, &pair_send_buffer,
					 sizeof(pair_send_buffer)) != 0 ||
			    ::setsockopt(end, SOL_SOCKET, SO_RCVBUF,
					 &pair_receive_buffer,
					 sizeof(pair_receive_buffer)) != 0 ||
			    !uml::platform::configureDescriptor(end,
				    {.closeOnExec = true, .noSigpipe = true}))
				return nullptr;
		}
		if (!uml::platform::configureDescriptor(local.get(),
							{.nonblocking = true}))
			return nullptr;
		const auto token =
			watch_locked(local.get(), {record.state.forward.id, Kind::peer});
		if (token == 0)
			return nullptr;
		try {
			record.peers.push_back(
				{from, std::move(local), token, Clock::now()});
		} catch (...) {
			targets.erase(token);
			return nullptr;
		}
		arm_sweep_locked();
		if (!hand_in_locked(std::move(guest), false, record.state.forward,
				    from)) {
			drop_peer_locked(record, token);
			return nullptr;
		}
		return &record.peers.back();
	}

	void receive_locked(Record &record) noexcept
	{
		for (;;) {
			sockaddr_in from{};
			socklen_t length = sizeof(from);
			const ssize_t got = ::recvfrom(record.datagram.get(),
				buffer.data(), buffer.size(), 0,
				reinterpret_cast<sockaddr *>(&from), &length);
			if (got < 0) {
				if (errno == EINTR)
					continue;
				return;
			}
			if (from.sin_family != AF_INET ||
			    (record.screened && !on_loopback(from)))
				continue;
			auto found = std::ranges::find_if(record.peers, [&](const Peer &peer) {
				return same_peer(peer.address, from);
			});
			Peer *peer = found == record.peers.end() ?
				add_peer_locked(record, from) :
				&*found;
			/* A full pair drops the datagram, as a full link would; any
			 * other error is a flow the guest's side has closed, which a
			 * new pair replaces once. */
			for (int attempt = 0; peer != nullptr && attempt < 2; ++attempt) {
				peer->last = Clock::now();
				if (::send(peer->local.get(), buffer.data(),
					   static_cast<std::size_t>(got), 0) >= 0 ||
				    errno == EAGAIN || errno == ENOBUFS || errno == EINTR)
					break;
				drop_peer_locked(record, peer->token);
				peer = attempt == 0 ? add_peer_locked(record, from) :
						      nullptr;
			}
		}
	}

	void reply_locked(Record &record, std::uint64_t token) noexcept
	{
		const auto found = std::ranges::find_if(
			record.peers, [=](const Peer &peer) { return peer.token == token; });
		if (found == record.peers.end())
			return;
		for (;;) {
			const ssize_t got = ::recv(found->local.get(), buffer.data(),
						   buffer.size(), 0);
			if (got < 0) {
				if (errno == EINTR)
					continue;
				if (errno != EAGAIN)
					drop_peer_locked(record, token);
				return;
			}
			found->last = Clock::now();
			(void)::sendto(record.datagram.get(), buffer.data(),
				       static_cast<std::size_t>(got), 0,
				       reinterpret_cast<const sockaddr *>(&found->address),
				       sizeof(found->address));
		}
	}

	void run() noexcept
	{
		std::array<struct kevent, 16> events{};
		for (;;) {
			const int count = ::kevent(queue.get(), nullptr, 0, events.data(),
						   static_cast<int>(events.size()), nullptr);
			if (count < 0) {
				if (errno == EINTR)
					continue;
				return;
			}
			const std::lock_guard lock{mutex};
			for (int index = 0; index < count; ++index) {
				const auto &event = events[static_cast<std::size_t>(index)];
				if (event.filter == EVFILT_USER) {
					if (stopping)
						return;
					continue;
				}
				if (event.filter == EVFILT_TIMER) {
					sweep_locked();
					continue;
				}
				const auto token = static_cast<std::uint64_t>(
					reinterpret_cast<std::uintptr_t>(event.udata));
				const auto target = targets.find(token);
				if (target == targets.end())
					continue;
				auto *record = find_locked(target->second.id);
				if (record == nullptr)
					continue;
				switch (target->second.kind) {
				case Kind::stream:
					accept_locked(*record);
					break;
				case Kind::datagram:
					receive_locked(*record);
					break;
				case Kind::peer:
					reply_locked(*record, token);
					break;
				}
			}
		}
	}

	const Options options;
	mutable std::mutex mutex;
	std::array<Record, limit> records{};
	bool enabled{true};
	bool serving{};
	bool stopping{};
	std::map<std::uint64_t, Target> targets;
	std::uint64_t next_token{1};
	bool sweeping{};
	UniqueDescriptor queue;
	std::vector<std::uint8_t> buffer = std::vector<std::uint8_t>(datagram_size);
	std::thread worker;
};

GuestPortForwards::GuestPortForwards() : GuestPortForwards{Options{}} {}

GuestPortForwards::GuestPortForwards(Options options)
	: impl_{std::make_unique<Impl>(options)}
{
}

GuestPortForwards::~GuestPortForwards() = default;

int GuestPortForwards::change(const GuestPortForward *before,
			      const GuestPortForward *after,
			      GuestPortForwardState *detail)
{
	auto &self = *impl_;
	const std::lock_guard lock{self.mutex};
	GuestPortForwardState result{};
	if (after != nullptr)
		result.forward = *after;
	const int refused = self.validate_locked(before, after);
	if (refused != 0) {
		result.error = -refused;
		if (detail != nullptr)
			*detail = result;
		return refused;
	}
	auto *slot = self.find_locked(before != nullptr ? before->id : 0);
	if (after == nullptr) {
		self.close_locked(*slot);
		slot->state = {};
		if (detail != nullptr)
			*detail = {};
		return 0;
	}
	/* The old sockets close first: the new ones may want their port. */
	const auto saved = slot->state;
	const bool was_listening = saved.listening != 0;
	self.close_locked(*slot);
	slot->state = {.forward = *after};
	if (self.active_locked() && after->enabled != 0)
		self.bind_locked(*slot);
	const bool turned_on =
		before != nullptr && before->enabled == 0 && after->enabled != 0;
	if (slot->state.error == 0 || turned_on) {
		if (detail != nullptr)
			*detail = slot->state;
		return 0;
	}
	/* Refused: the saved forward stays as it was, bound again if it was. */
	result = slot->state;
	slot->state = saved;
	slot->state.listening = 0;
	if (before == nullptr)
		slot->state = {};
	else if (was_listening)
		self.bind_locked(*slot);
	if (detail != nullptr)
		*detail = result;
	return -result.error;
}

int GuestPortForwards::enable(bool enabled)
{
	auto &self = *impl_;
	const std::lock_guard lock{self.mutex};
	self.enabled = enabled;
	self.apply_locked();
	return 0;
}

std::vector<GuestPortForwardState> GuestPortForwards::states(bool *enabled) const
{
	auto &self = *impl_;
	const std::lock_guard lock{self.mutex};
	if (enabled != nullptr)
		*enabled = self.enabled;
	std::vector<GuestPortForwardState> states;
	for (const auto &record : self.records)
		if (record.state.forward.id != 0)
			states.push_back(record.state);
	return states;
}

int GuestPortForwards::check()
{
	auto &self = *impl_;
	const std::lock_guard lock{self.mutex};
	if (!self.active_locked())
		return 0;
	for (auto &record : self.records) {
		if (record.state.forward.id == 0 || record.state.forward.enabled == 0)
			continue;
		if (record.state.listening != 0 && self.healthy(record))
			continue;
		if (record.state.listening != 0)
			std::fprintf(stderr, "Port forward of port %u: rebuilding its sockets\n",
				static_cast<unsigned>(record.state.forward.host_port));
		self.bind_locked(record);
	}
	return 0;
}

void GuestPortForwards::serve(bool serving)
{
	auto &self = *impl_;
	const std::lock_guard lock{self.mutex};
	self.serving = serving;
	self.apply_locked();
}

} // namespace uml::network
