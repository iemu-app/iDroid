// SPDX-License-Identifier: GPL-2.0-or-later
//
// The port forwards of a guest whose network is its own stack: the saved
// list's rules, and the run's host socket table driven the way the kernel's
// proxy drives it (the inbound queue's event, the queued sockets, then reads
// and writes on each), with clients on this machine's loopback.

#include "host_sockets/host_sockets.hpp"
#include "host_sockets/port_forwards.hpp"
#include "host_sockets/translation.hpp"
#include "lost_sockets.hpp"
#include "require.hpp"

#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <deque>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace {

using uml::network::GuestPortForward;
using uml::network::GuestPortForwards;
using uml::network::GuestPortForwardState;
using uml::network::HostSockets;
using uml::platform::UniqueDescriptor;
using uml::testing::require;
using uml::testing::requireSyscall;
namespace l = uml::network::host_sockets::linux_errno;

constexpr std::chrono::milliseconds deadline{5'000};

GuestPortForward forward(std::uint64_t id, std::uint16_t host_port,
			 std::uint16_t guest_port, std::uint8_t protocols,
			 bool enabled = true)
{
	return {.id = id,
		.host_port = host_port,
		.guest_port = guest_port,
		.protocols = protocols,
		.enabled = static_cast<std::uint8_t>(enabled),
		.external = 0};
}

std::optional<GuestPortForwardState> state_of(const GuestPortForwards &forwards,
					      std::uint64_t id)
{
	for (const auto &state : forwards.states())
		if (state.forward.id == id)
			return state;
	return std::nullopt;
}

std::uint16_t free_port()
{
	UniqueDescriptor probe{::socket(AF_INET, SOCK_STREAM, 0)};
	sockaddr_in address{.sin_len = sizeof(sockaddr_in),
			    .sin_family = AF_INET};
	address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	socklen_t length = sizeof(address);
	requireSyscall(::bind(probe.get(), reinterpret_cast<sockaddr *>(&address),
			      sizeof(address)) == 0 &&
			       ::getsockname(probe.get(),
				       reinterpret_cast<sockaddr *>(&address),
				       &length) == 0,
		"a free port is found");
	return ntohs(address.sin_port);
}

sockaddr_in loopback(std::uint16_t port)
{
	sockaddr_in address{.sin_len = sizeof(sockaddr_in),
			    .sin_family = AF_INET,
			    .sin_port = htons(port)};
	address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	return address;
}

UniqueDescriptor dial(std::uint16_t port)
{
	UniqueDescriptor connection{::socket(AF_INET, SOCK_STREAM, 0)};
	const auto address = loopback(port);
	requireSyscall(::connect(connection.get(),
				 reinterpret_cast<const sockaddr *>(&address),
				 sizeof(address)) == 0,
		"the forward's port takes a connection");
	return connection;
}

bool refuses(std::uint16_t port)
{
	UniqueDescriptor connection{::socket(AF_INET, SOCK_STREAM, 0)};
	const auto address = loopback(port);
	return ::connect(connection.get(),
			 reinterpret_cast<const sockaddr *>(&address),
			 sizeof(address)) != 0 &&
		errno == ECONNREFUSED;
}

UniqueDescriptor hold(std::uint16_t port)
{
	UniqueDescriptor holder{::socket(AF_INET, SOCK_STREAM, 0)};
	const auto address = loopback(port);
	requireSyscall(::bind(holder.get(),
			      reinterpret_cast<const sockaddr *>(&address),
			      sizeof(address)) == 0 &&
			       ::listen(holder.get(), 1) == 0,
		"another socket holds the port");
	return holder;
}

std::string receive(int descriptor, std::size_t count)
{
	std::string bytes;
	while (bytes.size() < count) {
		pollfd poll{.fd = descriptor, .events = POLLIN};
		require(::poll(&poll, 1, static_cast<int>(deadline.count())) == 1,
			"the descriptor became readable");
		std::array<char, 4096> chunk{};
		const ssize_t got = ::read(descriptor, chunk.data(), chunk.size());
		requireSyscall(got > 0, "the descriptor's bytes are read");
		bytes.append(chunk.data(), static_cast<std::size_t>(got));
	}
	return bytes;
}

bool ends(int descriptor)
{
	pollfd poll{.fd = descriptor, .events = POLLIN};
	if (::poll(&poll, 1, static_cast<int>(deadline.count())) != 1)
		return false;
	char byte = 0;
	return ::read(descriptor, &byte, 1) <= 0;
}

[[nodiscard]] std::uint16_t local_port(int descriptor)
{
	sockaddr_in address{};
	socklen_t length = sizeof(address);
	requireSyscall(::getsockname(descriptor,
				     reinterpret_cast<sockaddr *>(&address),
				     &length) == 0,
		"the client's port is read");
	return address.sin_port;
}

/* The proxy's view of a published table: the inbound queue's event, the
 * queued sockets, and reads and writes on them. */
class Proxy final {
public:
	explicit Proxy(HostSockets &sockets) : sockets_{sockets} {}

	/* Waits for the next queued inbound socket. */
	struct darwin_uml_hsock_inbound next()
	{
		const auto until = std::chrono::steady_clock::now() + deadline;
		for (;;) {
			take();
			if (!queued_.empty()) {
				const auto inbound = queued_.front();
				queued_.pop_front();
				return inbound;
			}
			const auto left = std::chrono::duration_cast<
				std::chrono::milliseconds>(
				until - std::chrono::steady_clock::now());
			require(left.count() > 0, "an inbound socket came");
			pollfd poll{.fd = sockets_.irq_fd(), .events = POLLIN};
			(void)::poll(&poll, 1, static_cast<int>(left.count()));
		}
	}

	/* Whether an inbound socket was queued within `wait`. */
	bool queued_within(std::chrono::milliseconds wait)
	{
		pollfd poll{.fd = sockets_.irq_fd(), .events = POLLIN};
		(void)::poll(&poll, 1, static_cast<int>(wait.count()));
		take();
		return !queued_.empty();
	}

	/* Reads `count` bytes (one datagram for UDP) from `socket`. */
	std::string read(int socket, std::size_t count)
	{
		const auto until = std::chrono::steady_clock::now() + deadline;
		std::string bytes;
		while (bytes.size() < count) {
			std::array<char, 8192> chunk{};
			const long got = sockets_.receive(socket, chunk.data(),
				chunk.size(), 0, nullptr, nullptr, nullptr);
			if (got == -l::eagain) {
				require(std::chrono::steady_clock::now() < until,
					"the socket's bytes came");
				(void)sockets_.arm(socket, DARWIN_UML_HSOCK_READABLE);
				pollfd poll{.fd = sockets_.irq_fd(), .events = POLLIN};
				(void)::poll(&poll, 1, 100);
				take();
				continue;
			}
			require(got > 0, "the socket's bytes are read");
			bytes.append(chunk.data(), static_cast<std::size_t>(got));
		}
		return bytes;
	}

private:
	/* Drains the events, as the kernel's interrupt does, and takes what
	 * the queue holds once its event came. */
	void take()
	{
		std::array<darwin_uml_hsock_event, 16> events{};
		bool queue = false;
		for (;;) {
			const int count = sockets_.events(events.data(),
				static_cast<unsigned>(events.size()));
			require(count >= 0, "events are read");
			for (int index = 0; index < count; ++index)
				queue = queue ||
					events[static_cast<std::size_t>(index)].socket ==
						DARWIN_UML_HSOCK_INBOUND_QUEUE;
			if (count < static_cast<int>(events.size()))
				break;
		}
		if (!queue)
			return;
		std::array<struct darwin_uml_hsock_inbound, 4> batch{};
		for (;;) {
			const int count = sockets_.take_inbound(batch.data(),
				static_cast<unsigned>(batch.size()));
			require(count >= 0, "the queue is read");
			queued_.insert(queued_.end(), batch.begin(),
				       batch.begin() + count);
			if (count < static_cast<int>(batch.size()))
				return;
		}
	}

	HostSockets &sockets_;
	std::deque<struct darwin_uml_hsock_inbound> queued_;
};

/* A run's table, published as a run's is. */
struct Run final {
	Run() : sockets{std::make_shared<HostSockets>()}
	{
		require(sockets->start() == 0, "host sockets start");
		HostSockets::publish(sockets);
	}

	~Run()
	{
		HostSockets::publish(nullptr);
		sockets->stop();
	}

	Run(const Run &) = delete;
	Run &operator=(const Run &) = delete;

	std::shared_ptr<HostSockets> sockets;
	Proxy proxy{*sockets};
};

/* The saved list's own rules, with nothing served. */
void portForwardsKeepTheirRules()
{
	GuestPortForwards forwards;
	GuestPortForwardState detail{};
	const auto web = forward(1, 18081, 80, GuestPortForwards::tcp);
	require(forwards.change(nullptr, &web, &detail) == 0 &&
			detail.forward == web && detail.listening == 0 &&
			detail.error == 0,
		"a forward is saved while nothing is served");
	require(state_of(forwards, 1).has_value(), "the saved forward is listed");

	for (const auto &bad :
	     {forward(2, 0, 80, GuestPortForwards::tcp),
	      forward(2, 18082, 0, GuestPortForwards::tcp),
	      forward(2, 18082, 80, 0), forward(2, 18082, 80, 4),
	      forward(2, GuestPortForwards::adb_port, 5555,
		      GuestPortForwards::tcp)})
		require(forwards.change(nullptr, &bad, nullptr) == -EINVAL,
			"a malformed forward is refused");
	const auto adb_udp = forward(3, GuestPortForwards::adb_port, 5555,
				     GuestPortForwards::udp);
	require(forwards.change(nullptr, &adb_udp, nullptr) == 0,
		"UDP on ADB's port is allowed");
	const auto twin = forward(1, 18083, 81, GuestPortForwards::tcp);
	require(forwards.change(nullptr, &twin, nullptr) == -EEXIST,
		"a second forward with one number is refused");
	const auto clash = forward(4, 18081, 81, GuestPortForwards::tcp |
							  GuestPortForwards::udp);
	require(forwards.change(nullptr, &clash, &detail) == -EADDRINUSE &&
			detail.error == EADDRINUSE,
		"another forward's port is refused");
	const auto other_protocol = forward(4, 18081, 81, GuestPortForwards::udp);
	require(forwards.change(nullptr, &other_protocol, nullptr) == 0,
		"the same port of the other protocol is allowed");
	const auto second_answer = forward(5, 18086, 81, GuestPortForwards::udp);
	require(forwards.change(nullptr, &second_answer, nullptr) == -EADDRINUSE,
		"a second UDP forward to one guest port is refused");
	const auto second_stream = forward(5, 18086, 81, GuestPortForwards::tcp);
	require(forwards.change(nullptr, &second_stream, nullptr) == 0 &&
			forwards.change(&second_stream, nullptr, nullptr) == 0,
		"a TCP forward to that guest port is allowed");
	const auto stale = forward(1, 18081, 80, GuestPortForwards::udp);
	const auto moved = forward(1, 18085, 80, GuestPortForwards::tcp);
	require(forwards.change(&stale, &moved, nullptr) == -ESTALE,
		"a change of a forward that is not the saved one is refused");
	require(forwards.change(&web, &moved, nullptr) == 0 &&
			state_of(forwards, 1)->forward == moved,
		"a change of the saved forward is applied");
	require(forwards.change(&moved, nullptr, nullptr) == 0 &&
			!state_of(forwards, 1).has_value(),
		"a deleted forward is gone");
	require(forwards.change(nullptr, nullptr, nullptr) == -EINVAL,
		"a change of nothing is refused");
	for (std::uint64_t id = 10; forwards.states().size() < GuestPortForwards::limit; ++id) {
		const auto filler = forward(id, static_cast<std::uint16_t>(19000 + id),
					    80, GuestPortForwards::tcp, false);
		require(forwards.change(nullptr, &filler, nullptr) == 0,
			"forwards up to the limit are saved");
	}
	const auto extra = forward(99, 19999, 80, GuestPortForwards::tcp);
	require(forwards.change(nullptr, &extra, nullptr) == -ENOSPC,
		"a forward past the limit is refused");

	GuestPortForwards launcher{GuestPortForwards::Options{.reserved_port = 0}};
	const auto adb = forward(1, GuestPortForwards::adb_port, 5555,
				 GuestPortForwards::tcp);
	require(launcher.change(nullptr, &adb, nullptr) == 0,
		"forwards that reserve no port take ADB's");
}

void portForwardsParse()
{
	std::string error;
	const auto both = uml::network::parse_port_forward("tcp+udp:8080:80", 3, error);
	require(both && both->id == 3 && both->host_port == 8080 &&
			both->guest_port == 80 &&
			both->protocols == (GuestPortForwards::tcp | GuestPortForwards::udp) &&
			both->enabled == 1 && both->external == 0,
		"a forward of both protocols parses");
	const auto tcp = uml::network::parse_port_forward("tcp:15555:5555", 1, error);
	require(tcp && tcp->protocols == GuestPortForwards::tcp &&
			tcp->host_port == 15555 && tcp->guest_port == 5555,
		"a TCP forward parses");
	for (const std::string_view bad :
	     {"", "tcp", "tcp:80", "sctp:80:80", "tcp:0:80", "tcp:80:65536",
	      "tcp:80:x", "udp:80:80:1"}) {
		error.clear();
		require(!uml::network::parse_port_forward(bad, 1, error) &&
				!error.empty(),
			"a malformed forward is refused");
	}
}

/* The table takes an inbound socket only while it runs, and holds a bounded
 * queue of them. */
void inboundSocketsWaitForTheProxy()
{
	auto peer = darwin_uml_hsock_address{.family = DARWIN_UML_HSOCK_INET,
					     .port = htons(40000)};
	HostSockets stopped;
	UniqueDescriptor first{::socket(AF_INET, SOCK_STREAM, 0)};
	require(stopped.queue_inbound(std::move(first), DARWIN_UML_HSOCK_STREAM,
				      peer, htons(80)) == -l::enodev,
		"a stopped table takes none");

	Run run;
	std::vector<int> taken;
	for (std::size_t index = 0; index < HostSockets::inbound_limit; ++index) {
		UniqueDescriptor socket{::socket(AF_INET, SOCK_DGRAM, 0)};
		const int id = run.sockets->queue_inbound(std::move(socket),
			DARWIN_UML_HSOCK_DGRAM, peer, htons(80));
		require(id > 0, "the queue takes sockets up to its limit");
		taken.push_back(id);
	}
	UniqueDescriptor extra{::socket(AF_INET, SOCK_DGRAM, 0)};
	require(run.sockets->queue_inbound(std::move(extra), DARWIN_UML_HSOCK_DGRAM,
					   peer, htons(80)) == -l::enobufs,
		"a full queue refuses");
	require(run.sockets->open_sockets() == HostSockets::inbound_limit,
		"a refused socket is not entered");
	const auto first_taken = run.proxy.next();
	require(first_taken.socket == taken.front() &&
			first_taken.type == DARWIN_UML_HSOCK_DGRAM &&
			first_taken.port == htons(80) &&
			first_taken.peer.port == htons(40000),
		"the proxy takes the oldest first, with its peer and port");
}

/* A served TCP forward hands each connection to the run's host sockets, from
 * the client, for the forward's guest port. */
void portForwardsCarryTcp()
{
	GuestPortForwards forwards;
	const auto port = free_port();
	const auto web = forward(1, port, 8080, GuestPortForwards::tcp);
	require(forwards.change(nullptr, &web, nullptr) == 0, "the forward is saved");
	require(refuses(port), "a forward is not served before the run serves it");
	forwards.serve(true);
	require(state_of(forwards, 1)->listening == 1, "the served forward listens");

	/* Between runs a connection is closed. */
	auto early = dial(port);
	require(ends(early.get()), "a connection between runs is closed");

	Run run;
	auto connection = dial(port);
	const auto inbound = run.proxy.next();
	const std::uint32_t address = htonl(INADDR_LOOPBACK);
	require(inbound.type == DARWIN_UML_HSOCK_STREAM &&
			inbound.port == htons(8080) &&
			inbound.peer.family == DARWIN_UML_HSOCK_INET &&
			inbound.peer.port == local_port(connection.get()) &&
			std::memcmp(inbound.peer.address, &address, 4) == 0,
		"the connection is queued from the client for the guest port");
	const int socket = inbound.socket;
	require(::write(connection.get(), "GET", 3) == 3, "the client writes");
	require(run.proxy.read(socket, 3) == "GET", "the proxy reads it");
	require(run.sockets->send(socket, "OK", 2, 0, nullptr) == 2,
		"the proxy answers");
	require(receive(connection.get(), 2) == "OK", "the client reads it");

	/* A change of the forward keeps the connection, which is the guest's. */
	const auto moved = forward(1, port, 8081, GuestPortForwards::tcp);
	require(forwards.change(&web, &moved, nullptr) == 0 &&
			state_of(forwards, 1)->listening == 1,
		"a change on the same port binds again");
	require(run.sockets->send(socket, "!", 1, 0, nullptr) == 1 &&
			receive(connection.get(), 1) == "!",
		"a connection outlives a change of its forward");
	auto second = dial(port);
	const auto next = run.proxy.next();
	require(next.port == htons(8081), "a new connection is for the new guest port");
	require(run.sockets->close(next.socket) == 0 && ends(second.get()),
		"the proxy's close ends it");

	forwards.enable(false);
	require(state_of(forwards, 1)->listening == 0 && refuses(port),
		"the switch for all closes the listener");
	forwards.enable(true);
	require(state_of(forwards, 1)->listening == 1, "and opens it again");
	forwards.serve(false);
	require(state_of(forwards, 1)->listening == 0 && refuses(port),
		"the end of serving closes the listener");
	require(run.sockets->close(socket) == 0 && ends(connection.get()),
		"the proxy's close ends the connection");
}

/* A served UDP forward gives each peer a datagram socket of its own and sends
 * the guest's answers back from the forward's port. */
void portForwardsCarryUdp()
{
	Run run;
	GuestPortForwards forwards;
	forwards.serve(true);
	const auto port = free_port();
	const auto game = forward(2, port, 27015, GuestPortForwards::udp);
	GuestPortForwardState detail{};
	require(forwards.change(nullptr, &game, &detail) == 0 && detail.listening == 1,
		"a forward added while serving binds at once");

	UniqueDescriptor client{::socket(AF_INET, SOCK_DGRAM, 0)};
	const auto to = loopback(port);
	const auto send = [&](std::string_view bytes) {
		return ::sendto(client.get(), bytes.data(), bytes.size(), 0,
				reinterpret_cast<const sockaddr *>(&to),
				sizeof(to)) == static_cast<ssize_t>(bytes.size());
	};
	const std::string large(4000, 'x');
	require(send("ping") && send(large), "the client sends datagrams");
	const auto inbound = run.proxy.next();
	require(inbound.type == DARWIN_UML_HSOCK_DGRAM &&
			inbound.port == htons(27015) &&
			inbound.peer.port == local_port(client.get()),
		"the peer's socket is queued from its own port");
	require(run.proxy.read(inbound.socket, 4) == "ping",
		"the proxy reads the first datagram whole");
	require(run.proxy.read(inbound.socket, large.size()) == large,
		"and a datagram past Darwin's local default whole");
	require(run.sockets->send(inbound.socket, "pong", 4, 0, nullptr) == 4,
		"the proxy answers");
	const auto answer = [&](std::string_view expected) {
		std::array<char, 16> bytes{};
		sockaddr_in from{};
		socklen_t length = sizeof(from);
		pollfd ready{.fd = client.get(), .events = POLLIN};
		return ::poll(&ready, 1, static_cast<int>(deadline.count())) == 1 &&
			::recvfrom(client.get(), bytes.data(), bytes.size(), 0,
				   reinterpret_cast<sockaddr *>(&from), &length) ==
				static_cast<ssize_t>(expected.size()) &&
			std::string_view{bytes.data(), expected.size()} == expected &&
			from.sin_port == htons(port);
	};
	require(answer("pong"), "the answer comes back from the forward's port");
	require(send("again") && run.proxy.read(inbound.socket, 5) == "again",
		"the peer keeps its socket");

	/* The proxy's flow ends (its idle time): the peer's next datagram
	 * comes on a new socket. */
	require(run.sockets->close(inbound.socket) == 0, "the proxy closes the flow");
	require(send("back"), "the peer sends again");
	const auto renewed = run.proxy.next();
	require(renewed.peer.port == inbound.peer.port &&
			run.proxy.read(renewed.socket, 4) == "back",
		"a new socket carries the datagram");
	require(run.sockets->send(renewed.socket, "hi", 2, 0, nullptr) == 2 &&
			answer("hi"),
		"and the answers");
	forwards.serve(false);
	std::array<char, 8> none{};
	long ended = -l::eagain;
	for (int attempt = 0; attempt < 50 && ended == -l::eagain; ++attempt) {
		ended = run.sockets->receive(renewed.socket, none.data(), none.size(),
					     0, nullptr, nullptr, nullptr);
		if (ended == -l::eagain)
			::usleep(20'000);
	}
	require(run.sockets->send(renewed.socket, "x", 1, 0, nullptr) < 0,
		"the end of serving ends the peer's socket");
}

/* A port another socket holds refuses the bind; a change keeps the forward
 * that was, and a turn-on is kept with its refusal for the check to retry. */
void portForwardsReportBusyPorts()
{
	GuestPortForwards forwards;
	forwards.serve(true);
	const auto busy_port = free_port();
	auto holder = hold(busy_port);
	GuestPortForwardState detail{};
	const auto added = forward(1, busy_port, 80, GuestPortForwards::tcp);
	require(forwards.change(nullptr, &added, &detail) == -EADDRINUSE &&
			detail.error == EADDRINUSE &&
			detail.failed_protocol == GuestPortForwards::tcp &&
			forwards.states().empty(),
		"an add on a busy port is refused and saves nothing");

	const auto port = free_port();
	const auto web = forward(1, port, 80, GuestPortForwards::tcp);
	require(forwards.change(nullptr, &web, nullptr) == 0, "a free port is served");
	const auto moved = forward(1, busy_port, 80, GuestPortForwards::tcp);
	require(forwards.change(&web, &moved, &detail) == -EADDRINUSE &&
			state_of(forwards, 1)->forward == web &&
			state_of(forwards, 1)->listening == 1,
		"a move onto a busy port keeps the forward listening where it was");

	const auto off = forward(2, busy_port, 81, GuestPortForwards::udp |
							 GuestPortForwards::tcp, false);
	require(forwards.change(nullptr, &off, nullptr) == 0,
		"a forward that is off saves without a bind");
	auto on = off;
	on.enabled = 1;
	require(forwards.change(&off, &on, &detail) == 0 &&
			detail.error == EADDRINUSE && detail.listening == 0,
		"a turn-on on a busy port is kept with its refusal");
	require(state_of(forwards, 2)->error == EADDRINUSE,
		"the state keeps the refusal");
	holder.reset();
	require(forwards.check() == 0 && state_of(forwards, 2)->listening == 1 &&
			state_of(forwards, 2)->error == 0,
		"the check binds it once the port is free");
}

/* The check after a suspension opens what iOS took, a UDP socket of every
 * interface included, which keeps its name. */
void portForwardsOutliveLostSockets()
{
	Run run;
	GuestPortForwards forwards;
	forwards.serve(true);
	const auto web_port = free_port();
	const auto web = forward(1, web_port, 80, GuestPortForwards::tcp);
	require(forwards.change(nullptr, &web, nullptr) == 0, "TCP is served");
	const auto game_port = free_port();
	auto game = forward(2, game_port, 27015, GuestPortForwards::udp);
	game.external = 1;
	require(forwards.change(nullptr, &game, nullptr) == 0, "UDP is served");
	if (!uml::testing::lose_internet_sockets())
		return;
	require(forwards.check() == 0 && state_of(forwards, 1)->listening == 1 &&
			state_of(forwards, 2)->listening == 1,
		"the check opens their sockets again");
	const auto connection = dial(web_port);
	require(run.proxy.next().port == htons(80), "a connection is handed in");
	UniqueDescriptor client{::socket(AF_INET, SOCK_DGRAM, 0)};
	const auto to = loopback(game_port);
	require(::sendto(client.get(), "ping", 4, 0,
			 reinterpret_cast<const sockaddr *>(&to), sizeof(to)) == 4 &&
			run.proxy.read(run.proxy.next().socket, 4) == "ping",
		"and so is a datagram");
}

/* A first free port below 1024 on the wildcard, or 0. */
std::uint16_t free_privileged_port()
{
	for (std::uint16_t port = 1023; port >= 900; --port) {
		UniqueDescriptor probe{::socket(AF_INET, SOCK_STREAM, 0)};
		sockaddr_in address{.sin_len = sizeof(sockaddr_in),
				    .sin_family = AF_INET, .sin_port = htons(port)};
		if (::bind(probe.get(), reinterpret_cast<sockaddr *>(&address),
			   sizeof(address)) == 0)
			return port;
	}
	return 0;
}

/* This machine's first IPv4 address off the loopback, if any. */
std::optional<in_addr> network_address()
{
	ifaddrs *interfaces = nullptr;
	if (::getifaddrs(&interfaces) != 0)
		return std::nullopt;
	std::optional<in_addr> found;
	for (auto *entry = interfaces; entry != nullptr; entry = entry->ifa_next) {
		if (entry->ifa_addr == nullptr || entry->ifa_addr->sa_family != AF_INET ||
		    (entry->ifa_flags & IFF_UP) == 0 ||
		    (entry->ifa_flags & IFF_LOOPBACK) != 0)
			continue;
		found = reinterpret_cast<const sockaddr_in *>(entry->ifa_addr)->sin_addr;
		break;
	}
	::freeifaddrs(interfaces);
	return found;
}

/* Darwin refuses an ordinary process a port below 1024 on the loopback and
 * gives it the wildcard: a forward for this device alone on such a port
 * listens there and turns away peers off the loopback. */
void portForwardsTakePrivilegedPortsForThisDevice()
{
	const auto port = free_privileged_port();
	if (port == 0)
		return;
	UniqueDescriptor probe{::socket(AF_INET, SOCK_STREAM, 0)};
	const auto loopback_address = loopback(port);
	const bool refused =
		::bind(probe.get(),
		       reinterpret_cast<const sockaddr *>(&loopback_address),
		       sizeof(loopback_address)) != 0 && errno == EACCES;
	probe.reset();

	Run run;
	GuestPortForwards forwards;
	forwards.serve(true);
	const auto web = forward(5, port, 8080, GuestPortForwards::tcp |
						      GuestPortForwards::udp);
	GuestPortForwardState detail{};
	require(forwards.change(nullptr, &web, &detail) == 0 && detail.error == 0 &&
			detail.listening == 1,
		"a forward for this device on a privileged port listens");
	auto connection = dial(port);
	const auto inbound = run.proxy.next();
	require(inbound.port == htons(8080), "a peer on the loopback reaches the guest");
	if (const auto outside = network_address(); refused && outside) {
		UniqueDescriptor stranger{::socket(AF_INET, SOCK_STREAM, 0)};
		sockaddr_in to{.sin_len = sizeof(sockaddr_in), .sin_family = AF_INET,
			       .sin_port = htons(port), .sin_addr = *outside};
		const bool reached =
			::connect(stranger.get(), reinterpret_cast<sockaddr *>(&to),
				  sizeof(to)) == 0;
		require(!reached || ends(stranger.get()),
			"a peer off the loopback is turned away");
		require(!run.proxy.queued_within(std::chrono::milliseconds{300}),
			"and queues nothing");
	}
	require(run.sockets->close(inbound.socket) == 0 && ends(connection.get()),
		"the proxy's close ends the connection");
	forwards.serve(false);
}

} // namespace

int main()
{
	/* The queue's limit of sockets at once, past a shell's 256. */
	rlimit files{};
	if (::getrlimit(RLIMIT_NOFILE, &files) == 0 && files.rlim_cur < 4096) {
		files.rlim_cur = std::min<rlim_t>(4096, files.rlim_max);
		(void)::setrlimit(RLIMIT_NOFILE, &files);
	}
	portForwardsKeepTheirRules();
	portForwardsParse();
	inboundSocketsWaitForTheProxy();
	portForwardsCarryTcp();
	portForwardsCarryUdp();
	portForwardsReportBusyPorts();
	portForwardsOutliveLostSockets();
	portForwardsTakePrivilegedPortsForThisDevice();
	return 0;
}
