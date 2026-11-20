// SPDX-License-Identifier: GPL-2.0-or-later
#include "aac_codec.hpp"

#include <AudioToolbox/AudioToolbox.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <limits>
#include <optional>

namespace uml::platform {
namespace {

// What an input callback answers when it has nothing more for now. The
// converter keeps its state and returns what it has produced.
constexpr OSStatus noMoreInput = 'nmin';

constexpr std::array<std::uint32_t, 13> samplingRates {
    96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350};

class BitReader {
public:
    explicit BitReader(std::span<const std::uint8_t> bytes) : bytes_(bytes) {}
    std::optional<std::uint32_t> read(unsigned count)
    {
        std::uint32_t value = 0;
        for (unsigned i = 0; i < count; ++i) {
            if (position_ >= bytes_.size() * 8) return std::nullopt;
            const unsigned bit = (bytes_[position_ / 8] >> (7 - position_ % 8)) & 1u;
            value = (value << 1) | bit;
            ++position_;
        }
        return value;
    }

private:
    std::span<const std::uint8_t> bytes_;
    std::size_t position_ {};
};

std::optional<std::uint32_t> readObjectType(BitReader& reader)
{
    const auto type = reader.read(5);
    if (!type) return std::nullopt;
    if (*type != 31) return type;
    const auto extended = reader.read(6);
    if (!extended) return std::nullopt;
    return 32 + *extended;
}

std::optional<std::uint32_t> readSamplingRate(BitReader& reader)
{
    const auto index = reader.read(4);
    if (!index) return std::nullopt;
    if (*index == 15) return reader.read(24);
    if (*index >= samplingRates.size()) return std::nullopt;
    return samplingRates[*index];
}

std::uint32_t channelsOfConfiguration(std::uint32_t configuration)
{
    switch (configuration) {
    case 1: case 2: case 3: case 4: case 5: case 6: return configuration;
    case 7: case 12: case 14: return 8;
    case 11: return 7;
    default: return 0;
    }
}

// MPEG-4 descriptors carry their size in up to four bytes of seven bits.
void putDescriptor(std::vector<std::uint8_t>& out, std::uint8_t tag, std::uint32_t size)
{
    out.push_back(tag);
    for (int shift = 21; shift > 0; shift -= 7)
        out.push_back(static_cast<std::uint8_t>(((size >> shift) & 0x7f) | 0x80));
    out.push_back(static_cast<std::uint8_t>(size & 0x7f));
}

// An ES_Descriptor around an AudioSpecificConfig, the payload of an 'esds'
// box without its version and flags: the magic cookie AudioToolbox reads and
// writes for MPEG-4 audio.
std::vector<std::uint8_t> elementaryStreamCookie(std::span<const std::uint8_t> config)
{
    const auto configSize = static_cast<std::uint32_t>(config.size());
    std::vector<std::uint8_t> out;
    putDescriptor(out, 0x03, 3 + (5 + 13 + 5 + configSize) + (5 + 1));
    out.insert(out.end(), {0, 0, 0});
    putDescriptor(out, 0x04, 13 + 5 + configSize);
    out.push_back(0x40);      // ISO/IEC 14496-3 audio
    out.push_back(0x15);      // audio stream
    out.insert(out.end(), 11, 0);
    putDescriptor(out, 0x05, configSize);
    out.insert(out.end(), config.begin(), config.end());
    putDescriptor(out, 0x06, 1);
    out.push_back(0x02);
    return out;
}

struct Descriptor {
    std::uint8_t tag;
    std::span<const std::uint8_t> body;
    std::size_t end;
};

std::optional<Descriptor> readDescriptor(std::span<const std::uint8_t> bytes, std::size_t at)
{
    if (at >= bytes.size()) return std::nullopt;
    const std::uint8_t tag = bytes[at++];
    std::uint32_t size = 0;
    for (int i = 0; i < 4; ++i) {
        if (at >= bytes.size()) return std::nullopt;
        const std::uint8_t byte = bytes[at++];
        size = (size << 7) | (byte & 0x7f);
        if (!(byte & 0x80)) break;
    }
    if (size > bytes.size() - at) return std::nullopt;
    return Descriptor {tag, bytes.subspan(at, size), at + size};
}

// The DecoderSpecificInfo inside an ES_Descriptor, with or without the
// version and flags of the 'esds' box before it.
std::optional<std::vector<std::uint8_t>> configOfCookie(std::span<const std::uint8_t> cookie)
{
    for (const std::size_t start : {std::size_t {0}, std::size_t {4}}) {
        const auto es = readDescriptor(cookie, start);
        if (!es || es->tag != 0x03 || es->body.size() < 3) continue;
        const std::uint8_t flags = es->body[2];
        std::size_t at = 3;
        if (flags & 0x80) at += 2;
        if (flags & 0x40) {
            if (at >= es->body.size()) continue;
            at += 1 + es->body[at];
        }
        if (flags & 0x20) at += 2;
        const auto decoderConfig = readDescriptor(es->body, at);
        if (!decoderConfig || decoderConfig->tag != 0x04 || decoderConfig->body.size() < 13)
            continue;
        const auto specific = readDescriptor(decoderConfig->body, 13);
        if (!specific || specific->tag != 0x05) continue;
        return std::vector<std::uint8_t>(specific->body.begin(), specific->body.end());
    }
    return std::nullopt;
}

// WAVE channel order for the counts whose AAC layout has the same
// channels; the others keep the order AudioToolbox gives.
std::optional<AudioChannelLayoutTag> waveLayout(std::uint32_t channels)
{
    switch (channels) {
    case 3: return kAudioChannelLayoutTag_WAVE_3_0;
    case 5: return kAudioChannelLayoutTag_WAVE_5_0_A;
    case 6: return kAudioChannelLayoutTag_WAVE_5_1_A;
    default: return std::nullopt;
    }
}

void setLayout(AudioConverterRef converter, AudioConverterPropertyID property, std::uint32_t channels)
{
    const auto tag = waveLayout(channels);
    if (!tag) return;
    AudioChannelLayout layout {};
    layout.mChannelLayoutTag = *tag;
    // Best effort: the converter keeps its own order when it refuses.
    (void)AudioConverterSetProperty(converter, property, sizeof(layout), &layout);
}

AudioStreamBasicDescription pcmFormat(Float64 sampleRate, std::uint32_t channels)
{
    AudioStreamBasicDescription format {};
    format.mSampleRate = sampleRate;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    format.mBytesPerPacket = 2 * channels;
    format.mFramesPerPacket = 1;
    format.mBytesPerFrame = 2 * channels;
    format.mChannelsPerFrame = channels;
    format.mBitsPerChannel = 16;
    return format;
}

std::string statusText(const char* what, OSStatus status)
{
    return std::string(what) + " failed (" + std::to_string(status) + ")";
}

class ToolboxDecoder final : public AacDecoder {
public:
    ToolboxDecoder(AudioConverterRef converter, AudioStreamBasicDescription input,
        AudioStreamBasicDescription output)
        : converter_(converter), input_(input), output_(output)
    {
    }
    ~ToolboxDecoder() override { AudioConverterDispose(converter_); }

    std::uint32_t sampleRate() const override
    {
        return static_cast<std::uint32_t>(output_.mSampleRate);
    }
    std::uint32_t channels() const override { return output_.mChannelsPerFrame; }
    std::uint32_t framesPerPacket() const override
    {
        return input_.mFramesPerPacket ? input_.mFramesPerPacket : 1024;
    }

    bool decode(std::span<const std::uint8_t> accessUnit, std::vector<std::int16_t>& pcm) override
    {
        if (accessUnit.empty()) return true;
        pending_.assign(accessUnit.begin(), accessUnit.end());
        const std::uint32_t channels = output_.mChannelsPerFrame;
        // Room for two packets: an SBR stream signalled implicitly can give
        // twice the frames of its core.
        const std::uint32_t capacity = framesPerPacket() * 2;
        const std::size_t start = pcm.size();
        pcm.resize(start + std::size_t(capacity) * channels);
        AudioBufferList list {};
        list.mNumberBuffers = 1;
        list.mBuffers[0].mNumberChannels = channels;
        list.mBuffers[0].mDataByteSize = capacity * channels * 2;
        list.mBuffers[0].mData = pcm.data() + start;
        UInt32 frames = capacity;
        const OSStatus status =
            AudioConverterFillComplexBuffer(converter_, supply, this, &frames, &list, nullptr);
        pending_.clear();
        if (status != noErr && status != noMoreInput) {
            pcm.resize(start);
            AudioConverterReset(converter_);
            return false;
        }
        pcm.resize(start + std::size_t(frames) * channels);
        return true;
    }

    void reset() override
    {
        pending_.clear();
        AudioConverterReset(converter_);
    }

private:
    static OSStatus supply(AudioConverterRef, UInt32* packets, AudioBufferList* data,
        AudioStreamPacketDescription** descriptions, void* context)
    {
        auto& self = *static_cast<ToolboxDecoder*>(context);
        if (self.pending_.empty()) {
            *packets = 0;
            return noMoreInput;
        }
        // The converter reads the unit until it asks again.
        self.held_.swap(self.pending_);
        self.pending_.clear();
        data->mNumberBuffers = 1;
        data->mBuffers[0].mNumberChannels = self.input_.mChannelsPerFrame;
        data->mBuffers[0].mDataByteSize = static_cast<UInt32>(self.held_.size());
        data->mBuffers[0].mData = self.held_.data();
        self.description_ = {0, 0, static_cast<UInt32>(self.held_.size())};
        if (descriptions) *descriptions = &self.description_;
        *packets = 1;
        return noErr;
    }

    AudioConverterRef converter_;
    AudioStreamBasicDescription input_;
    AudioStreamBasicDescription output_;
    std::vector<std::uint8_t> pending_;
    std::vector<std::uint8_t> held_;
    AudioStreamPacketDescription description_ {};
};

class ToolboxEncoder final : public AacEncoder {
public:
    ToolboxEncoder(AudioConverterRef converter, std::uint32_t channels,
        std::uint32_t framesPerPacket, std::uint32_t largestPacket, std::uint32_t bitrate,
        std::vector<std::uint8_t> config)
        : converter_(converter), channels_(channels), framesPerPacket_(framesPerPacket),
          largestPacket_(largestPacket), bitrate_(bitrate), config_(std::move(config))
    {
    }
    ~ToolboxEncoder() override { AudioConverterDispose(converter_); }

    std::span<const std::uint8_t> audioSpecificConfig() const override { return config_; }
    std::uint32_t framesPerPacket() const override { return framesPerPacket_; }
    std::uint32_t bitrate() const override { return bitrate_; }

    bool encode(std::span<const std::int16_t> pcm, bool endOfStream,
        std::vector<std::vector<std::uint8_t>>& accessUnits) override
    {
        if (pcm.size() % channels_) return false;
        pending_.insert(pending_.end(), pcm.begin(), pcm.end());
        ending_ = endOfStream;
        std::vector<std::uint8_t> packet(largestPacket_);
        for (;;) {
            AudioBufferList list {};
            list.mNumberBuffers = 1;
            list.mBuffers[0].mNumberChannels = channels_;
            list.mBuffers[0].mDataByteSize = largestPacket_;
            list.mBuffers[0].mData = packet.data();
            AudioStreamPacketDescription description {};
            UInt32 packets = 1;
            const OSStatus status = AudioConverterFillComplexBuffer(
                converter_, supply, this, &packets, &list, &description);
            if (status != noErr && status != noMoreInput) {
                reset();
                return false;
            }
            if (packets > 0) {
                const auto begin = packet.begin() + static_cast<std::ptrdiff_t>(description.mStartOffset);
                accessUnits.emplace_back(begin, begin + description.mDataByteSize);
                continue;
            }
            // No packet: either more input is needed, or the end of the
            // stream has been drained.
            if (status == noErr) reset();
            return true;
        }
    }

    void reset() override
    {
        pending_.clear();
        ending_ = false;
        AudioConverterReset(converter_);
    }

private:
    static OSStatus supply(AudioConverterRef, UInt32* packets, AudioBufferList* data,
        AudioStreamPacketDescription**, void* context)
    {
        auto& self = *static_cast<ToolboxEncoder*>(context);
        data->mNumberBuffers = 1;
        data->mBuffers[0].mNumberChannels = self.channels_;
        if (!self.pending_.empty()) {
            // The converter reads the samples until it asks again.
            self.held_.swap(self.pending_);
            self.pending_.clear();
            data->mBuffers[0].mDataByteSize = static_cast<UInt32>(self.held_.size() * 2);
            data->mBuffers[0].mData = self.held_.data();
            *packets = static_cast<UInt32>(self.held_.size() / self.channels_);
            return noErr;
        }
        data->mBuffers[0].mDataByteSize = 0;
        data->mBuffers[0].mData = nullptr;
        *packets = 0;
        // No data and no error is the end of the stream.
        return self.ending_ ? noErr : noMoreInput;
    }

    AudioConverterRef converter_;
    std::uint32_t channels_;
    std::uint32_t framesPerPacket_;
    std::uint32_t largestPacket_;
    std::uint32_t bitrate_;
    std::vector<std::uint8_t> config_;
    std::vector<std::int16_t> pending_;
    std::vector<std::int16_t> held_;
    bool ending_ {};
};

AudioFormatID formatOf(AacObjectType type)
{
    switch (type) {
    case AacObjectType::lowComplexity: return kAudioFormatMPEG4AAC;
    case AacObjectType::highEfficiency: return kAudioFormatMPEG4AAC_HE;
    case AacObjectType::highEfficiencyV2: return kAudioFormatMPEG4AAC_HE_V2;
    case AacObjectType::lowDelay: return kAudioFormatMPEG4AAC_LD;
    case AacObjectType::enhancedLowDelay: return kAudioFormatMPEG4AAC_ELD;
    }
    return kAudioFormatMPEG4AAC;
}

std::uint32_t nearestBitrate(AudioConverterRef converter, std::uint32_t requested)
{
    UInt32 size = 0;
    if (AudioConverterGetPropertyInfo(converter, kAudioConverterApplicableEncodeBitRates, &size, nullptr)
            != noErr || size < sizeof(AudioValueRange))
        return requested;
    std::vector<AudioValueRange> ranges(size / sizeof(AudioValueRange));
    if (AudioConverterGetProperty(converter, kAudioConverterApplicableEncodeBitRates, &size, ranges.data())
            != noErr)
        return requested;
    double best = 0;
    double distance = std::numeric_limits<double>::infinity();
    for (const auto& range : ranges) {
        const double value = std::clamp(double(requested), range.mMinimum, range.mMaximum);
        if (std::fabs(value - requested) < distance) {
            distance = std::fabs(value - requested);
            best = value;
        }
    }
    return best > 0 ? static_cast<std::uint32_t>(best) : requested;
}

} // namespace

bool parseAudioSpecificConfig(std::span<const std::uint8_t> config, AacStreamConfig& parsed)
{
    BitReader reader(config);
    auto type = readObjectType(reader);
    const auto rate = readSamplingRate(reader);
    const auto configuration = reader.read(4);
    if (!type || !rate || !configuration) return false;
    parsed.objectType = static_cast<AacObjectType>(*type);
    parsed.sampleRate = *rate;
    parsed.channels = channelsOfConfiguration(*configuration);
    if (*type == 5 || *type == 29) {
        // Explicit SBR: the extension's rate, then the core's own type.
        if (!readSamplingRate(reader)) return false;
        type = readObjectType(reader);
        if (!type) return false;
    }
    // Backward-compatible signalling, which AudioToolbox writes: after an LC
    // core with a channel configuration, a sync extension names SBR (and PS).
    if (*type != 2 || *configuration == 0) return true;
    const auto frameLength = reader.read(1);
    const auto dependsOnCore = reader.read(1);
    if (!frameLength || !dependsOnCore || (*dependsOnCore && !reader.read(14)) || !reader.read(1))
        return true;
    if (reader.read(11) != 0x2b7u) return true;
    const auto extension = readObjectType(reader);
    if (extension != 5u || reader.read(1) != 1u || !readSamplingRate(reader)) return true;
    if (parsed.objectType == AacObjectType::lowComplexity)
        parsed.objectType = AacObjectType::highEfficiency;
    if (reader.read(11) == 0x548u && reader.read(1) == 1u)
        parsed.objectType = AacObjectType::highEfficiencyV2;
    return true;
}

std::unique_ptr<AacDecoder> AacDecoder::create(
    std::span<const std::uint8_t> audioSpecificConfig, std::string& error)
{
    AacStreamConfig parsed;
    if (!parseAudioSpecificConfig(audioSpecificConfig, parsed)) {
        error = "the AudioSpecificConfig does not parse";
        return nullptr;
    }
    auto cookie = elementaryStreamCookie(audioSpecificConfig);
    // The richest layer of the stream that the cookie describes, SBR and PS
    // included: the list puts it first.
    AudioFormatInfo info {};
    info.mASBD.mFormatID = kAudioFormatMPEG4AAC;
    info.mMagicCookie = cookie.data();
    info.mMagicCookieSize = static_cast<UInt32>(cookie.size());
    AudioStreamBasicDescription input {};
    UInt32 listSize = 0;
    if (AudioFormatGetPropertyInfo(kAudioFormatProperty_FormatList, sizeof(info), &info, &listSize)
            == noErr && listSize >= sizeof(AudioFormatListItem)) {
        std::vector<AudioFormatListItem> items(listSize / sizeof(AudioFormatListItem));
        if (AudioFormatGetProperty(kAudioFormatProperty_FormatList, sizeof(info), &info, &listSize,
                items.data()) == noErr && listSize >= sizeof(AudioFormatListItem))
            input = items.front().mASBD;
    }
    if (input.mFormatID == 0) {
        input.mFormatID = kAudioFormatMPEG4AAC;
        UInt32 size = sizeof(input);
        const OSStatus status = AudioFormatGetProperty(kAudioFormatProperty_FormatInfo,
            static_cast<UInt32>(cookie.size()), cookie.data(), &size, &input);
        if (status != noErr) {
            error = statusText("reading the stream format", status);
            return nullptr;
        }
    }
    if (input.mChannelsPerFrame == 0 || input.mChannelsPerFrame > 8 || input.mSampleRate <= 0) {
        error = "the stream has no channel layout the host decodes";
        return nullptr;
    }
    const auto output = pcmFormat(input.mSampleRate, input.mChannelsPerFrame);
    AudioConverterRef converter = nullptr;
    OSStatus status = AudioConverterNew(&input, &output, &converter);
    if (status != noErr) {
        error = statusText("creating the decoder", status);
        return nullptr;
    }
    status = AudioConverterSetProperty(converter, kAudioConverterDecompressionMagicCookie,
        static_cast<UInt32>(cookie.size()), cookie.data());
    if (status != noErr) {
        AudioConverterDispose(converter);
        error = statusText("setting the decoder's configuration", status);
        return nullptr;
    }
    setLayout(converter, kAudioConverterOutputChannelLayout, output.mChannelsPerFrame);
    return std::make_unique<ToolboxDecoder>(converter, input, output);
}

std::unique_ptr<AacEncoder> AacEncoder::create(AacObjectType objectType, std::uint32_t sampleRate,
    std::uint32_t channels, std::uint32_t bitrate, std::string& error)
{
    if (channels == 0 || channels > 8 || sampleRate == 0) {
        error = "the format has no channels or no rate";
        return nullptr;
    }
    const auto input = pcmFormat(sampleRate, channels);
    AudioStreamBasicDescription output {};
    output.mSampleRate = sampleRate;
    output.mFormatID = formatOf(objectType);
    output.mChannelsPerFrame = channels;
    UInt32 size = sizeof(output);
    OSStatus status = AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nullptr, &size, &output);
    if (status != noErr) {
        error = statusText("describing the encoded format", status);
        return nullptr;
    }
    AudioConverterRef converter = nullptr;
    status = AudioConverterNew(&input, &output, &converter);
    if (status != noErr) {
        error = statusText("creating the encoder", status);
        return nullptr;
    }
    setLayout(converter, kAudioConverterInputChannelLayout, channels);
    const std::uint32_t chosen = nearestBitrate(converter, bitrate);
    UInt32 value = chosen;
    (void)AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate, sizeof(value), &value);
    UInt32 largest = 0;
    size = sizeof(largest);
    status = AudioConverterGetProperty(converter, kAudioConverterPropertyMaximumOutputPacketSize,
        &size, &largest);
    if (status != noErr || largest == 0) largest = 6144 / 8 * channels + 384;
    UInt32 cookieSize = 0;
    std::vector<std::uint8_t> cookie;
    if (AudioConverterGetPropertyInfo(converter, kAudioConverterCompressionMagicCookie, &cookieSize, nullptr)
            == noErr && cookieSize > 0) {
        cookie.resize(cookieSize);
        if (AudioConverterGetProperty(converter, kAudioConverterCompressionMagicCookie, &cookieSize,
                cookie.data()) != noErr)
            cookie.clear();
        cookie.resize(std::min<std::size_t>(cookie.size(), cookieSize));
    }
    auto config = configOfCookie(cookie);
    if (!config) {
        AudioConverterDispose(converter);
        error = "the encoder gave no AudioSpecificConfig";
        return nullptr;
    }
    UInt32 actual = 0;
    size = sizeof(actual);
    if (AudioConverterGetProperty(converter, kAudioConverterEncodeBitRate, &size, &actual) == noErr && actual)
        value = actual;
    return std::make_unique<ToolboxEncoder>(converter, channels,
        output.mFramesPerPacket ? output.mFramesPerPacket : 1024, largest, value, std::move(*config));
}

} // namespace uml::platform
