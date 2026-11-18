// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "uml_darwin_network.h"

#include <sys/socket.h>

#include <cstddef>
#include <cstdint>
#include <optional>
#include <span>

/* Conversions between the bridge's neutral values and Darwin's. Pure
 * functions, so a unit test checks them without a socket. */
namespace uml::network::host_sockets {

/* Linux's errno values, which every bridge result carries. */
namespace linux_errno {
inline constexpr int eperm = 1;
inline constexpr int enoent = 2;
inline constexpr int e2big = 7;
inline constexpr int eintr = 4;
inline constexpr int eio = 5;
inline constexpr int ebadf = 9;
inline constexpr int eagain = 11;
inline constexpr int enomem = 12;
inline constexpr int eacces = 13;
inline constexpr int efault = 14;
inline constexpr int ebusy = 16;
inline constexpr int eexist = 17;
inline constexpr int exdev = 18;
inline constexpr int enodev = 19;
inline constexpr int enotdir = 20;
inline constexpr int eisdir = 21;
inline constexpr int einval = 22;
inline constexpr int emfile = 24;
inline constexpr int enfile = 23;
inline constexpr int etxtbsy = 26;
inline constexpr int efbig = 27;
inline constexpr int enospc = 28;
inline constexpr int espipe = 29;
inline constexpr int erofs = 30;
inline constexpr int emlink = 31;
inline constexpr int epipe = 32;
inline constexpr int erange = 34;
inline constexpr int enametoolong = 36;
inline constexpr int enosys = 38;
inline constexpr int enotempty = 39;
inline constexpr int eloop = 40;
inline constexpr int enodata = 61;
inline constexpr int enonet = 64;
inline constexpr int eproto = 71;
inline constexpr int eoverflow = 75;
inline constexpr int eilseq = 84;
inline constexpr int enotsock = 88;
inline constexpr int edestaddrreq = 89;
inline constexpr int emsgsize = 90;
inline constexpr int eprototype = 91;
inline constexpr int enoprotoopt = 92;
inline constexpr int eprotonosupport = 93;
inline constexpr int eopnotsupp = 95;
inline constexpr int eafnosupport = 97;
inline constexpr int eaddrinuse = 98;
inline constexpr int eaddrnotavail = 99;
inline constexpr int enetdown = 100;
inline constexpr int enetunreach = 101;
inline constexpr int enetreset = 102;
inline constexpr int econnaborted = 103;
inline constexpr int econnreset = 104;
inline constexpr int enobufs = 105;
inline constexpr int eisconn = 106;
inline constexpr int enotconn = 107;
inline constexpr int eshutdown = 108;
inline constexpr int etimedout = 110;
inline constexpr int econnrefused = 111;
inline constexpr int ehostdown = 112;
inline constexpr int ehostunreach = 113;
inline constexpr int ealready = 114;
inline constexpr int einprogress = 115;
inline constexpr int estale = 116;
inline constexpr int edquot = 122;
} // namespace linux_errno

/* The Linux errno for a Darwin errno; EIO for one with no counterpart. */
[[nodiscard]] int linux_errno_from_darwin(int darwin_errno) noexcept;

/* A Darwin socket address for a neutral one, or nothing when the family is
 * unknown. `length` receives the address's size. */
[[nodiscard]] bool darwin_address(const darwin_uml_hsock_address &address,
				  sockaddr_storage &storage,
				  socklen_t &length) noexcept;
/* The neutral address for a Darwin one; family 0 for anything else. */
[[nodiscard]] darwin_uml_hsock_address neutral_address(
	const sockaddr *address, socklen_t length) noexcept;

struct DarwinOption final {
	int level{};
	int name{};
};
/* The Darwin level and name of a neutral option, or nothing. */
[[nodiscard]] std::optional<DarwinOption> darwin_option(int option) noexcept;

/* Darwin message flags for neutral ones; unknown bits are refused. */
[[nodiscard]] std::optional<int> darwin_message_flags(unsigned int flags) noexcept;

/* Whether `address` is a wildcard (0.0.0.0 or ::). */
[[nodiscard]] bool is_wildcard(const darwin_uml_hsock_address &address) noexcept;

/* The Internet checksum of `bytes` (RFC 1071), in network byte order. */
[[nodiscard]] std::uint16_t internet_checksum(
	std::span<const std::uint8_t> bytes) noexcept;

/*
 * What one datagram a Darwin ICMP socket received is to the guest socket
 * whose echo identifier is `identifier` (network byte order). Darwin hands
 * every ICMP socket every ICMP message, an IPv4 one with its IP header, so
 * the host demultiplexes as Linux's ping sockets do.
 */
struct IcmpClassification final {
	enum class Kind { foreign, reply, error };
	Kind kind{Kind::foreign};
	/* A reply's ICMP message, or an error's quoted ICMP header. */
	std::size_t offset{};
	/* For an error: everything but the offender, which the caller has. */
	darwin_uml_hsock_error error{};
	/* Whether Linux reports the error to a socket without IP_RECVERR. */
	bool fatal{};
};
[[nodiscard]] IcmpClassification classify_icmp(
	std::span<const std::uint8_t> datagram, bool icmp6,
	std::uint16_t identifier) noexcept;

} // namespace uml::network::host_sockets
