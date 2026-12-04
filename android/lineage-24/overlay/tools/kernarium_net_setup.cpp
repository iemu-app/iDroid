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
 * Names the interface the framework sees.
 *
 * The kernel mirrors the host's network on hostlink0: it answers DHCP with
 * the address of the host's primary interface and ARP for every other
 * address, and the guest's sockets are the host's own, so no frame leaves the
 * guest. The tool renames hostlink0 to wlan0 and brings it up; the system
 * server's host network service then leases the host's address on it and
 * presents it as Wi-Fi (config_hostNetwork).
 *
 * The kernel gives hostlink0 a random MAC at every boot and turns its IPv6
 * off, so no address built from a MAC is on it until the framework enables
 * IPv6 as it leases the address.
 *
 * Without hostlink0 (a launch that runs no mirrored network) the tool renames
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

constexpr char kHostLinkName[] = "hostlink0";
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

// The request leaves ifi_change at 0, so the link's flags stay as they are.
bool Rename(cuttlefish::NetlinkClient& netlink, uint32_t index, const char* name) {
  cuttlefish::NetlinkRequest request(RTM_SETLINK, 0);
  ifinfomsg info = {};
  info.ifi_family = AF_UNSPEC;
  info.ifi_index = static_cast<int>(index);
  request.Append(info);
  request.AddString(IFLA_IFNAME, name);
  return netlink.Send(request);
}

bool BringUp(cuttlefish::NetlinkClient& netlink, uint32_t index) {
  cuttlefish::NetlinkRequest request(RTM_SETLINK, 0);
  request.AddIfInfo(static_cast<int32_t>(index), true);
  return netlink.Send(request);
}

int Run() {
  if (!WaitForInterface(kHostLinkName)) return 1;
  const uint32_t index = if_nametoindex(kHostLinkName);
  auto netlink =
      cuttlefish::NetlinkClientFactory::Default()->New(NETLINK_ROUTE);
  if (!netlink) {
    LOG(ERROR) << "cannot open a netlink socket";
    return 1;
  }
  // A link is renamed only while it is down, as hostlink0 is until here.
  if (!Rename(*netlink, index, kWifiName)) {
    LOG(ERROR) << "cannot rename " << kHostLinkName << " to " << kWifiName;
    return 1;
  }
  if (!BringUp(*netlink, index)) {
    LOG(ERROR) << "cannot bring up " << kWifiName;
    return 1;
  }
  LOG(INFO) << kHostLinkName << " is " << kWifiName;
  return 0;
}

}  // namespace

int main(int /*argc*/, char** argv) {
  android::base::InitLogging(argv, android::base::KernelLogger);
  return Run();
}
