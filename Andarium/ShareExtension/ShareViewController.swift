// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import UIKit
import UniformTypeIdentifiers

/// "Android" in the device's share sheet: lists the Android activities that
/// take shared text and files, as Andarium last saw them, and leaves what the
/// person shares for Andarium in the App Group container (`ShareInbox`),
/// then opens Andarium, which hands it to the chosen activity.
final class ShareViewController: UITableViewController {
    private var container: URL?
    private var targets: [ShareInbox.Target] = []
    private var busy = false

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Share to Android")
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .cancel, target: self, action: #selector(cancel))
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "target")
        let group = Bundle.main.object(forInfoDictionaryKey: "AndariumAppGroup") as? String
        container = group.flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }
        if let listing = container?.appending(path: ShareInbox.targets).appending(path: ShareInbox.targetsName),
           let data = try? Data(contentsOf: listing),
           let listed = try? JSONDecoder().decode([ShareInbox.Target].self, from: data) {
            // Only the activities that take what is shared, as Android's own chooser would list them.
            let fileTypes = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
                .flatMap { $0.attachments ?? [] }
                .compactMap { Self.fileType(of: $0).map { $0.preferredMIMEType ?? "application/octet-stream" } }
            targets = listed.filter { $0.takes(fileTypes: fileTypes) }
        }
    }

    @objc private func cancel() {
        extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        targets.count + 1
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        targets.isEmpty ? String(localized: "Start Android in \(AppName.display) once to list its apps here.") : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "target", for: indexPath)
        var content = cell.defaultContentConfiguration()
        if indexPath.row < targets.count {
            let target = targets[indexPath.row]
            content.text = target.label
            if let icon = container?.appending(path: ShareInbox.targets).appending(path: target.icon) {
                content.image = UIImage(contentsOfFile: icon.path)
                content.imageProperties.maximumSize = CGSize(width: 32, height: 32)
            }
        } else {
            content.text = String(localized: "Choose in Android")
            content.image = UIImage(systemName: "square.grid.2x2")
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard !busy else { return }
        busy = true
        let target = indexPath.row < targets.count ? targets[indexPath.row].component : nil
        Task {
            if let folder = await keep(for: target) {
                openAndarium(URL(string: "\(ShareInbox.scheme)://share/\(folder)")!)
            }
            extensionContext?.completeRequest(returningItems: nil)
        }
    }

    /// Copies what is shared into a new folder of the inbox; its name.
    private func keep(for target: String?) async -> String? {
        guard let container else { return nil }
        let folder = UUID().uuidString
        let directory = container.appending(path: ShareInbox.incoming).appending(path: folder)
        guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil
        else { return nil }
        var texts: [String] = []
        var files: [ShareInbox.Manifest.File] = []
        var taken = Set<String>()
        for item in extensionContext?.inputItems as? [NSExtensionItem] ?? [] {
            if let text = item.attributedContentText?.string, !text.isEmpty { texts.append(text) }
            for provider in item.attachments ?? [] {
                if let type = Self.fileType(of: provider) {
                    let suggested = provider.suggestedName.map {
                        ($0 as NSString).pathExtension.isEmpty ? "\($0).\(type.preferredFilenameExtension ?? "bin")" : $0
                    }
                    if let name = await Self.copy(provider, type, suggested: suggested, into: directory, taken: taken) {
                        taken.insert(name)
                        files.append(.init(name: name, mime: type.preferredMIMEType ?? "application/octet-stream"))
                    }
                } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                          let url = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL {
                    texts.append(url.absoluteString)
                } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                          let text = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String {
                    texts.append(text)
                }
            }
        }
        let manifest = ShareInbox.Manifest(
            target: target, text: texts.isEmpty ? nil : texts.joined(separator: "\n"), subject: nil, files: files)
        guard let data = try? JSONEncoder().encode(manifest),
              (try? data.write(to: directory.appending(path: ShareInbox.manifestName))) != nil
        else { return nil }
        return folder
    }

    /// Copies a provider's file into `directory`; its name there. The system
    /// removes the file it lends once the handler returns, so the copy is made
    /// inside it.
    private nonisolated static func copy(
        _ provider: NSItemProvider, _ type: UTType, suggested: String?, into directory: URL, taken: Set<String>
    ) async -> String? {
        await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(for: type) { url, _, _ in
                guard let url else { return continuation.resume(returning: nil) }
                let name = ShareInbox.fileName(suggested ?? url.lastPathComponent, taken: taken)
                let copied = (try? FileManager.default.copyItem(at: url, to: directory.appending(path: name))) != nil
                continuation.resume(returning: copied ? name : nil)
            }
        }
    }

    /// The type a provider's file comes as: its first that is data and not plain text or a link.
    private static func fileType(of provider: NSItemProvider) -> UTType? {
        for identifier in provider.registeredTypeIdentifiers {
            guard let type = UTType(identifier) else { continue }
            if type.conforms(to: .url) || type.conforms(to: .plainText) { continue }
            if type.conforms(to: .data) || type.conforms(to: .fileURL) { return type }
        }
        return nil
    }

    /// An extension cannot open URLs itself; the application in its responder
    /// chain can.
    private func openAndarium(_ url: URL) {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        var responder: UIResponder? = self
        while let current = responder {
            if current.responds(to: selector), current.isKind(of: UIApplication.self) {
                typealias Open = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
                let open = unsafeBitCast(current.method(for: selector), to: Open.self)
                open(current, selector, url as NSURL, NSDictionary(), nil)
                return
            }
            responder = current.next
        }
    }
}
