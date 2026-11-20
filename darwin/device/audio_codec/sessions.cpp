// SPDX-License-Identifier: GPL-2.0-or-later
#include "sessions.hpp"

#include "aac_codec.hpp"

#include <cerrno>
#include <cstring>
#include <string>

namespace uml::audio_codec {
namespace {

using protocol::Header;
using protocol::Operation;
using protocol::putWord;
using protocol::word;

Sessions::Reply answer(const Header& request, std::int32_t status, std::vector<std::uint8_t> payload = {})
{
    Header header;
    header.operation = request.operation;
    header.session = request.session;
    header.status = status;
    header.size = static_cast<std::uint32_t>(payload.size());
    return {header, std::move(payload)};
}

} // namespace

Sessions::Sessions() = default;
Sessions::~Sessions() = default;

Sessions::Reply Sessions::handle(const Header& request, std::span<const std::uint8_t> payload)
{
    switch (request.operation) {
    case Operation::openDecoder: return openDecoder(request, payload);
    case Operation::openEncoder: return openEncoder(request, payload);
    case Operation::decode: return decode(request, payload);
    case Operation::encode: return encode(request, payload);
    case Operation::reset: {
        bool found = false;
        if (const auto it = decoders_.find(request.session); it != decoders_.end()) {
            it->second->reset();
            found = true;
        }
        if (const auto it = encoders_.find(request.session); it != encoders_.end()) {
            it->second->reset();
            found = true;
        }
        return answer(request, found ? 0 : -ENOENT);
    }
    case Operation::close:
        decoders_.erase(request.session);
        encoders_.erase(request.session);
        return answer(request, 0);
    }
    return answer(request, -EINVAL);
}

Sessions::Reply Sessions::openDecoder(const Header& request, std::span<const std::uint8_t> payload)
{
    encoders_.erase(request.session);
    decoders_.erase(request.session);
    std::string error;
    auto decoder = platform::AacDecoder::create(payload, error);
    if (!decoder) return answer(request, -EOPNOTSUPP);
    std::vector<std::uint8_t> out;
    putWord(out, decoder->sampleRate());
    putWord(out, decoder->channels());
    putWord(out, decoder->framesPerPacket());
    decoders_.emplace(request.session, std::move(decoder));
    return answer(request, 0, std::move(out));
}

Sessions::Reply Sessions::openEncoder(const Header& request, std::span<const std::uint8_t> payload)
{
    encoders_.erase(request.session);
    decoders_.erase(request.session);
    if (payload.size() != 16) return answer(request, -EINVAL);
    std::string error;
    auto encoder = platform::AacEncoder::create(static_cast<platform::AacObjectType>(word(payload, 0)),
        word(payload, 4), word(payload, 8), word(payload, 12), error);
    if (!encoder) return answer(request, -EOPNOTSUPP);
    std::vector<std::uint8_t> out;
    putWord(out, encoder->framesPerPacket());
    putWord(out, encoder->bitrate());
    const auto config = encoder->audioSpecificConfig();
    out.insert(out.end(), config.begin(), config.end());
    encoders_.emplace(request.session, std::move(encoder));
    return answer(request, 0, std::move(out));
}

Sessions::Reply Sessions::decode(const Header& request, std::span<const std::uint8_t> payload)
{
    const auto it = decoders_.find(request.session);
    if (it == decoders_.end()) return answer(request, -ENOENT);
    auto& decoder = *it->second;
    std::vector<std::int16_t> pcm;
    if (!decoder.decode(payload, pcm)) return answer(request, -EBADMSG);
    std::vector<std::uint8_t> out;
    out.reserve(8 + pcm.size() * 2);
    putWord(out, decoder.sampleRate());
    putWord(out, decoder.channels());
    const auto start = out.size();
    out.resize(start + pcm.size() * 2);
    // Little-endian like the host.
    std::memcpy(out.data() + start, pcm.data(), pcm.size() * 2);
    return answer(request, 0, std::move(out));
}

Sessions::Reply Sessions::encode(const Header& request, std::span<const std::uint8_t> payload)
{
    const auto it = encoders_.find(request.session);
    if (it == encoders_.end()) return answer(request, -ENOENT);
    if (payload.size() % 2) return answer(request, -EINVAL);
    std::vector<std::int16_t> pcm(payload.size() / 2);
    std::memcpy(pcm.data(), payload.data(), payload.size());
    std::vector<std::vector<std::uint8_t>> units;
    if (!it->second->encode(pcm, (request.flags & protocol::endOfStream) != 0, units))
        return answer(request, -EIO);
    std::vector<std::uint8_t> out;
    for (const auto& unit : units) {
        putWord(out, static_cast<std::uint32_t>(unit.size()));
        out.insert(out.end(), unit.begin(), unit.end());
    }
    return answer(request, 0, std::move(out));
}

} // namespace uml::audio_codec
