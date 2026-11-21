// SPDX-License-Identifier: Apache-2.0
/*
 * Copyright 2026 The Android Open Source Project
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#include <recovery_ui/device.h>
#include <recovery_ui/screen_ui.h>

namespace {

// Recovery on this machine has no USB cable and no bootloader. adbd listens on TCP, which the
// host's sockets carry to the host, so the screen stays lit while it waits for input.
class DarwinRecoveryUI : public ScreenRecoveryUI {
 public:
  bool IsUsbConnected() override {
    return true;
  }
};

}  // namespace

Device* make_device() {
  Device* device = new Device(new DarwinRecoveryUI);
  // The machine has no bootloader and no fastbootd to enter, and its ADB follows the host's boot
  // policy rather than the menu's Enable ADB switch.
  device->RemoveMenuItemForAction(Device::REBOOT_BOOTLOADER);
  device->RemoveMenuItemForAction(Device::ENTER_FASTBOOT);
  device->RemoveMenuItemForAction(Device::ENABLE_ADB);
  return device;
}
