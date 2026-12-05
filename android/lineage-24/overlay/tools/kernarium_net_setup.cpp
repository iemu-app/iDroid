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
 * Gives the framework its interface, wlan0, as the boot's network mode wants
 * it (kernarium_net_mode.h). It runs once at post-fs-data, before the system
 * server, whose host network service leases an address on wlan0 through
 * IpClient and presents it as Wi-Fi (config_hostNetwork).
 *
 *   host    the guest's sockets are the host's, and the kernel mirrors the
 *           host's interfaces under their own names. The tool adds wlan0, a
 *           mirror of the host's primary path that answers DHCP and ARP
 *           (ip link add wlan0 type hostmirror host primary fakedhcp on).
 *   tproxy  the guest has its own network stack on the kernel's hostnet0,
 *           which answers DHCP; the tool names it wlan0.
 *   null    the guest has only its loopback, and the tool adds nothing.
 *
 * The tool turns wlan0's IPv6 off before it brings the link up, so no address
 * built from its hardware address is on it until the framework enables IPv6
 * as it leases the address.
 */

#include <errno.h>
#include <linux/if_link.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <net/if.h>
#include <stdint.h>
#include <time.h>
#include <unistd.h>

#include <string>

#include <android-base/file.h>
#include <android-base/logging.h>
#include <android-base/properties.h>

#include "common/libs/net/netlink_client.h"
#include "common/libs/net/netlink_request.h"
#include "kernarium_net_mode.h"

namespace {

using kernarium_net::NetMode;

constexpr char kHostNetName[] = "hostnet0";
constexpr char kWifiName[] = "wlan0";

// The kernel's host mirror link (IFLA_INFO_KIND) and the attributes of its
// IFLA_INFO_DATA: the host interface it mirrors, by name or "primary" for the
// host's primary path wherever it goes, and whether it answers DHCP and ARP.
constexpr char kMirrorKind[] = "hostmirror";
constexpr uint16_t kMirrorHost = 1;      // IFLA_HOSTMIRROR_HOST, a string
constexpr uint16_t kMirrorFakeDhcp = 2;  // IFLA_HOSTMIRROR_FAKEDHCP, a u8
constexpr char kMirrorPrimary[] = "primary";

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

// The link is created down; RTM_NEWLINK with NLM_F_EXCL refuses a name that
// is taken.
bool AddPrimaryMirror(cuttlefish::NetlinkClient& netlink) {
  cuttlefish::NetlinkRequest request(RTM_NEWLINK, NLM_F_CREATE | NLM_F_EXCL);
  request.AddIfInfo(0, false);
  request.AddString(IFLA_IFNAME, kWifiName);
  request.PushList(IFLA_LINKINFO);
  request.AddString(IFLA_INFO_KIND, kMirrorKind);
  request.PushList(IFLA_INFO_DATA);
  request.AddString(kMirrorHost, kMirrorPrimary);
  request.AddInt<uint8_t>(kMirrorFakeDhcp, 1);
  request.PopList();
  request.PopList();
  return netlink.Send(request);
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

bool SetUp(cuttlefish::NetlinkClient& netlink, uint32_t index, bool up) {
  cuttlefish::NetlinkRequest request(RTM_SETLINK, 0);
  request.AddIfInfo(static_cast<int32_t>(index), up);
  return netlink.Send(request);
}

void TurnIpv6Off(const char* name) {
  const std::string path = std::string("/proc/sys/net/ipv6/conf/") + name + "/disable_ipv6";
  if (!android::base::WriteStringToFile("1", path)) {
    PLOG(WARNING) << "cannot turn IPv6 off on " << name;
  }
}

bool BringUpWifi(cuttlefish::NetlinkClient& netlink) {
  const uint32_t index = if_nametoindex(kWifiName);
  if (index == 0) {
    LOG(ERROR) << kWifiName << " is gone";
    return false;
  }
  TurnIpv6Off(kWifiName);
  if (!SetUp(netlink, index, true)) {
    LOG(ERROR) << "cannot bring up " << kWifiName;
    return false;
  }
  return true;
}

int SetUpHost(cuttlefish::NetlinkClient& netlink) {
  if (if_nametoindex(kWifiName) != 0) {
    LOG(WARNING) << kWifiName << " is already there; it stays as it is";
  } else if (!AddPrimaryMirror(netlink)) {
    LOG(ERROR) << "cannot add " << kWifiName << ", a " << kMirrorKind
               << " of the host's primary path";
    return 1;
  }
  if (!BringUpWifi(netlink)) return 1;
  LOG(INFO) << kWifiName << " mirrors the host's primary path";
  return 0;
}

int SetUpTproxy(cuttlefish::NetlinkClient& netlink) {
  if (!WaitForInterface(kHostNetName)) return 1;
  const uint32_t index = if_nametoindex(kHostNetName);
  // A link is renamed only while it is down.
  if (!SetUp(netlink, index, false) || !Rename(netlink, index, kWifiName)) {
    LOG(ERROR) << "cannot rename " << kHostNetName << " to " << kWifiName;
    return 1;
  }
  if (!BringUpWifi(netlink)) return 1;
  LOG(INFO) << kHostNetName << " is " << kWifiName;
  return 0;
}

int Run() {
  const NetMode mode = kernarium_net::ResolveNetMode(
      android::base::GetProperty(std::string(kernarium_net::kNetModeProperty), ""));
  LOG(INFO) << "network mode " << kernarium_net::NetModeName(mode);
  if (mode == NetMode::kNull) {
    LOG(INFO) << "no network: " << kWifiName << " is not made";
    return 0;
  }
  auto netlink =
      cuttlefish::NetlinkClientFactory::Default()->New(NETLINK_ROUTE);
  if (!netlink) {
    LOG(ERROR) << "cannot open a netlink socket";
    return 1;
  }
  return mode == NetMode::kTproxy ? SetUpTproxy(*netlink) : SetUpHost(*netlink);
}

}  // namespace

int main(int /*argc*/, char** argv) {
  android::base::InitLogging(argv, android::base::KernelLogger);
  return Run();
}
