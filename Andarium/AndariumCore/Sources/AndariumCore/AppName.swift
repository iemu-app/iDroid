// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The name the app goes by on the Home Screen, which every message that
/// names the app takes as an argument (`%@`) instead of writing it. Console
/// lines keep the `Andarium:` prefix, since tools read them by it.
public enum AppName {
    /// The application's localized `CFBundleDisplayName`, else its
    /// `CFBundleName`, else ``fallback``. An app extension says the name of
    /// the application that contains it.
    public static let display = name(of: application(containing: .main))

    /// The name when the bundle gives none.
    public static let fallback = Branding.applicationName

    /// The name a bundle's Info.plist gives, in the bundle's language.
    static func name(of bundle: Bundle?) -> String {
        name(
            displayName: bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName"),
            bundleName: bundle?.object(forInfoDictionaryKey: "CFBundleName"))
    }

    static func name(displayName: Any?, bundleName: Any?) -> String {
        for case let name as String in [displayName, bundleName]
        where !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name
        }
        return fallback
    }

    /// The bundle itself, or for an app extension (`….app/PlugIns/….appex`)
    /// the application around it; nil when that cannot be read.
    static func application(containing bundle: Bundle) -> Bundle? {
        guard bundle.bundleURL.pathExtension == "appex" else { return bundle }
        return Bundle(url: bundle.bundleURL.deletingLastPathComponent().deletingLastPathComponent())
    }
}
