// SPDX-License-Identifier: Apache-2.0
//
// The vendor Codec2 store of the host's audio codecs: AAC through the host's
// AudioToolbox. It registers as IComponentStore/default1, after the V4L2 store
// ("default") and before the platform's software store; the framework
// compatibility matrix admits a vendor store only as default[0-9]*.
#define LOG_TAG "android.hardware.media.c2-service-andarium"

#include <android/binder_manager.h>
#include <android/binder_process.h>
#include <codec2/aidl/ComponentStore.h>
#include <log/log.h>
#include <minijail.h>
#include <signal.h>

#include <atomic>

#include <C2Component.h>
#include <util/C2InterfaceHelper.h>

#include "AacComponents.h"
#include "HostLink.h"

namespace android {
namespace {

constexpr char kBaseSeccompPolicyPath[] =
        "/vendor/etc/seccomp_policy/android.hardware.media.c2-default-seccomp_policy";
constexpr char kExtSeccompPolicyPath[] =
        "/vendor/etc/seccomp_policy/android.hardware.media.c2-andarium-seccomp_policy";

class AudioStore : public C2ComponentStore {
public:
    AudioStore() : mReflector(std::make_shared<C2ReflectorHelper>()) {
        for (const char* name : {kAacDecoderName, kAacEncoderName}) {
            auto traits = std::make_shared<C2Component::Traits>();
            traits->name = name;
            traits->domain = C2Component::DOMAIN_AUDIO;
            traits->kind = name == C2String(kAacDecoderName) ? C2Component::KIND_DECODER
                                                             : C2Component::KIND_ENCODER;
            traits->rank = 0x80;
            traits->mediaType = "audio/mp4a-latm";
            traits->owner = "vendor";
            mTraits.push_back(std::move(traits));
        }
    }

    C2String getName() const override { return "android.componentStore.andarium"; }

    c2_status_t createComponent(C2String name,
                                std::shared_ptr<C2Component>* const component) override {
        *component = createAacComponent(name, mNextId++, mReflector);
        return *component ? C2_OK : C2_NOT_FOUND;
    }

    c2_status_t createInterface(C2String name,
                                std::shared_ptr<C2ComponentInterface>* const interface) override {
        *interface = createAacInterface(name, 0, mReflector);
        return *interface ? C2_OK : C2_NOT_FOUND;
    }

    std::vector<std::shared_ptr<const C2Component::Traits>> listComponents() override {
        return mTraits;
    }

    c2_status_t copyBuffer(std::shared_ptr<C2GraphicBuffer>,
                           std::shared_ptr<C2GraphicBuffer>) override {
        return C2_OMITTED;
    }

    c2_status_t query_sm(const std::vector<C2Param*>& stackParams,
                         const std::vector<C2Param::Index>& heapParamIndices,
                         std::vector<std::unique_ptr<C2Param>>* const) const override {
        return stackParams.empty() && heapParamIndices.empty() ? C2_OK : C2_BAD_INDEX;
    }

    c2_status_t config_sm(const std::vector<C2Param*>& params,
                          std::vector<std::unique_ptr<C2SettingResult>>* const) override {
        return params.empty() ? C2_OK : C2_BAD_INDEX;
    }

    std::shared_ptr<C2ParamReflector> getParamReflector() const override { return mReflector; }

    c2_status_t querySupportedParams_nb(
            std::vector<std::shared_ptr<C2ParamDescriptor>>* const params) const override {
        params->clear();
        return C2_OK;
    }

    c2_status_t querySupportedValues_sm(
            std::vector<C2FieldSupportedValuesQuery>& fields) const override {
        return fields.empty() ? C2_OK : C2_BAD_INDEX;
    }

private:
    std::shared_ptr<C2ReflectorHelper> mReflector;
    std::vector<std::shared_ptr<const C2Component::Traits>> mTraits;
    std::atomic<c2_node_id_t> mNextId{1};
};

}  // namespace
}  // namespace android

int main() {
    ALOGD("starting");
    signal(SIGPIPE, SIG_IGN);
    android::SetUpMinijail(android::kBaseSeccompPolicyPath, android::kExtSeccompPolicyPath);
    // Listen for the host before the store is asked for anything.
    andarium::audio_codec::HostLink::instance();

    ABinderProcess_setThreadPoolMaxThreadCount(8);
    ABinderProcess_startThreadPool();

    using namespace ::aidl::android::hardware::media::c2;
    std::shared_ptr<IComponentStore> store =
            ::ndk::SharedRefBase::make<utils::ComponentStore>(
                    std::make_shared<android::AudioStore>());
    const std::string instance = std::string(IComponentStore::descriptor) + "/default1";
    if (AServiceManager_addService(store->asBinder().get(), instance.c_str()) != EX_NONE) {
        ALOGE("cannot register %s", instance.c_str());
        return 1;
    }
    ALOGI("registered %s", instance.c_str());
    ABinderProcess_joinThreadPool();
    return 0;
}
