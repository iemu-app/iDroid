// SPDX-License-Identifier: GPL-2.0-or-later
#include "aac_codec.hpp"
#include "require.hpp"

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <exception>
#include <numbers>
#include <string>
#include <vector>

/* AudioToolbox's AAC behind uml::platform: tones encoded here decode back to
 * the same tones, channel by channel, at the rate and with the frames each
 * object type has. */

namespace {
using namespace uml::platform;
using uml::testing::require;

using Units = std::vector<std::vector<std::uint8_t>>;

std::vector<std::int16_t> tones(std::uint32_t rate, const std::vector<double>& frequencies,
    std::uint32_t frames)
{
    const auto channels = frequencies.size();
    std::vector<std::int16_t> pcm(frames * channels);
    for (std::uint32_t frame = 0; frame < frames; ++frame)
        for (std::size_t channel = 0; channel < channels; ++channel)
            pcm[frame * channels + channel] = static_cast<std::int16_t>(
                8000 * std::sin(2 * std::numbers::pi * frequencies[channel] * frame / rate));
    return pcm;
}

/* The frequency of one channel over frames [from, to): half the sign changes
 * per second. */
double frequencyOf(const std::vector<std::int16_t>& pcm, std::size_t channels, std::size_t channel,
    std::size_t from, std::size_t to, std::uint32_t rate)
{
    std::size_t changes = 0;
    for (std::size_t frame = from + 1; frame < to; ++frame) {
        const bool before = pcm[(frame - 1) * channels + channel] >= 0;
        const bool now = pcm[frame * channels + channel] >= 0;
        changes += before != now;
    }
    return changes / 2.0 * rate / double(to - from);
}

double levelOf(const std::vector<std::int16_t>& pcm, std::size_t channels, std::size_t channel,
    std::size_t from, std::size_t to)
{
    double sum = 0;
    for (std::size_t frame = from; frame < to; ++frame) {
        const double sample = pcm[frame * channels + channel];
        sum += sample * sample;
    }
    return std::sqrt(sum / double(to - from));
}

Units encode(AacEncoder& encoder, const std::vector<std::int16_t>& pcm, std::size_t channels,
    std::size_t piece)
{
    Units units;
    for (std::size_t at = 0; at < pcm.size(); at += piece * channels) {
        const std::size_t count = std::min(piece * channels, pcm.size() - at);
        const bool last = at + count == pcm.size();
        require(encoder.encode({pcm.data() + at, count}, last, units), "the encoder takes the input");
    }
    return units;
}

void configs()
{
    AacStreamConfig parsed;
    const std::uint8_t lowComplexity[] {0x12, 0x10};
    require(parseAudioSpecificConfig(lowComplexity, parsed), "an LC config parses");
    require(parsed.objectType == AacObjectType::lowComplexity, "LC");
    require(parsed.sampleRate == 44100 && parsed.channels == 2, "44.1 kHz stereo");
    const std::uint8_t spectralBand[] {0x2b, 0x11, 0x88, 0x00};
    require(parseAudioSpecificConfig(spectralBand, parsed), "an explicit SBR config parses");
    require(parsed.objectType == AacObjectType::highEfficiency, "HE");
    require(parsed.sampleRate == 24000 && parsed.channels == 2, "the core is 24 kHz stereo");
    const std::uint8_t cut[] {0x12};
    require(!parseAudioSpecificConfig(cut, parsed), "a cut config does not parse");
}

/* One format through the encoder and back through a decoder made from the
 * encoder's config: the tones survive and the stream has its frames. */
void roundTrip(AacObjectType type, std::uint32_t rate, const std::vector<double>& frequencies,
    std::uint32_t bitrate, std::uint32_t framesPerPacket)
{
    const auto channels = static_cast<std::uint32_t>(frequencies.size());
    std::string error;
    auto encoder = AacEncoder::create(type, rate, channels, bitrate, error);
    require(encoder != nullptr, error);
    require(encoder->framesPerPacket() == framesPerPacket, "the packet has the type's frames");
    AacStreamConfig parsed;
    require(parseAudioSpecificConfig(encoder->audioSpecificConfig(), parsed), "the encoder's config parses");
    require(parsed.objectType == type, "the config names the type");

    const std::uint32_t frames = rate;  // one second
    const auto pcm = tones(rate, frequencies, frames);
    // Pieces that do not divide a packet.
    const auto units = encode(*encoder, pcm, channels, 700);
    require(units.size() * framesPerPacket >= frames, "the units cover the input");
    require(units.size() * framesPerPacket < frames + 4 * framesPerPacket, "and little more");

    auto decoder = AacDecoder::create(encoder->audioSpecificConfig(), error);
    require(decoder != nullptr, error);
    require(decoder->sampleRate() == rate, "the decoder gives the input's rate");
    require(decoder->channels() == channels, "and its channels");
    std::vector<std::int16_t> decoded;
    for (const auto& unit : units) require(decoder->decode(unit, decoded), "a unit decodes");
    // A packet's frames per unit, less the delay of an SBR decoder, which
    // AudioToolbox leaves out at the start.
    const std::size_t most = units.size() * framesPerPacket * channels;
    require(decoded.size() <= most && decoded.size() + framesPerPacket * channels > most,
        "about a packet's frames per unit");

    // The middle half, past the priming at the start and the padding at the end.
    const std::size_t from = frames / 4 + 2112;
    const std::size_t to = from + frames / 2;
    for (std::size_t channel = 0; channel < channels; ++channel) {
        const double frequency = frequencyOf(decoded, channels, channel, from, to, rate);
        require(std::fabs(frequency - frequencies[channel]) < frequencies[channel] * 0.02,
            "channel " + std::to_string(channel) + " keeps its tone: " + std::to_string(frequency));
        const double level = levelOf(decoded, channels, channel, from, to);
        require(level > 8000 / std::sqrt(2.0) * 0.7 && level < 8000 / std::sqrt(2.0) * 1.3,
            "channel " + std::to_string(channel) + " keeps its level: " + std::to_string(level));
    }
}

void lowComplexity() { roundTrip(AacObjectType::lowComplexity, 44100, {1000, 2500}, 128000, 1024); }
void mono() { roundTrip(AacObjectType::lowComplexity, 48000, {440}, 64000, 1024); }
void highEfficiency() { roundTrip(AacObjectType::highEfficiency, 44100, {700, 1500}, 64000, 2048); }

/* 5.1 in WAVE order (FL FR FC LFE BL BR) comes back in WAVE order. The LFE
 * carries a low tone. */
void surround() { roundTrip(AacObjectType::lowComplexity, 48000, {500, 900, 1300, 60, 1700, 2100}, 384000, 1024); }

/* A unit that does not decode fails alone; the next one decodes. */
void corruptUnit()
{
    std::string error;
    auto encoder = AacEncoder::create(AacObjectType::lowComplexity, 44100, 2, 128000, error);
    require(encoder != nullptr, error);
    const auto units = encode(*encoder, tones(44100, {1000, 1000}, 44100), 2, 4096);
    auto decoder = AacDecoder::create(encoder->audioSpecificConfig(), error);
    require(decoder != nullptr, error);
    std::vector<std::int16_t> decoded;
    std::vector<std::uint8_t> garbage(units[5].size(), 0xff);
    for (std::size_t i = 0; i < 5; ++i) require(decoder->decode(units[i], decoded), "a unit decodes");
    (void)decoder->decode(garbage, decoded);
    decoder->reset();
    const auto before = decoded.size();
    require(decoder->decode(units[6], decoded), "the next unit decodes");
    require(decoded.size() == before + 1024 * 2, "to a packet of frames");
}

/* The end of a stream drains the encoder, which then takes a new stream. */
void secondStream()
{
    std::string error;
    auto encoder = AacEncoder::create(AacObjectType::lowComplexity, 44100, 1, 96000, error);
    require(encoder != nullptr, error);
    const auto pcm = tones(44100, {800}, 22050);
    const auto first = encode(*encoder, pcm, 1, 22050);
    const auto second = encode(*encoder, pcm, 1, 22050);
    require(!first.empty() && first.size() == second.size(), "a second stream is like the first");
}

void refusals()
{
    std::string error;
    const std::uint8_t garbage[] {0xff, 0xff};
    require(AacDecoder::create(garbage, error) == nullptr, "a config of no stream is refused");
    require(AacEncoder::create(AacObjectType::lowComplexity, 44100, 0, 64000, error) == nullptr,
        "no channels is refused");
}

} // namespace

int main()
{
    try {
        configs();
        lowComplexity();
        mono();
        highEfficiency();
        surround();
        corruptUnit();
        secondStream();
        refusals();
        std::printf("aac codec tests passed\n");
        return 0;
    } catch (const std::exception& error) {
        std::fprintf(stderr, "%s\n", error.what());
        return 1;
    }
}
