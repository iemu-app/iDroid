// SPDX-License-Identifier: GPL-2.0-or-later
import AndariumCore
import Foundation
import Testing
@testable import Andarium

/// The Network choice on its way to the runtime: each choice is the boot
/// request's own word for it, and the host's network is the word a request
/// that never states one gets. The words the guest reads back are
/// `kernarium-network-mode` (tests/unit/kernarium).
struct NetworkModeHostTests {
    @Test func eachChoiceIsTheBootRequestsWord() {
        #expect(LiveRuntime.networkBootMode(.host) == UInt32(KERNARIUM_RUNTIME_NETWORK_HOST))
        #expect(LiveRuntime.networkBootMode(.transparentProxy) == UInt32(KERNARIUM_RUNTIME_NETWORK_TPROXY))
        #expect(LiveRuntime.networkBootMode(.none) == UInt32(KERNARIUM_RUNTIME_NETWORK_NONE))
        #expect(Set(GuestNetworkMode.allCases.map(LiveRuntime.networkBootMode)).count == GuestNetworkMode.allCases.count)
        // A request that does not state the network is a host-network request.
        #expect(LiveRuntime.networkBootMode(.standard) == 0)
    }

    @Test func everyChoiceHasANameAndItsOwnNotes() {
        for mode in GuestNetworkMode.allCases {
            #expect(!NetworkModeWords.name(mode).isEmpty)
            #expect(!NetworkModeWords.notes(mode).isEmpty)
            #expect(!NetworkModeWords.notes(mode).contains(NetworkModeWords.nextStart))
        }
        #expect(Set(GuestNetworkMode.allCases.map(NetworkModeWords.name)).count == GuestNetworkMode.allCases.count)
        #expect(NetworkModeWords.notes(.host) != NetworkModeWords.notes(.transparentProxy))
    }
}
