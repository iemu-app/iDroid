// SPDX-License-Identifier: GPL-2.0-or-later
#include "protocol.hpp"
#include "require.hpp"
#include "service.hpp"
#include "sessions.hpp"

#include <array>
#include <atomic>
#include <cerrno>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <exception>
#include <numbers>
#include <sys/socket.h>
#include <thread>
#include <unistd.h>
#include <vector>

/* The host end of the guest's AAC components: what the guest's requests
 * answer, a connection served over a socketpair the way the vsock device
 * hands one over, and the dialling service's retries and stop. */

namespace {
using namespace uml::audio_codec;
using protocol::Header;
using protocol::Operation;
using uml::testing::require;

std::vector<std::uint8_t> words(std::initializer_list<std::uint32_t> values)
{
    std::vector<std::uint8_t> out;
    for (const auto value : values) protocol::putWord(out, value);
    return out;
}

std::vector<std::uint8_t> tone(std::uint32_t rate, std::uint32_t channels, std::uint32_t frames)
{
    std::vector<std::uint8_t> out;
    for (std::uint32_t frame = 0; frame < frames; ++frame) {
        const auto sample = static_cast<std::int16_t>(
            6000 * std::sin(2 * std::numbers::pi * 1000.0 * frame / rate));
        for (std::uint32_t channel = 0; channel < channels; ++channel) {
            out.push_back(static_cast<std::uint8_t>(sample & 0xff));
            out.push_back(static_cast<std::uint8_t>((sample >> 8) & 0xff));
        }
    }
    return out;
}

Header request(Operation operation, std::uint32_t session, std::size_t size, std::uint16_t flags = 0)
{
    Header header;
    header.operation = operation;
    header.session = session;
    header.size = static_cast<std::uint32_t>(size);
    header.flags = flags;
    return header;
}

std::vector<std::vector<std::uint8_t>> unitsOf(const std::vector<std::uint8_t>& payload)
{
    std::vector<std::vector<std::uint8_t>> units;
    for (std::size_t at = 0; at < payload.size();) {
        require(at + 4 <= payload.size(), "a unit has its size");
        const auto size = protocol::word(payload, at);
        require(at + 4 + size <= payload.size(), "and its bytes");
        units.emplace_back(payload.begin() + std::ptrdiff_t(at + 4), payload.begin() + std::ptrdiff_t(at + 4 + size));
        at += 4 + size;
    }
    return units;
}

void headers()
{
    Header header = request(Operation::encode, 7, 300, protocol::endOfStream);
    header.status = -EBADMSG;
    const auto bytes = protocol::encodeHeader(header);
    require(bytes.size() == protocol::headerSize, "a header is 16 bytes");
    const auto back = protocol::decodeHeader(bytes);
    require(back && back->size == 300 && back->operation == Operation::encode, "it reads back");
    require(back->flags == protocol::endOfStream && back->session == 7 && back->status == -EBADMSG, "all of it");
    auto huge = bytes;
    huge[3] = 0x7f;
    require(!protocol::decodeHeader(huge), "a payload over the limit is refused");
}

/* Encode a second of a tone in one session, decode it in another. */
void sessions()
{
    Sessions sessions;
    const auto open = sessions.handle(request(Operation::openEncoder, 1, 16), words({2, 44100, 2, 128000}));
    require(open.header.status == 0 && open.header.session == 1, "the encoder opens");
    require(protocol::word(open.payload, 0) == 1024, "with LC's packet");
    const std::vector<std::uint8_t> config(open.payload.begin() + 8, open.payload.end());
    require(!config.empty(), "and its config");

    const auto pcm = tone(44100, 2, 44100);
    const auto first = sessions.handle(request(Operation::encode, 1, 40000), {pcm.data(), 40000});
    require(first.header.status == 0, "the encoder takes input");
    const auto last = sessions.handle(request(Operation::encode, 1, pcm.size() - 40000, protocol::endOfStream),
        {pcm.data() + 40000, pcm.size() - 40000});
    require(last.header.status == 0, "and the rest at the end");
    auto units = unitsOf(first.payload);
    const auto rest = unitsOf(last.payload);
    units.insert(units.end(), rest.begin(), rest.end());
    require(units.size() >= 44100 / 1024, "the units cover the second");

    const auto decoder = sessions.handle(request(Operation::openDecoder, 2, config.size()), config);
    require(decoder.header.status == 0, "a decoder opens from the config");
    require(protocol::word(decoder.payload, 0) == 44100 && protocol::word(decoder.payload, 4) == 2, "44.1 kHz stereo");
    require(sessions.open() == 2, "two sessions");
    std::size_t bytes = 0;
    for (const auto& unit : units) {
        const auto reply = sessions.handle(request(Operation::decode, 2, unit.size()), unit);
        require(reply.header.status == 0, "a unit decodes");
        require(protocol::word(reply.payload, 0) == 44100 && protocol::word(reply.payload, 4) == 2, "in the format");
        bytes += reply.payload.size() - 8;
    }
    require(bytes == units.size() * 1024 * 4, "a packet of frames per unit");

    require(sessions.handle(request(Operation::reset, 2, 0), {}).header.status == 0, "a decoder resets");
    require(sessions.handle(request(Operation::close, 1, 0), {}).header.status == 0, "the encoder closes");
    require(sessions.handle(request(Operation::encode, 1, 4), {pcm.data(), 4}).header.status == -ENOENT,
        "a closed session is gone");
    require(sessions.handle(request(Operation::decode, 9, 4), {pcm.data(), 4}).header.status == -ENOENT,
        "an unknown one too");
    const std::uint8_t garbage[] {0xff, 0xff};
    require(sessions.handle(request(Operation::openDecoder, 3, 2), garbage).header.status == -EOPNOTSUPP,
        "a stream the host cannot decode is refused");
    require(sessions.handle(request(Operation::openEncoder, 4, 3), garbage).header.status == -EINVAL,
        "a short request is refused");
    require(sessions.handle(request(Operation::encode, 2, 3), {pcm.data(), 3}).header.status == -ENOENT,
        "a decoder does not encode");
    require(sessions.handle(request(static_cast<Operation>(99), 2, 0), {}).header.status == -EINVAL,
        "an unknown operation is refused");
}

bool sendMessage(int descriptor, const Header& header, std::span<const std::uint8_t> payload)
{
    auto bytes = protocol::encodeHeader(header);
    bytes.insert(bytes.end(), payload.begin(), payload.end());
    return ::send(descriptor, bytes.data(), bytes.size(), 0) == ssize_t(bytes.size());
}

bool receiveAll(int descriptor, std::uint8_t* data, std::size_t size)
{
    for (std::size_t done = 0; done < size;) {
        const ssize_t got = ::recv(descriptor, data + done, size - done, 0);
        if (got <= 0) return false;
        done += std::size_t(got);
    }
    return true;
}

std::pair<Header, std::vector<std::uint8_t>> receiveMessage(int descriptor)
{
    std::array<std::uint8_t, protocol::headerSize> head {};
    require(receiveAll(descriptor, head.data(), head.size()), "a reply arrives");
    const auto header = protocol::decodeHeader(head);
    require(header.has_value(), "with a header");
    std::vector<std::uint8_t> payload(header->size);
    require(receiveAll(descriptor, payload.data(), payload.size()), "and its payload");
    return {*header, std::move(payload)};
}

/* The dialling service: it tries again after a failed dial, serves the
 * connection it gets in order, dials again when the guest ends it, and stops
 * while connected. */
void service()
{
    std::atomic<int> dials {0};
    std::atomic<int> guest {-1};
    std::atomic<int> refusals {2};
    Service service(
        [&] {
            dials.fetch_add(1);
            if (refusals.fetch_sub(1) > 0) return -ECONNRESET;
            int pair[2];
            require(::socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0, "a socketpair");
            guest.store(pair[1]);
            return pair[0];
        },
        std::chrono::milliseconds(5), std::chrono::milliseconds(20));
    for (int i = 0; i < 400 && guest.load() < 0; ++i) std::this_thread::sleep_for(std::chrono::milliseconds(5));
    const int end = guest.load();
    require(end >= 0, "the service dials until the guest answers");
    require(dials.load() == 3, "after two refusals");

    // Two requests sent at once are answered in order.
    const auto open = words({2, 48000, 1, 64000});
    require(sendMessage(end, request(Operation::openEncoder, 5, open.size()), open), "a request goes");
    const auto pcm = tone(48000, 1, 4096);
    require(sendMessage(end, request(Operation::encode, 5, pcm.size()), pcm), "a second goes");
    const auto [opened, config] = receiveMessage(end);
    require(opened.operation == Operation::openEncoder && opened.status == 0, "the first answers first");
    const auto [encoded, units] = receiveMessage(end);
    require(encoded.operation == Operation::encode && encoded.status == 0, "then the second");
    require(!unitsOf(units).empty(), "with units");

    // The guest ends the connection: the service dials again.
    guest.store(-1);
    ::close(end);
    for (int i = 0; i < 400 && guest.load() < 0; ++i) std::this_thread::sleep_for(std::chrono::milliseconds(5));
    require(guest.load() >= 0 && service.connections() == 2, "the service dials again");
    const int second = guest.load();
    // A stop while connected ends the connection.
    service.stop();
    char byte;
    require(::recv(second, &byte, 1, 0) == 0, "the stop closes the connection");
    ::close(second);
}

} // namespace

int main()
{
    try {
        headers();
        sessions();
        service();
        std::printf("audio codec service tests passed\n");
        return 0;
    } catch (const std::exception& error) {
        std::fprintf(stderr, "%s\n", error.what());
        return 1;
    }
}
