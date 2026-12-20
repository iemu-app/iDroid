// SPDX-License-Identifier: GPL-2.0-or-later
//
// The host side of guest sockets: the table driven the way the guest kernel
// drives it (the notification descriptor, the open request, the connect's
// result, non-blocking reads and writes, the peer's end of stream and the
// close), the caller's descriptor on the other side, and the macOS
// launchers' loopback forward.

#include "guest_sockets/forwarder.hpp"
#include "guest_sockets/guest_sockets.hpp"
#include "host_sockets/translation.hpp"
#include "require.hpp"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>

#include <array>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <future>
#include <map>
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

} // namespace

int main()
{
	streamsCarryBothWaysAndEnd();
	refusalsReachTheCaller();
	errorsCloseAtOnce();
	datagramsStayWhole();
	fullBuffersPushBack();
	timeoutsLetTheSocketGo();
	stoppedSocketsRefuse();
	forwardsParse();
	forwardsReachTheActiveSockets();
	return 0;
}
