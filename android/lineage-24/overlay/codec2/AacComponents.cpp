// SPDX-License-Identifier: Apache-2.0
//
// The AAC decoder and encoder of the host. The parameters follow the platform's
// software AAC components (frameworks/av/media/codec2/components/aac), so that
// MediaCodec configures these the same way; the coding happens on the host,
// through HostLink.
#define LOG_TAG "AndariumAac"

#include "AacComponents.h"

#include <errno.h>
#include <log/log.h>
#include <string.h>

#include <algorithm>
#include <optional>

#include <C2PlatformSupport.h>
#include <SimpleC2Component.h>
#include <SimpleC2Interface.h>
#include <media/stagefright/foundation/MediaDefs.h>

#include "HostLink.h"

namespace android {
namespace {

using andarium::audio_codec::channel_mask;
using andarium::audio_codec::HostLink;
using andarium::audio_codec::Operation;
using andarium::audio_codec::put_word;
using andarium::audio_codec::read_adts;
using andarium::audio_codec::word;

constexpr uint32_t kMaxChannelCount = 8;
constexpr int64_t kTimestampToleranceUs = 5;

std::shared_ptr<C2Buffer> fillBlock(const std::shared_ptr<C2BlockPool>& pool, const uint8_t* data,
                                    size_t size, c2_status_t* status) {
    std::shared_ptr<C2LinearBlock> block;
    const C2MemoryUsage usage = {C2MemoryUsage::CPU_READ, C2MemoryUsage::CPU_WRITE};
    *status = pool->fetchLinearBlock(size, usage, &block);
    if (*status != C2_OK) return nullptr;
    C2WriteView view = block->map().get();
    if (view.error() != C2_OK) {
        *status = view.error();
        return nullptr;
    }
    memcpy(view.data(), data, size);
    return C2Buffer::CreateLinearBuffer(block->share(0, size, C2Fence()));
}

void closeSession(uint32_t& session) {
    if (session == 0) return;
    HostLink::instance().call(session, Operation::close, 0, nullptr, 0, nullptr,
                              std::chrono::milliseconds(0));
    session = 0;
}

class DecoderIntf : public SimpleInterface<void>::BaseParams {
public:
    explicit DecoderIntf(const std::shared_ptr<C2ReflectorHelper>& helper)
        : SimpleInterface<void>::BaseParams(helper, kAacDecoderName, C2Component::KIND_DECODER,
                                            C2Component::DOMAIN_AUDIO, MEDIA_MIMETYPE_AUDIO_AAC) {
        noPrivateBuffers();
        noInputReferences();
        noOutputReferences();
        noInputLatency();
        noTimeStretch();

        addParameter(DefineParam(mSampleRate, C2_PARAMKEY_SAMPLE_RATE)
                             .withDefault(new C2StreamSampleRateInfo::output(0u, 44100))
                             .withFields({C2F(mSampleRate, value)
                                                  .oneOf({7350, 8000, 11025, 12000, 16000, 22050,
                                                          24000, 32000, 44100, 48000, 64000,
                                                          88200, 96000})})
                             .withSetter(Setter<decltype(*mSampleRate)>::NonStrictValueWithNoDeps)
                             .build());

        addParameter(DefineParam(mChannelCount, C2_PARAMKEY_CHANNEL_COUNT)
                             .withDefault(new C2StreamChannelCountInfo::output(0u, 1))
                             .withFields({C2F(mChannelCount, value).inRange(1, kMaxChannelCount)})
                             .withSetter(Setter<decltype(*mChannelCount)>::StrictValueWithNoDeps)
                             .build());

        addParameter(DefineParam(mMaxChannelCount, C2_PARAMKEY_MAX_CHANNEL_COUNT)
                             .withDefault(new C2StreamMaxChannelCountInfo::input(0u, kMaxChannelCount))
                             .withFields({C2F(mMaxChannelCount, value).inRange(1, kMaxChannelCount)})
                             .withSetter(Setter<decltype(*mMaxChannelCount)>::StrictValueWithNoDeps)
                             .build());

        addParameter(DefineParam(mBitrate, C2_PARAMKEY_BITRATE)
                             .withDefault(new C2StreamBitrateInfo::input(0u, 64000))
                             .withFields({C2F(mBitrate, value).inRange(8000, 960000)})
                             .withSetter(Setter<decltype(*mBitrate)>::NonStrictValueWithNoDeps)
                             .build());

        addParameter(DefineParam(mAacFormat, C2_PARAMKEY_AAC_PACKAGING)
                             .withDefault(new C2StreamAacFormatInfo::input(
                                     0u, C2Config::AAC_PACKAGING_RAW))
                             .withFields({C2F(mAacFormat, value)
                                                  .oneOf({C2Config::AAC_PACKAGING_RAW,
                                                          C2Config::AAC_PACKAGING_ADTS})})
                             .withSetter(Setter<decltype(*mAacFormat)>::StrictValueWithNoDeps)
                             .build());

        addParameter(DefineParam(mInputMaxBufSize, C2_PARAMKEY_INPUT_MAX_BUFFER_SIZE)
                             .withDefault(new C2StreamMaxBufferSizeInfo::input(0u, 8192))
                             .withFields({C2F(mInputMaxBufSize, value).any()})
                             .calculatedAs(MaxInputSizeSetter, mAacFormat, mChannelCount)
                             .build());

        addParameter(DefineParam(mProfileLevel, C2_PARAMKEY_PROFILE_LEVEL)
                             .withDefault(new C2StreamProfileLevelInfo::input(
                                     0u, C2Config::PROFILE_AAC_LC, C2Config::LEVEL_UNUSED))
                             .withFields({C2F(mProfileLevel, profile)
                                                  .oneOf({C2Config::PROFILE_AAC_LC,
                                                          C2Config::PROFILE_AAC_HE,
                                                          C2Config::PROFILE_AAC_HE_PS,
                                                          C2Config::PROFILE_AAC_LD,
                                                          C2Config::PROFILE_AAC_ELD}),
                                          C2F(mProfileLevel, level)
                                                  .oneOf({C2Config::LEVEL_UNUSED})})
                             .withSetter(ProfileLevelSetter)
                             .build());

        addParameter(DefineParam(mChannelMask, C2_PARAMKEY_CHANNEL_MASK)
                             .withDefault(new C2StreamChannelMaskInfo::output(0u, 0))
                             .withFields({C2F(mChannelMask, value).inRange(0, 4294967292)})
                             .withSetter(Setter<decltype(*mChannelMask)>::StrictValueWithNoDeps)
                             .build());
    }

    bool isAdts() const { return mAacFormat->value == C2Config::AAC_PACKAGING_ADTS; }

    static C2R ProfileLevelSetter(bool, C2P<C2StreamProfileLevelInfo::input>&) {
        return C2R::Ok();
    }

    static C2R MaxInputSizeSetter(bool, C2P<C2StreamMaxBufferSizeInfo::input>& me,
                                  const C2P<C2StreamAacFormatInfo::input>& aacFormat,
                                  const C2P<C2StreamChannelCountInfo::output>& channelCount) {
        // An ADTS frame states its length in 13 bits; a raw frame holds at most
        // 6144 bits per channel and the SBR and PS side data.
        if (aacFormat.v.value == C2Config::AAC_PACKAGING_ADTS) {
            me.set().value = 1 << 13;
        } else {
            me.set().value = std::max<size_t>(6144 / 8 * channelCount.v.value + 384, 8192);
        }
        return C2R::Ok();
    }

private:
    std::shared_ptr<C2StreamSampleRateInfo::output> mSampleRate;
    std::shared_ptr<C2StreamChannelCountInfo::output> mChannelCount;
    std::shared_ptr<C2StreamMaxChannelCountInfo::input> mMaxChannelCount;
    std::shared_ptr<C2StreamBitrateInfo::input> mBitrate;
    std::shared_ptr<C2StreamAacFormatInfo::input> mAacFormat;
    std::shared_ptr<C2StreamMaxBufferSizeInfo::input> mInputMaxBufSize;
    std::shared_ptr<C2StreamProfileLevelInfo::input> mProfileLevel;
    std::shared_ptr<C2StreamChannelMaskInfo::output> mChannelMask;
};

class Decoder : public SimpleC2Component {
public:
    Decoder(c2_node_id_t id, const std::shared_ptr<DecoderIntf>& intf)
        : SimpleC2Component(
                  std::make_shared<SimpleInterface<DecoderIntf>>(kAacDecoderName, id, intf)),
          mIntf(intf) {}
    ~Decoder() override { closeSession(mSession); }

protected:
    c2_status_t onInit() override { return C2_OK; }
    c2_status_t onStop() override {
        forget();
        return C2_OK;
    }
    void onReset() override { forget(); }
    void onRelease() override { forget(); }
    c2_status_t onFlush_sm() override {
        if (mSession != 0)
            HostLink::instance().call(mSession, Operation::reset, 0, nullptr, 0, nullptr);
        return C2_OK;
    }
    c2_status_t drain(uint32_t drainMode, const std::shared_ptr<C2BlockPool>&) override {
        return drainMode == DRAIN_CHAIN ? C2_OMITTED : C2_OK;
    }

    void process(const std::unique_ptr<C2Work>& work,
                 const std::shared_ptr<C2BlockPool>& pool) override {
        work->result = C2_OK;
        work->workletsProcessed = 1u;
        C2FrameData& output = work->worklets.front()->output;
        output.configUpdate.clear();
        output.buffers.clear();
        output.flags = work->input.flags;
        output.ordinal = work->input.ordinal;
        if (mSignalledError) return;

        C2ReadView view = mDummyReadView;
        size_t size = 0;
        if (!work->input.buffers.empty()) {
            view = work->input.buffers[0]->data().linearBlocks().front().map().get();
            size = view.capacity();
        }
        const uint8_t* data = view.data();

        if (work->input.flags & C2FrameData::FLAG_CODEC_CONFIG) {
            if (size > 0 && !open(std::vector<uint8_t>(data, data + size))) fail(work);
            return;
        }
        if (size == 0) return;

        std::vector<uint8_t> pcm;
        uint32_t rate = 0;
        uint32_t channels = 0;
        const auto decodeUnit = [&](const uint8_t* unit, size_t unitSize) {
            std::vector<uint8_t> reply;
            const int status = HostLink::instance().call(mSession, Operation::decode, 0, unit,
                                                         unitSize, &reply);
            if (status == -EBADMSG) {
                // One unit the host cannot decode is dropped, as the platform's
                // decoder conceals one.
                ALOGW("dropped an access unit that does not decode");
                return true;
            }
            if (status != 0 || reply.size() < 8) {
                ALOGE("the host did not decode (%d)", status);
                return false;
            }
            rate = word(reply.data());
            channels = word(reply.data() + 4);
            pcm.insert(pcm.end(), reply.begin() + 8, reply.end());
            return true;
        };

        if (mIntf->isAdts()) {
            for (size_t at = 0; at < size;) {
                const auto frame = read_adts(data + at, size - at);
                if (!frame) {
                    ALOGW("dropped %zu bytes that are not one ADTS frame", size - at);
                    break;
                }
                if ((mSession == 0 || frame->config != mConfig) && !open(frame->config)) {
                    fail(work);
                    return;
                }
                if (!decodeUnit(data + at + frame->offset, frame->size)) {
                    fail(work);
                    return;
                }
                at += frame->length;
            }
        } else {
            if (mSession == 0) {
                ALOGE("an access unit came before the stream's config");
                fail(work);
                return;
            }
            if (!decodeUnit(data, size)) {
                fail(work);
                return;
            }
        }
        if (pcm.empty()) return;

        if (rate != mSampleRate || channels != mChannels) {
            C2StreamSampleRateInfo::output sampleRateInfo(0u, rate);
            C2StreamChannelCountInfo::output channelCountInfo(0u, channels);
            C2StreamChannelMaskInfo::output channelMaskInfo(0u, channel_mask(channels));
            std::vector<std::unique_ptr<C2SettingResult>> failures;
            const c2_status_t err = mIntf->config(
                    {&sampleRateInfo, &channelCountInfo, &channelMaskInfo}, C2_MAY_BLOCK,
                    &failures);
            if (err != C2_OK) {
                ALOGE("the decoded format %u Hz, %u channels does not configure", rate, channels);
                fail(work);
                return;
            }
            output.configUpdate.push_back(C2Param::Copy(sampleRateInfo));
            output.configUpdate.push_back(C2Param::Copy(channelCountInfo));
            output.configUpdate.push_back(C2Param::Copy(channelMaskInfo));
            mSampleRate = rate;
            mChannels = channels;
        }
        c2_status_t status;
        auto buffer = fillBlock(pool, pcm.data(), pcm.size(), &status);
        if (!buffer) {
            ALOGE("no output block (%d)", status);
            work->result = status;
            return;
        }
        output.buffers.push_back(std::move(buffer));
    }

private:
    bool open(std::vector<uint8_t> config) {
        closeSession(mSession);
        const uint32_t session = HostLink::instance().new_session();
        std::vector<uint8_t> reply;
        const int status = HostLink::instance().call(session, Operation::open_decoder, 0,
                                                     config.data(), config.size(), &reply);
        if (status != 0 || reply.size() < 12) {
            ALOGE("the host does not decode this stream (%d)", status);
            return false;
        }
        mSession = session;
        mConfig = std::move(config);
        return true;
    }

    void forget() {
        closeSession(mSession);
        mConfig.clear();
        mSampleRate = 0;
        mChannels = 0;
        mSignalledError = false;
    }

    void fail(const std::unique_ptr<C2Work>& work) {
        mSignalledError = true;
        work->result = C2_CORRUPTED;
    }

    std::shared_ptr<DecoderIntf> mIntf;
    uint32_t mSession = 0;
    std::vector<uint8_t> mConfig;
    uint32_t mSampleRate = 0;
    uint32_t mChannels = 0;
    bool mSignalledError = false;
};

class EncoderIntf : public SimpleInterface<void>::BaseParams {
public:
    explicit EncoderIntf(const std::shared_ptr<C2ReflectorHelper>& helper)
        : SimpleInterface<void>::BaseParams(helper, kAacEncoderName, C2Component::KIND_ENCODER,
                                            C2Component::DOMAIN_AUDIO, MEDIA_MIMETYPE_AUDIO_AAC) {
        noPrivateBuffers();
        noInputReferences();
        noOutputReferences();
        noInputLatency();
        noTimeStretch();
        setDerivedInstance(this);

        addParameter(DefineParam(mAttrib, C2_PARAMKEY_COMPONENT_ATTRIBUTES)
                             .withConstValue(new C2ComponentAttributesSetting(
                                     C2Component::ATTRIB_IS_TEMPORAL))
                             .build());

        addParameter(DefineParam(mSampleRate, C2_PARAMKEY_SAMPLE_RATE)
                             .withDefault(new C2StreamSampleRateInfo::input(0u, 44100))
                             .withFields({C2F(mSampleRate, value)
                                                  .oneOf({8000, 11025, 12000, 16000, 22050, 24000,
                                                          32000, 44100, 48000})})
                             .withSetter(Setter<decltype(*mSampleRate)>::StrictValueWithNoDeps)
                             .build());

        addParameter(DefineParam(mChannelCount, C2_PARAMKEY_CHANNEL_COUNT)
                             .withDefault(new C2StreamChannelCountInfo::input(0u, 1))
                             .withFields({C2F(mChannelCount, value).inRange(1, kMaxChannelCount)})
                             .withSetter(Setter<decltype(*mChannelCount)>::StrictValueWithNoDeps)
                             .build());

        addParameter(DefineParam(mBitrate, C2_PARAMKEY_BITRATE)
                             .withDefault(new C2StreamBitrateInfo::output(0u, 64000))
                             .withFields({C2F(mBitrate, value).inRange(8000, 960000)})
                             .withSetter(Setter<decltype(*mBitrate)>::NonStrictValueWithNoDeps)
                             .build());

        addParameter(DefineParam(mInputMaxBufSize, C2_PARAMKEY_INPUT_MAX_BUFFER_SIZE)
                             .withDefault(new C2StreamMaxBufferSizeInfo::input(0u, 8192))
                             .calculatedAs(MaxBufSizeCalculator, mChannelCount)
                             .build());

        addParameter(DefineParam(mProfileLevel, C2_PARAMKEY_PROFILE_LEVEL)
                             .withDefault(new C2StreamProfileLevelInfo::output(
                                     0u, C2Config::PROFILE_AAC_LC, C2Config::LEVEL_UNUSED))
                             .withFields({C2F(mProfileLevel, profile)
                                                  .oneOf({C2Config::PROFILE_AAC_LC,
                                                          C2Config::PROFILE_AAC_HE,
                                                          C2Config::PROFILE_AAC_HE_PS,
                                                          C2Config::PROFILE_AAC_LD,
                                                          C2Config::PROFILE_AAC_ELD}),
                                          C2F(mProfileLevel, level)
                                                  .oneOf({C2Config::LEVEL_UNUSED})})
                             .withSetter(ProfileLevelSetter)
                             .build());

        addParameter(DefineParam(mSbrMode, C2_PARAMKEY_AAC_SBR_MODE)
                             .withDefault(new C2StreamAacSbrModeTuning::input(
                                     0u, C2Config::AAC_SBR_AUTO))
                             .withFields({C2F(mSbrMode, value)
                                                  .oneOf({C2Config::AAC_SBR_OFF,
                                                          C2Config::AAC_SBR_SINGLE_RATE,
                                                          C2Config::AAC_SBR_DUAL_RATE,
                                                          C2Config::AAC_SBR_AUTO})})
                             .withSetter(Setter<decltype(*mSbrMode)>::NonStrictValueWithNoDeps)
                             .build());
    }

    uint32_t getSampleRate() const { return mSampleRate->value; }
    uint32_t getChannelCount() const { return mChannelCount->value; }
    uint32_t getBitrate() const { return mBitrate->value; }
    uint32_t getProfile() const { return mProfileLevel->profile; }

    static C2R ProfileLevelSetter(bool, C2P<C2StreamProfileLevelInfo::output>&) {
        return C2R::Ok();
    }

    static C2R MaxBufSizeCalculator(bool, C2P<C2StreamMaxBufferSizeInfo::input>& me,
                                    const C2P<C2StreamChannelCountInfo::input>& channelCount) {
        me.set().value = 1024 * sizeof(int16_t) * channelCount.v.value;
        return C2R::Ok();
    }

private:
    std::shared_ptr<C2ComponentAttributesSetting> mAttrib;
    std::shared_ptr<C2StreamSampleRateInfo::input> mSampleRate;
    std::shared_ptr<C2StreamChannelCountInfo::input> mChannelCount;
    std::shared_ptr<C2StreamBitrateInfo::output> mBitrate;
    std::shared_ptr<C2StreamMaxBufferSizeInfo::input> mInputMaxBufSize;
    std::shared_ptr<C2StreamProfileLevelInfo::output> mProfileLevel;
    std::shared_ptr<C2StreamAacSbrModeTuning::input> mSbrMode;
};

uint32_t objectTypeOf(uint32_t profile) {
    switch (profile) {
        case C2Config::PROFILE_AAC_HE: return 5;
        case C2Config::PROFILE_AAC_HE_PS: return 29;
        case C2Config::PROFILE_AAC_LD: return 23;
        case C2Config::PROFILE_AAC_ELD: return 39;
        default: return 2;
    }
}

class Encoder : public SimpleC2Component {
public:
    Encoder(c2_node_id_t id, const std::shared_ptr<EncoderIntf>& intf)
        : SimpleC2Component(
                  std::make_shared<SimpleInterface<EncoderIntf>>(kAacEncoderName, id, intf)),
          mIntf(intf) {}
    ~Encoder() override { closeSession(mSession); }

protected:
    c2_status_t onInit() override { return C2_OK; }
    c2_status_t onStop() override {
        forget();
        return C2_OK;
    }
    void onReset() override { forget(); }
    void onRelease() override { forget(); }
    c2_status_t onFlush_sm() override {
        if (mSession != 0)
            HostLink::instance().call(mSession, Operation::reset, 0, nullptr, 0, nullptr);
        restartTimeline();
        return C2_OK;
    }
    c2_status_t drain(uint32_t drainMode, const std::shared_ptr<C2BlockPool>&) override {
        return drainMode == DRAIN_CHAIN ? C2_OMITTED : C2_OK;
    }

    void process(const std::unique_ptr<C2Work>& work,
                 const std::shared_ptr<C2BlockPool>& pool) override {
        work->result = C2_OK;
        work->workletsProcessed = 1u;
        work->worklets.front()->output.flags = work->input.flags;
        if (mSignalledError) return;
        const bool eos = (work->input.flags & C2FrameData::FLAG_END_OF_STREAM) != 0;
        const uint32_t sampleRate = mIntf->getSampleRate();
        const uint32_t channelCount = mIntf->getChannelCount();

        if (mSession == 0) {
            std::vector<uint8_t> request;
            put_word(request, objectTypeOf(mIntf->getProfile()));
            put_word(request, sampleRate);
            put_word(request, channelCount);
            put_word(request, mIntf->getBitrate());
            const uint32_t session = HostLink::instance().new_session();
            std::vector<uint8_t> reply;
            const int status = HostLink::instance().call(session, Operation::open_encoder, 0,
                                                         request.data(), request.size(), &reply);
            if (status != 0 || reply.size() <= 8) {
                ALOGE("the host does not encode %u Hz, %u channels (%d)", sampleRate,
                      channelCount, status);
                mSignalledError = true;
                work->result = C2_CORRUPTED;
                return;
            }
            mSession = session;
            mFramesPerPacket = word(reply.data());
            auto csd = C2StreamInitDataInfo::output::AllocUnique(reply.size() - 8, 0u);
            if (!csd) {
                mSignalledError = true;
                work->result = C2_NO_MEMORY;
                return;
            }
            memcpy(csd->m.value, reply.data() + 8, reply.size() - 8);
            work->worklets.front()->output.configUpdate.push_back(std::move(csd));
        }

        C2ReadView view = mDummyReadView;
        size_t capacity = 0;
        if (!work->input.buffers.empty()) {
            view = work->input.buffers[0]->data().linearBlocks().front().map().get();
            capacity = view.capacity();
        }
        // The timeline of the output: the units follow on from the first
        // input's time, and start over after a gap in the input.
        int64_t inputTimestampUs = work->input.ordinal.timestamp.peekll();
        if (mLastFrameEndTimestampUs && inputTimestampUs < *mLastFrameEndTimestampUs)
            inputTimestampUs = *mLastFrameEndTimestampUs;
        if (capacity > 0 || eos) {
            if (mIsFirstFrame ||
                inputTimestampUs - mLastFrameEndTimestampUs.value_or(inputTimestampUs) >
                        kTimestampToleranceUs) {
                mProcessedSamples = 0;
                mAnchorTimestampUs = inputTimestampUs;
                mIsFirstFrame = false;
            }
            mLastFrameEndTimestampUs = inputTimestampUs + int64_t(capacity / sizeof(int16_t)) *
                                                                  1000000ll / channelCount /
                                                                  sampleRate;
        }

        // Whole frames go to the host; a split frame waits for its rest.
        const size_t frameBytes = sizeof(int16_t) * channelCount;
        std::vector<uint8_t> samples;
        samples.swap(mRemainder);
        if (capacity > 0) samples.insert(samples.end(), view.data(), view.data() + capacity);
        const size_t whole = samples.size() / frameBytes * frameBytes;
        mRemainder.assign(samples.begin() + whole, samples.end());
        samples.resize(whole);

        std::vector<uint8_t> reply;
        const int status = HostLink::instance().call(
                mSession, Operation::encode, eos ? andarium::audio_codec::end_of_stream : 0,
                samples.data(), samples.size(), &reply);
        if (status != 0) {
            ALOGE("the host did not encode (%d)", status);
            mSignalledError = true;
            work->result = C2_CORRUPTED;
            return;
        }

        struct Unit {
            std::shared_ptr<C2Buffer> buffer;
            int64_t timestampUs;
        };
        std::vector<Unit> units;
        for (size_t at = 0; at + 4 <= reply.size();) {
            const uint32_t size = word(reply.data() + at);
            if (at + 4 + size > reply.size()) break;
            c2_status_t err;
            auto buffer = fillBlock(pool, reply.data() + at + 4, size, &err);
            if (!buffer) {
                work->result = err;
                return;
            }
            const int64_t duration = mProcessedSamples * 1000000ll / sampleRate;
            mProcessedSamples += mFramesPerPacket;
            units.push_back({std::move(buffer), mAnchorTimestampUs + duration});
            at += 4 + size;
        }
        if (eos) {
            mRemainder.clear();
            restartTimeline();
        }

        const uint64_t inputIndex = work->input.ordinal.frameIndex.peeku();
        const auto fill = [](uint32_t flags, C2WorkOrdinalStruct ordinal,
                             std::shared_ptr<C2Buffer> buffer) {
            return [flags, ordinal, buffer](const std::unique_ptr<C2Work>& out) {
                out->worklets.front()->output.flags = static_cast<C2FrameData::flags_t>(flags);
                out->worklets.front()->output.buffers.clear();
                out->worklets.front()->output.ordinal = ordinal;
                out->workletsProcessed = 1u;
                out->result = C2_OK;
                if (buffer) out->worklets.front()->output.buffers.push_back(buffer);
            };
        };
        for (size_t i = 0; i + 1 < units.size(); ++i) {
            C2WorkOrdinalStruct ordinal = work->input.ordinal;
            ordinal.frameIndex = mOutIndex++;
            ordinal.timestamp = units[i].timestampUs;
            cloneAndSend(inputIndex, work,
                         fill(C2FrameData::FLAG_INCOMPLETE, ordinal, units[i].buffer));
        }
        C2WorkOrdinalStruct ordinal = work->input.ordinal;
        ordinal.frameIndex = mOutIndex++;
        std::shared_ptr<C2Buffer> last;
        if (!units.empty()) {
            ordinal.timestamp = units.back().timestampUs;
            last = units.back().buffer;
        }
        fill(eos ? C2FrameData::FLAG_END_OF_STREAM : 0, ordinal, last)(work);
    }

private:
    void restartTimeline() {
        mIsFirstFrame = true;
        mAnchorTimestampUs = 0;
        mProcessedSamples = 0;
        mLastFrameEndTimestampUs.reset();
        mRemainder.clear();
    }

    void forget() {
        closeSession(mSession);
        restartTimeline();
        mSignalledError = false;
        mOutIndex = 0;
    }

    std::shared_ptr<EncoderIntf> mIntf;
    uint32_t mSession = 0;
    uint32_t mFramesPerPacket = 1024;
    bool mSignalledError = false;
    bool mIsFirstFrame = true;
    int64_t mAnchorTimestampUs = 0;
    uint64_t mProcessedSamples = 0;
    std::optional<int64_t> mLastFrameEndTimestampUs;
    std::vector<uint8_t> mRemainder;
    uint64_t mOutIndex = 0;
};

}  // namespace

std::shared_ptr<C2ComponentInterface> createAacInterface(
        const C2String& name, c2_node_id_t id, const std::shared_ptr<C2ReflectorHelper>& helper) {
    if (name == kAacDecoderName)
        return std::make_shared<SimpleInterface<DecoderIntf>>(
                kAacDecoderName, id, std::make_shared<DecoderIntf>(helper));
    if (name == kAacEncoderName)
        return std::make_shared<SimpleInterface<EncoderIntf>>(
                kAacEncoderName, id, std::make_shared<EncoderIntf>(helper));
    return nullptr;
}

std::shared_ptr<C2Component> createAacComponent(
        const C2String& name, c2_node_id_t id, const std::shared_ptr<C2ReflectorHelper>& helper) {
    if (name == kAacDecoderName)
        return std::make_shared<Decoder>(id, std::make_shared<DecoderIntf>(helper));
    if (name == kAacEncoderName)
        return std::make_shared<Encoder>(id, std::make_shared<EncoderIntf>(helper));
    return nullptr;
}

}  // namespace android
