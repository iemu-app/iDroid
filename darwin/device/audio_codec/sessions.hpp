// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "protocol.hpp"

#include <cstdint>
#include <map>
#include <memory>
#include <span>
#include <vector>

namespace uml::platform {
class AacDecoder;
class AacEncoder;
} // namespace uml::platform

namespace uml::audio_codec {

/* The codecs of one connection, by the guest's session number. A request
 * answers with its reply; a session the guest opens again replaces the one
 * it had. The connection's end ends every session. */
class Sessions final {
public:
    Sessions();
    ~Sessions();
    Sessions(const Sessions&) = delete;
    Sessions& operator=(const Sessions&) = delete;

    struct Reply {
        protocol::Header header;
        std::vector<std::uint8_t> payload;
    };

    [[nodiscard]] Reply handle(const protocol::Header& request, std::span<const std::uint8_t> payload);

    [[nodiscard]] std::size_t open() const { return decoders_.size() + encoders_.size(); }

private:
    Reply openDecoder(const protocol::Header& request, std::span<const std::uint8_t> payload);
    Reply openEncoder(const protocol::Header& request, std::span<const std::uint8_t> payload);
    Reply decode(const protocol::Header& request, std::span<const std::uint8_t> payload);
    Reply encode(const protocol::Header& request, std::span<const std::uint8_t> payload);

    std::map<std::uint32_t, std::unique_ptr<platform::AacDecoder>> decoders_;
    std::map<std::uint32_t, std::unique_ptr<platform::AacEncoder>> encoders_;
};

} // namespace uml::audio_codec
