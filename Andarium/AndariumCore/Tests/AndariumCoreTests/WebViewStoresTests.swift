// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

/// The data stores of Android's applications' pages: named by what the
/// applications keep in the guest's data, and nobody's once nothing names them.
struct WebViewStoresTests {
    private let library = FileManager.default.temporaryDirectory
        .appendingPathComponent("web-stores-\(UUID().uuidString)", isDirectory: true)

    private func keep(_ name: String, in path: String) throws {
        let folder = library.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(name.utf8).write(to: folder.appendingPathComponent(WebViewStores.file))
    }

    private func name(_ number: Int) -> String {
        "0f1c6f0e-5a0b-4a53-9f0e-" + String(format: "%012x", number)
    }

    private func identifier(_ number: Int, _ guest: String) -> UUID {
        WebViewStores.identifier(name: name(number), guest: library.appendingPathComponent(guest, isDirectory: true))
    }

    private func found() throws -> Set<UUID> {
        try WebViewStores.identifiers(guests: WebViewStores.guests(library: library))
    }

    @Test func aStoreIsTheGuestsAndTheApplicationsOwn() throws {
        #expect(identifier(1, "Guest") == identifier(1, "Guest"))
        #expect(identifier(1, "Guest") != identifier(2, "Guest"))
        // The same data in two profiles, as a backup tool of Android restores it, is not one login.
        #expect(identifier(1, "Guest") != identifier(1, "Guests/a"))
        #expect(identifier(1, "Guests/a") != identifier(1, "Guests/b"))
        // The folder's path in the container changes with an update of the application.
        #expect(WebViewStores.identifier(name: name(1), guest: URL(fileURLWithPath: "/one/Library/Guest"))
            == WebViewStores.identifier(name: name(1), guest: URL(fileURLWithPath: "/two/Library/Guest/")))
    }

    @Test func onlyACanonicalNameIsOne() throws {
        #expect(WebViewStores.isName(name(1)))
        #expect(!WebViewStores.isName(name(1).uppercased()))
        #expect(!WebViewStores.isName(name(1) + "\n"))
        #expect(!WebViewStores.isName(""))
        #expect(try WebViewApplication(fields: ["uid": 7, "store": name(1)]) == .init(uid: 7, store: name(1)))
        #expect(try WebViewApplication(fields: ["uid": 7, "store": "../x"]) == .init(uid: 7))
        #expect(throws: (any Error).self) { try WebViewApplication(fields: ["store": name(1)]) }
    }

    @Test func everyFolderThatCanNameAStoreIsRead() throws {
        defer { try? FileManager.default.removeItem(at: library) }
        try keep(name(1), in: "Guest/data/data/org.one/app_webview")
        try keep(name(2), in: "Guest/data/data/org.one/app_webview_worker")
        try keep(name(3), in: "Guest/data/user/10/org.one/app_webview")
        try keep(name(4), in: "Guest/data/user_de/0/org.two/app_webview")
        try keep(name(5), in: "Guest/data.pre-20261230-idroid-r46/data/org.three/app_webview")
        try keep(name(6), in: "Guest/Snapshots/s/data/data/org.four/app_webview")
        try keep(name(7), in: "Guest/Snapshots/.new-s/data/data/org.four/app_webview")
        try keep(name(8), in: "Guests/a/data/data/org.one/app_webview")
        try keep(name(9), in: "TestGuests/t/data/data/org.one/app_webview")
        #expect(try found() == Set((1...7).map { identifier($0, "Guest") })
            .union([identifier(8, "Guests/a"), identifier(9, "TestGuests/t")]))
    }

    @Test func whatNamesNoStoreIsPassedOver() throws {
        defer { try? FileManager.default.removeItem(at: library) }
        #expect(try found().isEmpty)
        try keep(name(1), in: "Guest/data/data/org.one/app_webview")
        try keep("", in: "Guest/data/data/org.two/app_webview")
        try keep(name(2), in: "Guest/data/data/org.two/files")
        try keep(name(3), in: "Guest/metadata/data/org.two/app_webview")
        let data = library.appendingPathComponent("Guest/data/data", isDirectory: true)
        try FileManager.default.createDirectory(
            at: data.appendingPathComponent("org.three/app_webview/\(WebViewStores.file)"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: data.appendingPathComponent("org.four/app_webview"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: data.appendingPathComponent("org.five"), withDestinationURL: data.appendingPathComponent("org.gone"))
        #expect(try found() == [identifier(1, "Guest")])
    }

    /// What is not found is deleted, so a folder that cannot be read is no empty one.
    @Test func aFolderThatCannotBeReadFindsNothingOut() throws {
        defer { try? FileManager.default.removeItem(at: library) }
        try keep(name(1), in: "Guest/data/data/org.one/app_webview")
        let closed = library.appendingPathComponent("Guest/data/data/org.one")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: closed.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: closed.path) }
        #expect(throws: (any Error).self) { try found() }
    }
}
