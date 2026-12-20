// SPDX-License-Identifier: GPL-2.0-or-later
//
// The host side of guest sockets: the table driven the way the guest kernel
// drives it (the notification descriptor, the open request, the connect's
// result, non-blocking reads and writes, the peer's end of stream and the
// close), the caller's descriptor on the other side, and the macOS
// launchers' loopback forward, and the application's port forwards.

#include "guest_sockets/forwarder.hpp"
#include "guest_sockets/guest_sockets.hpp"
#include "guest_sockets/port_forwards.hpp"
#include "host_sockets/translation.hpp"
#include "require.hpp"

#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <future>
#include <map>
#include <optional>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

namespace {

using uml::network::GuestSockets;
using uml::platform::UniqueDescriptor;
using uml::testing::require;
using uml::testing::requireSyscall;
namespace l = uml::network::host_sockets::linux_errno;

constexpr std::chrono::milliseconds deadline{5'000};

darwin_uml_hsock_address peer4(std::uint32_t address, std::uint16_t port)
{
	darwin_uml_hsock_address peer{};
	peer.family = DARWIN_UML_HSOCK_INET;
	peer.port = htons(port);
	const std::uint32_t value = htonl(address);
	std::memcpy(peer.address, &value, 4);
	return peer;
}

std::array<UniqueDescriptor, 2> pair(int type)
{
	std::array<int, 2> ends{-1, -1};
	requireSyscall(::socketpair(AF_UNIX, type, 0, ends.data()) == 0,
		"socketpair");
	return {UniqueDescriptor{ends[0]}, UniqueDescriptor{ends[1]}};
}

/* The kernel's view: events gathered from the notification descriptor. */
class Kernel final {
public:
	explicit Kernel(GuestSockets &sockets) : sockets_{sockets} {}

	/* Waits until `socket` reported any of `ready`, and forgets it. With
	 * socket 0, any socket's; returns the socket. */
	int wait(std::uint32_t ready, int socket = 0)
	{
		const auto until = std::chrono::steady_clock::now() + deadline;
		for (;;) {
			for (auto &[id, seen] : seen_)
				if ((socket == 0 || id == socket) && (seen & ready)) {
					seen &= ~ready;
					return id;
				}
			const auto left = std::chrono::duration_cast<
				std::chrono::milliseconds>(
				until - std::chrono::steady_clock::now());
			require(left.count() > 0, "an awaited event came");
			pollfd poll{.fd = sockets_.irq_fd(), .events = POLLIN};
			(void)::poll(&poll, 1, static_cast<int>(left.count()));
			drain();
		}
	}

	/* Whether `socket` reported any of `ready` within `wait`. */
	bool reported(int socket, std::uint32_t ready,
		      std::chrono::milliseconds wait)
	{
		pollfd poll{.fd = sockets_.irq_fd(), .events = POLLIN};
		(void)::poll(&poll, 1, static_cast<int>(wait.count()));
		drain();
		const auto found = seen_.find(socket);
		return found != seen_.end() && (found->second & ready) != 0;
	}

	/* Whether any socket reported any of `ready`, not yet awaited, within
	 * `wait`. */
	bool reported_any(std::uint32_t ready, std::chrono::milliseconds wait)
	{
		pollfd poll{.fd = sockets_.irq_fd(), .events = POLLIN};
		(void)::poll(&poll, 1, static_cast<int>(wait.count()));
		drain();
		return std::ranges::any_of(seen_, [=](const auto &entry) {
			return (entry.second & ready) != 0;
		});
	}

	void drain()
	{
		std::array<darwin_uml_hsock_event, 8> events{};
		for (;;) {
			const int count = sockets_.events(events.data(),
				static_cast<unsigned>(events.size()));
			require(count >= 0, "events are read");
			for (int index = 0; index < count; ++index)
				seen_[events[static_cast<std::size_t>(index)].socket] |=
					events[static_cast<std::size_t>(index)].ready;
			if (count < static_cast<int>(events.size()))
				return;
		}
	}

	/* Reads `count` bytes the host has for the peer. */
	std::string read(int socket, std::size_t count)
	{
		std::string bytes;
		while (bytes.size() < count) {
			std::array<char, 4096> chunk{};
			const long got = sockets_.read(socket, chunk.data(),
						       chunk.size());
			if (got == -l::eagain) {
				wait(DARWIN_UML_GSOCK_READABLE, socket);
				continue;
			}
			require(got > 0, "the host's bytes are read");
			bytes.append(chunk.data(), static_cast<std::size_t>(got));
		}
		return bytes;
	}

private:
	GuestSockets &sockets_;
	std::map<int, std::uint32_t> seen_;
};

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

/* Opens a guest socket as the kernel would, answering `result`; returns the
 * identifier and the caller's result. */
std::pair<int, int> open(GuestSockets &sockets, Kernel &kernel,
			 UniqueDescriptor host, std::uint32_t uid,
			 std::uint32_t type, int result)
{
	const auto peer = peer4(0x01010101, 443);
	auto caller = std::async(std::launch::async,
		[&sockets, host = std::move(host), uid, type, peer]() mutable {
			return sockets.connect(std::move(host), uid, type, peer,
					       deadline);
		});
	const int socket = kernel.wait(DARWIN_UML_GSOCK_OPEN);
	struct darwin_uml_gsock_request request{};
	require(sockets.request(socket, &request) == 0, "the request is read");
	require(request.uid == uid && request.type == type &&
			request.peer.family == DARWIN_UML_HSOCK_INET &&
			request.peer.port == peer.port &&
			std::memcmp(request.peer.address, peer.address, 4) == 0,
		"the request carries the user, the type and the peer");
	require(sockets.connected(socket, result) == 0,
		"the connect's end is taken");
	return {socket, caller.get()};
}

void streamsCarryBothWaysAndEnd()
{
	GuestSockets sockets;
	require(sockets.start() == 0, "guest sockets start");
	Kernel kernel{sockets};
	auto [app, host] = pair(SOCK_STREAM);
	const auto [socket, result] = open(sockets, kernel, std::move(host),
		10123, DARWIN_UML_HSOCK_STREAM, 0);
	require(result == 0, "the caller's connect succeeds");
	require(sockets.open_sockets() == 1, "the socket is open");

	require(::write(app.get(), "hello", 5) == 5, "the app writes");
	require(kernel.read(socket, 5) == "hello",
		"the kernel reads the app's bytes");
	require(sockets.write(socket, "world", 5) == 5, "the kernel writes");
	require(receive(app.get(), 5) == "world", "the app reads the peer's");

	/* The app's end of stream reaches the kernel as a read of 0. */
	require(::shutdown(app.get(), SHUT_WR) == 0, "the app shuts down");
	kernel.wait(DARWIN_UML_GSOCK_READABLE, socket);
	std::array<char, 16> chunk{};
	require(sockets.read(socket, chunk.data(), chunk.size()) == 0,
		"the app's end of stream reaches the kernel");
	/* The peer's end of stream reaches the app after what it sent. */
	require(sockets.write(socket, "late", 4) == 4, "the kernel writes");
	require(sockets.shutdown(socket) == 0, "the peer's end is passed on");
	require(receive(app.get(), 4) == "late", "the peer's bytes arrive first");
	require(ends(app.get()), "the app reads the peer's end of stream");
	require(sockets.open_sockets() == 1, "the socket stays until closed");
	require(sockets.end(socket, 0) == 0, "the kernel closes");
	require(sockets.open_sockets() == 0, "the close frees the socket");
	require(sockets.read(socket, chunk.data(), chunk.size()) ==
			-l::econnreset,
		"a closed socket is gone");
	sockets.stop();
}

void refusalsReachTheCaller()
{
	GuestSockets sockets;
	require(sockets.start() == 0, "guest sockets start");
	Kernel kernel{sockets};
	auto [app, host] = pair(SOCK_STREAM);
	const auto [socket, result] = open(sockets, kernel, std::move(host),
		10124, DARWIN_UML_HSOCK_STREAM, -l::eperm);
	require(result == -l::eperm, "the guest's refusal is the caller's");
	require(sockets.open_sockets() == 0, "a refused socket is gone");
	require(ends(app.get()), "the refused descriptor is closed");
	(void)socket;
	sockets.stop();
}

/* An inbound open names the host's peer and the guest's port, and no user;
 * the kernel's socket then carries bytes as any other. */
void inboundSocketsCarryTheirPeer()
{
	GuestSockets sockets;
	require(sockets.start() == 0, "guest sockets start");
	Kernel kernel{sockets};
	auto [app, host] = pair(SOCK_STREAM);
	const auto source = peer4(0xc0a80105, 40000);
	require(sockets.inbound(UniqueDescriptor{}, DARWIN_UML_HSOCK_STREAM, source,
				0, deadline) == -l::einval,
		"an inbound open names the guest's port");
	darwin_uml_hsock_address unnamed = source;
	unnamed.family = 0;
	require(sockets.inbound(UniqueDescriptor{}, DARWIN_UML_HSOCK_STREAM,
				unnamed, 80, deadline) == -l::eafnosupport,
		"and a peer of a known family");
	auto caller = std::async(std::launch::async,
		[&sockets, host = std::move(host), source]() mutable {
			return sockets.inbound(std::move(host),
					       DARWIN_UML_HSOCK_STREAM, source, 8080,
					       deadline);
		});
	const int socket = kernel.wait(DARWIN_UML_GSOCK_OPEN);
	struct darwin_uml_gsock_request request{};
	require(sockets.request(socket, &request) == 0 &&
			request.flags == DARWIN_UML_GSOCK_INBOUND &&
			request.uid == 0 &&
			request.type == DARWIN_UML_HSOCK_STREAM &&
			request.peer.family == DARWIN_UML_HSOCK_INET &&
			request.peer.port == htons(8080) &&
			request.source.family == DARWIN_UML_HSOCK_INET &&
			request.source.port == source.port &&
			std::memcmp(request.source.address, source.address, 4) == 0,
		"the request carries the peer and the guest's port");
	require(sockets.connected(socket, 0) == 0 && caller.get() == 0,
		"the guest takes the connection");
	require(::write(app.get(), "in", 2) == 2 && kernel.read(socket, 2) == "in",
		"the peer's bytes reach the guest");
	require(sockets.end(socket, 0) == 0 && ends(app.get()),
		"the guest's close ends the connection");
	sockets.stop();
}

void errorsCloseAtOnce()
{
	GuestSockets sockets;
	require(sockets.start() == 0, "guest sockets start");
	Kernel kernel{sockets};
	auto [app, host] = pair(SOCK_STREAM);
	const auto [socket, result] = open(sockets, kernel, std::move(host),
		10125, DARWIN_UML_HSOCK_STREAM, 0);
	require(result == 0, "the caller's connect succeeds");
	require(sockets.end(socket, -l::econnreset) == 0, "the guest resets");
	require(sockets.open_sockets() == 0, "a broken socket is gone");
	require(ends(app.get()), "a broken socket closes the descriptor");
	sockets.stop();
}

void datagramsStayWhole()
{
	GuestSockets sockets;
	require(sockets.start() == 0, "guest sockets start");
	Kernel kernel{sockets};
	auto [app, host] = pair(SOCK_DGRAM);
	const auto [socket, result] = open(sockets, kernel, std::move(host),
		10126, DARWIN_UML_HSOCK_DGRAM, 0);
	require(result == 0, "the caller's connect succeeds");
	require(::send(app.get(), "one", 3, 0) == 3 &&
			::send(app.get(), "three", 5, 0) == 5,
		"the app sends two datagrams");
	std::array<char, 64> chunk{};
	kernel.wait(DARWIN_UML_GSOCK_READABLE, socket);
	long got = sockets.read(socket, chunk.data(), chunk.size());
	if (got == -l::eagain) {
		kernel.wait(DARWIN_UML_GSOCK_READABLE, socket);
		got = sockets.read(socket, chunk.data(), chunk.size());
	}
	require(got == 3 && std::string_view(chunk.data(), 3) == "one",
		"the first datagram is read whole");
	got = sockets.read(socket, chunk.data(), chunk.size());
	if (got == -l::eagain) {
		kernel.wait(DARWIN_UML_GSOCK_READABLE, socket);
		got = sockets.read(socket, chunk.data(), chunk.size());
	}
	require(got == 5 && std::string_view(chunk.data(), 5) == "three",
		"the second datagram is read on its own");
	require(sockets.write(socket, "answer", 6) == 6, "the kernel sends");
	require(::recv(app.get(), chunk.data(), chunk.size(), 0) == 6,
		"the app receives one datagram");

	app.reset();
	kernel.wait(DARWIN_UML_GSOCK_HANGUP, socket);
	require(sockets.end(socket, 0) == 0, "the kernel closes on the hangup");
	require(sockets.open_sockets() == 0, "the closed socket is gone");
	sockets.stop();
}

void fullBuffersPushBack()
{
	GuestSockets sockets;
	require(sockets.start() == 0, "guest sockets start");
	Kernel kernel{sockets};
	auto [app, host] = pair(SOCK_STREAM);
	const auto [socket, result] = open(sockets, kernel, std::move(host),
		10127, DARWIN_UML_HSOCK_STREAM, 0);
	require(result == 0, "the caller's connect succeeds");
	const std::vector<char> block(64 * 1024, 'x');
	std::size_t written = 0;
	long wrote = 0;
	while ((wrote = sockets.write(socket, block.data(), block.size())) > 0)
		written += static_cast<std::size_t>(wrote);
	require(wrote == -l::eagain, "a full host side asks the kernel to wait");
	require(written >= GuestSockets::buffer_limit,
		"the host holds its buffer before it pushes back");
	require(receive(app.get(), written).size() == written,
		"the app reads all the kernel wrote");
	kernel.wait(DARWIN_UML_GSOCK_WRITABLE, socket);
	require(sockets.write(socket, "x", 1) == 1, "the kernel writes again");
	require(sockets.end(socket, 0) == 0, "the kernel closes");
	require(receive(app.get(), 1) == "x", "the last byte is written first");
	require(sockets.open_sockets() == 0, "the closed socket is gone");
	sockets.stop();
}

void timeoutsLetTheSocketGo()
{
	GuestSockets sockets;
	require(sockets.start() == 0, "guest sockets start");
	Kernel kernel{sockets};
	const auto peer = peer4(0x01010101, 80);

	/* Before the kernel asked: the request disappears. */
	auto [app, host] = pair(SOCK_STREAM);
	require(sockets.connect(std::move(host), 10128,
				DARWIN_UML_HSOCK_STREAM, peer,
				std::chrono::milliseconds{50}) == -l::etimedout,
		"an unanswered open times out");
	const int first = kernel.wait(DARWIN_UML_GSOCK_OPEN);
	struct darwin_uml_gsock_request request{};
	require(sockets.request(first, &request) == -l::enoent,
		"the kernel finds the request given up");
	require(sockets.open_sockets() == 0, "nothing is left");

	/* After it asked: a hangup follows, and its close frees the socket. */
	auto [app2, host2] = pair(SOCK_STREAM);
	auto caller = std::async(std::launch::async,
		[&sockets, host = std::move(host2), peer]() mutable {
			return sockets.connect(std::move(host), 10129,
					       DARWIN_UML_HSOCK_STREAM, peer,
					       std::chrono::milliseconds{200});
		});
	const int second = kernel.wait(DARWIN_UML_GSOCK_OPEN);
	require(sockets.request(second, &request) == 0, "the request is read");
	require(caller.get() == -l::etimedout, "a slow connect times out");
	kernel.wait(DARWIN_UML_GSOCK_HANGUP, second);
	require(sockets.connected(second, 0) == 0,
		"a late connect is taken quietly");
	require(sockets.open_sockets() == 1, "it waits for the close");
	require(sockets.end(second, 0) == 0, "the kernel closes on the hangup");
	require(sockets.open_sockets() == 0, "nothing is left");
	sockets.stop();
}

void stoppedSocketsRefuse()
{
	GuestSockets sockets;
	auto [app, host] = pair(SOCK_STREAM);
	require(sockets.connect(std::move(host), 1, DARWIN_UML_HSOCK_STREAM,
				peer4(0x01010101, 80), deadline) == -l::enodev,
		"guest sockets that never started refuse");

	require(sockets.start() == 0, "guest sockets start");
	Kernel kernel{sockets};
	auto [app2, host2] = pair(SOCK_STREAM);
	auto caller = std::async(std::launch::async,
		[&sockets, host = std::move(host2)]() mutable {
			return sockets.connect(std::move(host), 1,
					       DARWIN_UML_HSOCK_STREAM,
					       peer4(0x01010101, 80), deadline);
		});
	(void)kernel.wait(DARWIN_UML_GSOCK_OPEN);
	sockets.stop();
	require(caller.get() == -l::econnaborted,
		"a stop aborts a waiting connect");
	auto [app3, host3] = pair(SOCK_STREAM);
	require(sockets.connect(std::move(host3), 1, DARWIN_UML_HSOCK_DGRAM,
				peer4(0x01010101, 53), deadline) == -l::enodev,
		"stopped guest sockets refuse");
}

void forwardsParse()
{
	std::string error;
	const auto forward = uml::network::parse_guest_socket_forward(
		"18080,10061,1.1.1.1,80", error);
	require(forward && forward->host_port == 18080 &&
			forward->uid == 10061 &&
			forward->peer.family == DARWIN_UML_HSOCK_INET &&
			forward->peer.port == htons(80) &&
			forward->peer.address[0] == 1 &&
			forward->peer.address[3] == 1,
		"an IPv4 forward parses");
	const auto six = uml::network::parse_guest_socket_forward(
		"18081,0,2606:4700::1111,443", error);
	require(six && six->peer.family == DARWIN_UML_HSOCK_INET6 &&
			six->peer.port == htons(443) &&
			six->peer.address[0] == 0x26,
		"an IPv6 forward parses");
	for (const std::string_view bad :
	     {"", "18080,10061,1.1.1.1", "0,1,1.1.1.1,80",
	      "18080,x,1.1.1.1,80", "18080,1,1.1.1.1,0",
	      "18080,1,1.1.1.1,65536", "18080,1,example.com,80",
	      "18080,1,1.1.1.1,80,1", "70000,1,1.1.1.1,80"}) {
		error.clear();
		require(!uml::network::parse_guest_socket_forward(bad, error) &&
				!error.empty(),
			"a malformed forward is refused");
	}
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

UniqueDescriptor dial(std::uint16_t port)
{
	UniqueDescriptor connection{::socket(AF_INET, SOCK_STREAM, 0)};
	sockaddr_in address{.sin_len = sizeof(sockaddr_in),
			    .sin_family = AF_INET,
			    .sin_port = htons(port)};
	address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	requireSyscall(::connect(connection.get(),
				 reinterpret_cast<sockaddr *>(&address),
				 sizeof(address)) == 0,
		"the forward's port takes a connection");
	return connection;
}

void forwardsReachTheActiveSockets()
{
	auto sockets = std::make_shared<GuestSockets>();
	require(sockets->start() == 0, "guest sockets start");
	Kernel kernel{*sockets};
	std::string error;
	const auto port = free_port();
	auto forward = uml::network::parse_guest_socket_forward(
		std::to_string(port) + ",10130,192.0.2.1,8080", error);
	require(forward.has_value(), "the forward parses");
	uml::network::GuestSocketForwarder forwarder{{*forward}};

	/* Between runs a connection is closed. */
	auto early = dial(port);
	require(ends(early.get()), "a connection between runs is closed");

	GuestSockets::publish(sockets);
	auto connection = dial(port);
	const int socket = kernel.wait(DARWIN_UML_GSOCK_OPEN);
	struct darwin_uml_gsock_request request{};
	require(sockets->request(socket, &request) == 0 &&
			request.uid == 10130 &&
			request.type == DARWIN_UML_HSOCK_STREAM &&
			request.peer.port == htons(8080),
		"the forward opens a guest socket of its user");
	require(sockets->connected(socket, 0) == 0, "the guest connects");
	require(::write(connection.get(), "GET", 3) == 3, "the client writes");
	require(kernel.read(socket, 3) == "GET", "the guest socket reads it");
	require(sockets->write(socket, "OK", 2) == 2, "the guest answers");
	require(receive(connection.get(), 2) == "OK", "the client reads it");
	require(sockets->end(socket, 0) == 0, "the guest closes");
	require(ends(connection.get()), "the client sees the close");
	GuestSockets::publish(nullptr);
	sockets->stop();
}


using uml::network::GuestPortForward;
using uml::network::GuestPortForwards;
using uml::network::GuestPortForwardState;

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

bool refuses(std::uint16_t port)
{
	UniqueDescriptor connection{::socket(AF_INET, SOCK_STREAM, 0)};
	sockaddr_in address{.sin_len = sizeof(sockaddr_in),
			    .sin_family = AF_INET,
			    .sin_port = htons(port)};
	address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	return ::connect(connection.get(), reinterpret_cast<sockaddr *>(&address),
			 sizeof(address)) != 0 &&
		errno == ECONNREFUSED;
}

UniqueDescriptor hold(std::uint16_t port)
{
	UniqueDescriptor holder{::socket(AF_INET, SOCK_STREAM, 0)};
	sockaddr_in address{.sin_len = sizeof(sockaddr_in),
			    .sin_family = AF_INET,
			    .sin_port = htons(port)};
	address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	requireSyscall(::bind(holder.get(), reinterpret_cast<sockaddr *>(&address),
			      sizeof(address)) == 0 &&
			       ::listen(holder.get(), 1) == 0,
		"another socket holds the port");
	return holder;
}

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
	      forward(2, GuestPortForwards::reserved_port, 5555,
		      GuestPortForwards::tcp)})
		require(forwards.change(nullptr, &bad, nullptr) == -EINVAL,
			"a malformed forward is refused");
	const auto adb_udp = forward(3, GuestPortForwards::reserved_port, 5555,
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

/* A served TCP forward hands each connection to the run's guest sockets as an
 * inbound socket from the client, to the forward's guest port. */
void portForwardsCarryTcp()
{
	auto sockets = std::make_shared<GuestSockets>();
	require(sockets->start() == 0, "guest sockets start");
	Kernel kernel{*sockets};
	GuestSockets::publish(sockets);
	GuestPortForwards forwards;
	const auto port = free_port();
	const auto web = forward(1, port, 8080, GuestPortForwards::tcp);
	require(forwards.change(nullptr, &web, nullptr) == 0, "the forward is saved");
	require(refuses(port), "a forward is not served before the run serves it");
	forwards.serve(true);
	require(state_of(forwards, 1)->listening == 1, "the served forward listens");

	auto connection = dial(port);
	const int socket = kernel.wait(DARWIN_UML_GSOCK_OPEN);
	struct darwin_uml_gsock_request request{};
	const std::uint32_t loopback = htonl(INADDR_LOOPBACK);
	require(sockets->request(socket, &request) == 0 &&
			request.flags == DARWIN_UML_GSOCK_INBOUND &&
			request.type == DARWIN_UML_HSOCK_STREAM &&
			request.peer.port == htons(8080) &&
			request.source.family == DARWIN_UML_HSOCK_INET &&
			request.source.port == local_port(connection.get()) &&
			std::memcmp(request.source.address, &loopback, 4) == 0,
		"the connection enters the guest from the client to the guest port");
	require(sockets->connected(socket, 0) == 0, "the guest connects");
	require(::write(connection.get(), "GET", 3) == 3, "the client writes");
	require(kernel.read(socket, 3) == "GET", "the guest socket reads it");
	require(sockets->write(socket, "OK", 2) == 2, "the guest answers");
	require(receive(connection.get(), 2) == "OK", "the client reads it");

	/* A change of the forward keeps the connection, which is the guest's. */
	const auto moved = forward(1, port, 8081, GuestPortForwards::tcp);
	require(forwards.change(&web, &moved, nullptr) == 0 &&
			state_of(forwards, 1)->listening == 1,
		"a change on the same port binds again");
	require(sockets->write(socket, "!", 1) == 1 &&
			receive(connection.get(), 1) == "!",
		"a connection outlives a change of its forward");
	auto second = dial(port);
	const int next = kernel.wait(DARWIN_UML_GSOCK_OPEN);
	require(sockets->request(next, &request) == 0 &&
			request.peer.port == htons(8081),
		"a new connection reaches the new guest port");
	require(sockets->connected(next, -l::econnrefused) == 0,
		"the guest refuses it");
	require(ends(second.get()), "a refused connection is closed");

	forwards.enable(false);
	require(state_of(forwards, 1)->listening == 0 && refuses(port),
		"the switch for all closes the listener");
	forwards.enable(true);
	require(state_of(forwards, 1)->listening == 1, "and opens it again");
	forwards.serve(false);
	require(state_of(forwards, 1)->listening == 0 && refuses(port),
		"the end of serving closes the listener");
	require(sockets->end(socket, 0) == 0 && ends(connection.get()),
		"the guest's close ends the connection");
	GuestSockets::publish(nullptr);
	sockets->stop();
}

/* A served UDP forward gives each peer a guest socket of its own and sends
 * the guest's answers back from the forward's port. */
void portForwardsCarryUdp()
{
	auto sockets = std::make_shared<GuestSockets>();
	require(sockets->start() == 0, "guest sockets start");
	Kernel kernel{*sockets};
	GuestSockets::publish(sockets);
	GuestPortForwards forwards;
	forwards.serve(true);
	const auto port = free_port();
	const auto game = forward(2, port, 27015, GuestPortForwards::udp);
	GuestPortForwardState detail{};
	require(forwards.change(nullptr, &game, &detail) == 0 && detail.listening == 1,
		"a forward added while serving binds at once");

	UniqueDescriptor client{::socket(AF_INET, SOCK_DGRAM, 0)};
	sockaddr_in to{.sin_len = sizeof(sockaddr_in), .sin_family = AF_INET,
		       .sin_port = htons(port)};
	to.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	const std::string large(4000, 'x');
	require(::sendto(client.get(), "ping", 4, 0,
			 reinterpret_cast<sockaddr *>(&to), sizeof(to)) == 4 &&
			::sendto(client.get(), large.data(), large.size(), 0,
				 reinterpret_cast<sockaddr *>(&to),
				 sizeof(to)) == static_cast<ssize_t>(large.size()),
		"the client sends datagrams");
	const int socket = kernel.wait(DARWIN_UML_GSOCK_OPEN);
	struct darwin_uml_gsock_request request{};
	require(sockets->request(socket, &request) == 0 &&
			request.flags == DARWIN_UML_GSOCK_INBOUND &&
			request.type == DARWIN_UML_HSOCK_DGRAM &&
			request.peer.port == htons(27015) &&
			request.source.port == local_port(client.get()),
		"the peer opens an inbound datagram socket from its own port");
	require(sockets->connected(socket, 0) == 0, "the guest connects");
	require(kernel.read(socket, 4) == "ping", "the guest reads the first datagram whole");
	require(kernel.read(socket, large.size()) == large,
		"and a datagram past Darwin's local default whole");
	require(sockets->write(socket, "pong", 4) == 4, "the guest answers");
	std::array<char, 16> answer{};
	sockaddr_in from{};
	socklen_t length = sizeof(from);
	pollfd ready{.fd = client.get(), .events = POLLIN};
	require(::poll(&ready, 1, static_cast<int>(deadline.count())) == 1 &&
			::recvfrom(client.get(), answer.data(), answer.size(), 0,
				   reinterpret_cast<sockaddr *>(&from), &length) == 4 &&
			std::string_view{answer.data(), 4} == "pong" &&
			from.sin_port == htons(port),
		"the answer comes back from the forward's port");
	require(::sendto(client.get(), "again", 5, 0,
			 reinterpret_cast<sockaddr *>(&to), sizeof(to)) == 5 &&
			kernel.read(socket, 5) == "again",
		"the peer keeps its guest socket");
	forwards.serve(false);
	require(kernel.reported(socket, DARWIN_UML_GSOCK_HANGUP,
				std::chrono::milliseconds{3'000}),
		"the end of serving ends the peer's guest socket");
	GuestSockets::publish(nullptr);
	sockets->stop();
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

} // namespace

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
	sockaddr_in loopback_address{.sin_len = sizeof(sockaddr_in),
				     .sin_family = AF_INET, .sin_port = htons(port)};
	loopback_address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	const bool refused =
		::bind(probe.get(), reinterpret_cast<sockaddr *>(&loopback_address),
		       sizeof(loopback_address)) != 0 && errno == EACCES;
	probe.reset();

	auto sockets = std::make_shared<GuestSockets>();
	require(sockets->start() == 0, "guest sockets start");
	Kernel kernel{*sockets};
	GuestSockets::publish(sockets);
	GuestPortForwards forwards;
	forwards.serve(true);
	const auto web = forward(5, port, 8080, GuestPortForwards::tcp |
						      GuestPortForwards::udp);
	GuestPortForwardState detail{};
	require(forwards.change(nullptr, &web, &detail) == 0 && detail.error == 0 &&
			detail.listening == 1,
		"a forward for this device on a privileged port listens");
	auto connection = dial(port);
	const int socket = kernel.wait(DARWIN_UML_GSOCK_OPEN);
	struct darwin_uml_gsock_request request{};
	require(sockets->request(socket, &request) == 0 &&
			request.peer.port == htons(8080),
		"a peer on the loopback reaches the guest");
	require(sockets->connected(socket, 0) == 0, "the guest connects");
	if (const auto outside = network_address(); refused && outside) {
		UniqueDescriptor stranger{::socket(AF_INET, SOCK_STREAM, 0)};
		sockaddr_in to{.sin_len = sizeof(sockaddr_in), .sin_family = AF_INET,
			       .sin_port = htons(port), .sin_addr = *outside};
		const bool reached =
			::connect(stranger.get(), reinterpret_cast<sockaddr *>(&to),
				  sizeof(to)) == 0;
		require(!reached || ends(stranger.get()),
			"a peer off the loopback is turned away");
		require(!kernel.reported_any(DARWIN_UML_GSOCK_OPEN,
					     std::chrono::milliseconds{300}),
			"and opens no guest socket");
	}
	require(sockets->end(socket, 0) == 0 && ends(connection.get()),
		"the guest's close ends the connection");
	forwards.serve(false);
	GuestSockets::publish(nullptr);
	sockets->stop();
}

int main()
{
	streamsCarryBothWaysAndEnd();
	refusalsReachTheCaller();
	inboundSocketsCarryTheirPeer();
	errorsCloseAtOnce();
	datagramsStayWhole();
	fullBuffersPushBack();
	timeoutsLetTheSocketGo();
	stoppedSocketsRefuse();
	forwardsParse();
	forwardsReachTheActiveSockets();
	portForwardsKeepTheirRules();
	portForwardsCarryTcp();
	portForwardsCarryUdp();
	portForwardsReportBusyPorts();
	portForwardsTakePrivilegedPortsForThisDevice();
	return 0;
}
