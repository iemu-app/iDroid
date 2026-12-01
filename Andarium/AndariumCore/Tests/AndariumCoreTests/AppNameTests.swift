// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

private final class Anchor {}

/// The app's name comes from its bundle, and every message takes it as an
/// argument, in each language.
@Suite struct AppNameTests {
    @Test func theDisplayNameComesFirstThenTheBundleName() {
        #expect(AppName.name(displayName: "Shown", bundleName: "Bundle") == "Shown")
        #expect(AppName.name(displayName: nil, bundleName: "Bundle") == "Bundle")
        #expect(AppName.name(displayName: " ", bundleName: "Bundle") == "Bundle")
    }

    @Test func aBundleThatNamesNothingHasTheFallback() {
        #expect(AppName.name(displayName: nil, bundleName: nil) == AppName.fallback)
        #expect(AppName.name(displayName: 1, bundleName: "") == AppName.fallback)
        #expect(AppName.name(of: nil) == AppName.fallback)
        #expect(!AppName.display.isEmpty)
    }

    /// An app extension sits in `PlugIns` of its application and says the
    /// application's name, not its own.
    @Test func anExtensionSaysTheNameOfItsApplication() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AppNameTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let application = root.appendingPathComponent("Host.app")
        let appex = application.appendingPathComponent("PlugIns/Share.appex")
        for (bundle, name) in [(application, "Host Name"), (appex, "Share")] {
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
            let info: [String: Any] = [
                "CFBundleIdentifier": "org.example.\(bundle.deletingPathExtension().lastPathComponent)",
                "CFBundleDisplayName": name,
                "CFBundleName": name,
            ]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: bundle.appendingPathComponent("Info.plist"))
        }
        let share = try #require(Bundle(url: appex))
        let host = try #require(AppName.application(containing: share))
        #expect(host.bundleURL.standardizedFileURL == application.standardizedFileURL)
        #expect(AppName.name(of: host) == "Host Name")
        let plain = try #require(Bundle(url: application))
        #expect(AppName.application(containing: plain) === plain)
    }

    /// A message that names the app reads the name where the language puts it.
    @Test func aTranslationPutsTheNameWhereTheLanguageSaysIt() {
        let resources = Bundle(for: Anchor.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("AndariumCore_AndariumCore.bundle")
        func text(_ value: String.LocalizationValue, in language: String) -> String {
            String(localized: LocalizedStringResource(value, locale: Locale(identifier: language), bundle: .atURL(resources)))
        }
        let name = "Example App", size = "1.5 GiB"
        #expect(text("iOS ended \(name)", in: "en") == "iOS ended Example App")
        #expect(text("iOS ended \(name)", in: "ja") == "iOSがExample Appを終了しました")
        #expect(text("iOS is likely to close \(name) above \(size).", in: "zh-Hant") == "超過1.5 GiB時，iOS很可能會關閉Example App。")
    }
}
