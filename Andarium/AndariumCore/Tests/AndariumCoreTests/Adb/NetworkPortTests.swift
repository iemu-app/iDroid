// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing

@testable import AndariumCore

struct NetworkPortTests {
    private func defaults() -> UserDefaults {
        let name = "NetworkPortTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func aTypedPortIsDigitsWithinTheRange() {
        #expect(AdbNetworkPort.parse("5555") == 5555)
        #expect(AdbNetworkPort.parse(" 1024 ") == 1024)
        #expect(AdbNetworkPort.parse("65535") == 65535)
        for text in ["", "1023", "80", "65536", "0", "99999", "5555x", "-5555", "+5555", "55 55", "５５５５", "005555"] {
            #expect(AdbNetworkPort.parse(text) == nil, "\(text)")
        }
    }

    @Test func theChoiceIsKeptAndTheDefaultIsNoChoice() {
        let store = defaults()
        #expect(AdbNetworkPort.stored(in: store) == AdbNetworkBridge.defaultPort)
        AdbNetworkPort.store(40000, in: store)
        #expect(AdbNetworkPort.stored(in: store) == 40000)
        AdbNetworkPort.store(AdbNetworkBridge.defaultPort, in: store)
        #expect(store.object(forKey: AdbNetworkPort.defaultsKey) == nil)
        #expect(AdbNetworkPort.stored(in: store) == AdbNetworkBridge.defaultPort)
    }

    @Test func aKeptPortOutsideTheRangeIsTheDefault() {
        let store = defaults()
        for value in [80, 0, -1, 70000] {
            store.set(value, forKey: AdbNetworkPort.defaultsKey)
            #expect(AdbNetworkPort.stored(in: store) == AdbNetworkBridge.defaultPort, "\(value)")
        }
        store.set("5556", forKey: AdbNetworkPort.defaultsKey)
        #expect(AdbNetworkPort.stored(in: store) == AdbNetworkBridge.defaultPort)
    }
}
