// SPDX-License-Identifier: GPL-2.0-or-later
#include "authentication_protocol.hpp"
#include "require.hpp"

using uml::testing::require;
namespace protocol = andarium::authentication;

int main()
{
    // Independent wire fixture: a result for request 0x01020304 that the
    // owner canceled (2).
    std::array<uint8_t, 48> bytes{'A', 'A', 'U', '1', 4, 0, 0, 0, 4, 3, 2, 1, 2, 0, 0, 0};
    const auto result = protocol::decode(bytes);
    require(result.has_value());
    require(result->kind == protocol::Kind::result);
    require(result->request == 0x01020304);
    require(protocol::outcome(*result) == protocol::Outcome::canceled);
    require(!protocol::decode(std::span(bytes).first(47)));
    bytes[3] = '2';
    require(!protocol::decode(bytes));
    bytes[3] = '1';
    bytes[4] = 5;
    require(!protocol::decode(bytes));
    bytes[4] = 4;
    bytes[12] = 5; // No such outcome.
    require(!protocol::outcome(*protocol::decode(bytes)));
    bytes[12] = 0;
    bytes[8] = bytes[9] = bytes[10] = bytes[11] = 0; // Request 0 is never asked.
    require(!protocol::outcome(*protocol::decode(bytes)));

    // The HAL's requests.
    require(protocol::encode({protocol::Kind::authenticate, 7}) ==
            std::array<uint8_t, 48>{'A', 'A', 'U', '1', 2, 0, 0, 0, 7});
    require(protocol::encode({protocol::Kind::cancel, 0x100}) ==
            std::array<uint8_t, 48>{'A', 'A', 'U', '1', 3, 0, 0, 0, 0, 1});

    // A state: enrolled, with a digest whose first bytes name the template
    // and the next ones the authenticator ID.
    protocol::Frame state{protocol::Kind::state, 0, protocol::enrolled};
    for (size_t i = 0; i < state.data.size(); ++i) state.data[i] = uint8_t(0xf0 + i);
    const auto enrolled = protocol::host_state(*protocol::decode(protocol::encode(state)));
    require(enrolled && enrolled->enrolled && !enrolled->locked_out);
    require(protocol::enrollment_id(enrolled->digest) == 0x73f2f1f0);
    require(protocol::authenticator_id(enrolled->digest) == 0x7ffefdfcfbfaf9f8);
    state.value = protocol::locked_out;
    const auto locked = protocol::host_state(state);
    require(locked && locked->enrolled && locked->locked_out);
    state.value = 4; // No such flag.
    require(!protocol::host_state(state));
    state.value = 0; // Nothing enrolled carries no digest...
    require(!protocol::host_state(state));
    state.data.fill(0);
    require(protocol::host_state(state) && !protocol::host_state(state)->enrolled);
    state.value = protocol::enrolled; // ...and an enrolled set always one.
    require(!protocol::host_state(state));
    // IDs are never zero.
    require(protocol::enrollment_id(state.data) == 1);
    require(protocol::authenticator_id(state.data) == 1);

    // Independent fixture of hw_auth_token_t without its MAC: version 0,
    // then challenge, user and authenticator IDs little endian, then the
    // authenticator type (fingerprint, 2) and the timestamp big endian.
    require(protocol::token_mac_input(0x0102030405060708, 0x1112131415161718, 0x2122232425262728,
                                      2, 0x3132333435363738) ==
            std::array<uint8_t, 37>{0,
                                    8, 7, 6, 5, 4, 3, 2, 1,
                                    0x18, 0x17, 0x16, 0x15, 0x14, 0x13, 0x12, 0x11,
                                    0x28, 0x27, 0x26, 0x25, 0x24, 0x23, 0x22, 0x21,
                                    0, 0, 0, 2,
                                    0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38});
}
