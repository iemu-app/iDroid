// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

private let ipad = HostDevice(
    name: "iPad", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000
)

struct GuestNetworkTests {
    @Test func aNewGuestAndOneStoredBeforeTheChoiceHaveTheHostsNetwork() throws {
        #expect(Guest.fresh(on: ipad).network == .host)
        #expect(Guest(cores: 2, memoryMiB: 2048).network == .host)
        let before = Data(#"{"cores":2,"memoryMiB":2048,"microphone":"ask","includeInBackups":false}"#.utf8)
        #expect(try JSONDecoder().decode(Guest.self, from: before).network == .host)
    }

    /// The stored words are the runtime's and the guest's own
    /// (`--network-mode=`, ro.boot.kernarium.net_mode), so a record names the
    /// mode as every other layer does.
    @Test func eachChoiceIsStoredAsTheRuntimesWord() throws {
        let words: [GuestNetworkMode: String] = [.host: "host", .transparentProxy: "tproxy", .none: "null"]
        #expect(Set(words.keys) == Set(GuestNetworkMode.allCases))
        for (mode, word) in words {
            #expect(mode.rawValue == word)
            var guest = Guest.fresh(on: ipad)
            guest.network = mode
            let text = String(decoding: try JSONEncoder().encode(guest), as: UTF8.self)
            #expect(text.contains(#""network":"\#(word)""#))
            #expect(try JSONDecoder().decode(Guest.self, from: Data(text.utf8)) == guest)
        }
    }

    /// A word a later version stored, or a value of another type, still
    /// starts the guest, on the host's network.
    @Test func aStoredWordThisVersionDoesNotKnowIsTheHostsNetwork() throws {
        for stored in [#""bridged""#, #""""#, "1", "true", "null", #"{"mode":"tproxy"}"#] {
            let data = Data(#"{"cores":2,"memoryMiB":2048,"includeInBackups":false,"network":\#(stored)}"#.utf8)
            let guest = try JSONDecoder().decode(Guest.self, from: data)
            #expect(guest.network == .host, "\(stored)")
            #expect(guest.cores == 2)
        }
        #expect(GuestNetworkMode(stored: nil) == .standard)
        #expect(GuestNetworkMode(stored: "TPROXY") == .host)
        #expect(GuestNetworkMode(stored: "tproxy") == .transparentProxy)
    }

    @Test func theChoiceIsKeptThroughAFactoryReset() {
        var guest = Guest.fresh(on: ipad)
        guest.network = .transparentProxy
        #expect(guest.erased.network == .transparentProxy)
        guest.network = .none
        #expect(guest.erased.network == .none)
    }
}
