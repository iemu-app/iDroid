// SPDX-License-Identifier: Apache-2.0
#pragma once

#include <memory>

#include <C2Component.h>
#include <util/C2InterfaceHelper.h>

namespace android {

constexpr char kAacDecoderName[] = "c2.andarium.aac.decoder";
constexpr char kAacEncoderName[] = "c2.andarium.aac.encoder";

// The store's components by name; null for a name it does not have.
std::shared_ptr<C2ComponentInterface> createAacInterface(
        const C2String& name, c2_node_id_t id, const std::shared_ptr<C2ReflectorHelper>& helper);
std::shared_ptr<C2Component> createAacComponent(
        const C2String& name, c2_node_id_t id, const std::shared_ptr<C2ReflectorHelper>& helper);

}  // namespace android
