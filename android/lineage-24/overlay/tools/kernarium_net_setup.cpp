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

/*
 * Builds the virtual Wi-Fi interface the framework sees, the way Cuttlefish
 * does with its setup_wifi tool.
 *
 * The kernel mirrors the host's network on hostlink0: it answers DHCP with
 * the address of the host's primary interface and ARP for every other
 * address, and the guest's sockets are the host's own, so no frame leaves the
 * guest. The tool stacks a virt_wifi device named wlan0 on hostlink0 and
 * brings hostlink0 up; the framework's DHCP client then leases the host's
 * address on wlan0.
 *
 * The kernel gives hostlink0 a random MAC at every boot and turns its IPv6
 * off, so no address built from a MAC is on it. The guest's IPv6 is wlan0's,
 * which the framework enables once Wi-Fi is up.
 *
 * Without hostlink0 (a launch that runs no mirrored network) the tool creates
 * nothing.
 */

#include <errno.h>
#include <linux/if_link.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <net/if.h>
#include <stdint.h>
#include <time.h>
#include <unistd.h>

#include <android-base/logging.h>

#include "common/libs/net/netlink_client.h"
#include "common/libs/net/netlink_request.h"

namespace {

constexpr char kLowerName[] = "hostlink0";
constexpr char kWifiName[] = "wlan0";

constexpr int kInterfaceWaitMs = 5000;

int64_t NowMs() {
  timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  return int64_t{now.tv_sec} * 1000 + now.tv_nsec / 1000000;
}

bool WaitForInterface(const char* name) {
  const int64_t deadline = NowMs() + kInterfaceWaitMs;
  while (if_nametoindex(name) == 0) {
    if (NowMs() >= deadline) {
      LOG(ERROR) << name << " did not appear within " << kInterfaceWaitMs
                 << " ms";
      return false;
    }
    usleep(100 * 1000);
  }
  return true;
}

// The creation request leaves ifi_change at 0. A flag mask would replace the new link's flags with
// ifi_flags, and with none given that clears IFF_MULTICAST, which ether_setup() sets.
bool AddVirtWifi(cuttlefish::NetlinkClient& netlink, uint32_t lower_index) {
  cuttlefish::NetlinkRequest request(RTM_NEWLINK, NLM_F_CREATE | NLM_F_EXCL);
  ifinfomsg info = {};
  request.Append(info);
  request.AddString(IFLA_IFNAME, kWifiName);
  request.AddInt<uint32_t>(IFLA_LINK, lower_index);
  request.PushList(IFLA_LINKINFO);
  request.AddString(IFLA_INFO_KIND, "virt_wifi");
  request.PushList(IFLA_INFO_DATA);
  request.PopList();
  request.PopList();
  return netlink.Send(request);
}

bool BringUp(cuttlefish::NetlinkClient& netlink, uint32_t index) {
  cuttlefish::NetlinkRequest request(RTM_SETLINK, 0);
  request.AddIfInfo(static_cast<int32_t>(index), true);
  return netlink.Send(request);
}

int Run() {
  if (!WaitForInterface(kLowerName)) return 1;
  const uint32_t lower_index = if_nametoindex(kLowerName);
  auto netlink =
      cuttlefish::NetlinkClientFactory::Default()->New(NETLINK_ROUTE);
  if (!netlink) {
    LOG(ERROR) << "cannot open a netlink socket";
    return 1;
  }
  if (!AddVirtWifi(*netlink, lower_index)) {
    LOG(ERROR) << "cannot add " << kWifiName;
    return 1;
  }
  if (!BringUp(*netlink, lower_index)) {
    LOG(ERROR) << "cannot bring up " << kLowerName;
    return 1;
  }
  LOG(INFO) << kWifiName << " is ready on " << kLowerName;
  return 0;
}

}  // namespace

int main(int /*argc*/, char** argv) {
  android::base::InitLogging(argv, android::base::KernelLogger);
  return Run();
}
