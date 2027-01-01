// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import CoreImage
import SwiftUI
import UIKit

/// What is behind Home's icons, kept by the application: the choice, and the
/// photo that was chosen last, each in a file of Application Support.
@Observable
final class LauncherWallpaperStore {
    static let shared = LauncherWallpaperStore()

    /// A photo as it is drawn, with what its own colours ask of what is on it.
    struct Photo {
        let image: UIImage
        /// Out of focus.
        let soft: UIImage
        /// The luminance of its upper edge, and of the whole.
        let top: Double
        let whole: Double
    }

    private struct Choice {
        var wallpaper = LauncherWallpaper()
        var photo: Photo?
    }

    private var saved = Choice()
    /// The choice while the editor is open.
    private var draft: Choice?
    /// A photo of the draft that is not in its file yet.
    @ObservationIgnored private var fresh: Data?
    /// What shows changed, which Android's status bar over it follows.
    @ObservationIgnored var changed: () -> Void = {}

    var wallpaper: LauncherWallpaper { (draft ?? saved).wallpaper }
    var photo: Photo? { (draft ?? saved).photo }

    private static let folder: URL? = (try? FileManager.default.url(
        for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
    ))?.appendingPathComponent("Home", isDirectory: true)
    private static var choiceFile: URL? { folder?.appendingPathComponent("wallpaper.json") }
    private static var photoFile: URL? { folder?.appendingPathComponent("wallpaper.jpg") }

    private init() {
        guard let data = Self.choiceFile.flatMap({ try? Data(contentsOf: $0) }) else { return }
        saved.wallpaper = LauncherWallpaper.decode(data)
        // Home is there before a photo is read: it comes as soon as it is.
        Task { [weak self] in
            let photo = await Self.read()
            self?.saved.photo = photo
            self?.changed()
        }
    }

    @concurrent
    private nonisolated static func read() async -> Photo? {
        guard let file = await photoFile, let data = try? Data(contentsOf: file) else { return nil }
        return prepare(data)
    }

    // MARK: The editor's

    func edit() { draft = draft ?? saved }

    /// Ends the editing, with the choice as it is or as it was.
    func end(keep: Bool) {
        guard let draft else { return }
        self.draft = nil
        defer {
            fresh = nil
            changed()
        }
        guard keep else { return }
        saved = draft
        guard let folder = Self.folder, let choice = Self.choiceFile, let photo = Self.photoFile else { return }
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let fresh { try? fresh.write(to: photo, options: options) }
        try? draft.wallpaper.encoded().write(to: choice, options: options)
    }

    func change(_ edit: (inout LauncherWallpaper) -> Void) {
        guard var draft else { return }
        edit(&draft.wallpaper)
        self.draft = draft
        changed()
    }

    /// A photo for the draft, from the picker.
    func choose(_ data: Data) async {
        guard let (photo, file) = await Self.take(data), draft != nil else { return }
        draft?.photo = photo
        draft?.wallpaper.style = .photo
        fresh = file
        changed()
    }

    /// A chosen photo no larger than a screen needs, and its file.
    @concurrent
    private nonisolated static func take(_ data: Data) async -> (Photo, Data)? {
        let longest: CGFloat = 2900
        guard let image = UIImage(data: data) else { return nil }
        let scale = min(1, longest / max(image.size.width, image.size.height, 1))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let file = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.9) { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return prepare(file).map { ($0, file) }
    }

    private nonisolated static func prepare(_ data: Data) -> Photo? {
        guard let image = UIImage(data: data)?.preparingForDisplay(), let whole = image.cgImage else { return nil }
        let upper = whole.cropping(to: CGRect(x: 0, y: 0, width: whole.width, height: max(whole.height / 12, 1)))
        return Photo(image: image, soft: soft(whole) ?? image, top: luminance(upper ?? whole), whole: luminance(whole))
    }

    /// Out of focus, from a small copy: what is left of it has no detail.
    private nonisolated static func soft(_ image: CGImage) -> UIImage? {
        let scale = 360 / CGFloat(max(image.width, image.height, 1))
        let small = CIImage(cgImage: image).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let blurred = small.clampedToExtent().applyingGaussianBlur(sigma: 9).cropped(to: small.extent.integral.insetBy(dx: 1, dy: 1))
        return CIContext().createCGImage(blurred, from: blurred.extent).map { UIImage(cgImage: $0) }
    }

    /// The luminance of a picture's average colour.
    private nonisolated static func luminance(_ image: CGImage) -> Double {
        var pixel = [UInt8](repeating: 0, count: 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        pixel.withUnsafeMutableBytes { bytes in
            let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                    space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            context?.interpolationQuality = .medium
            context?.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return LauncherColor(red: Double(pixel[0]) / 255, green: Double(pixel[1]) / 255, blue: Double(pixel[2]) / 255).luminance
    }

    // MARK: What is on it

    /// Whether the status bar's icons over it are dark.
    func darkIcons(dark: Bool) -> Bool {
        if wallpaper.style == .photo, let photo { return LauncherAppearance.darkIcons(luminances: [photo.top]) }
        let stops = stops(dark: dark)
        // The application's own is one colour to the eye; of a gradient the bar is at the upper end.
        return LauncherAppearance.darkIcons(luminances: wallpaper.style == .standard ? stops.map(\.luminance)
            : stops.prefix(1).map(\.luminance))
    }

    /// The names under the icons: in the device's own colour on the
    /// application's background, and in what reads on any other.
    func names(dark: Bool) -> LauncherNameStyle {
        let luminance: Double
        switch wallpaper.style {
        case .standard: return LauncherNameStyle()
        case .photo: luminance = photo?.whole ?? 0
        case .color, .gradient: luminance = stops(dark: dark).map(\.luminance).reduce(0, +) / 2
        }
        // A photo is bright in one place and dark in another: white ones have a shadow.
        return luminance > 0.5 ? LauncherNameStyle(color: .black)
            : LauncherNameStyle(color: .white, shadow: wallpaper.style == .photo ? 0.6 : 0)
    }

    func stops(dark: Bool) -> [LauncherColor] {
        let stops = wallpaper.stops(dark: dark)
        return stops.isEmpty ? LauncherWallpaper.standard(dark: dark) : stops
    }
}

/// How the names under Home's icons are drawn.
struct LauncherNameStyle {
    var color = Color.primary
    /// How dark the shadow behind them is.
    var shadow = 0.0
}

/// Home's background, behind Android's transparent HomeActivity.
struct LauncherBackgroundView: View {
    let store: LauncherWallpaperStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if store.wallpaper.style == .photo, let photo = store.photo {
            Color.black.overlay {
                Image(uiImage: store.wallpaper.blurred ? photo.soft : photo.image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .accessibilityHidden(true)
            }
            .clipped()
        } else {
            LinearGradient(colors: store.stops(dark: colorScheme == .dark).map(Color.init), startPoint: .top,
                           endPoint: .bottom)
        }
    }
}

extension Color {
    nonisolated init(_ color: LauncherColor) {
        self.init(red: color.red, green: color.green, blue: color.blue)
    }
}

extension LauncherHomeModel {
    func endWallpaper(keep: Bool) {
        wallpapers.end(keep: keep)
        closeEditor()
    }
}

/// The choices of the wallpaper editor, under Home's picture: the
/// application's background, a colour, a gradient or a photo, and for a photo
/// whether it is out of focus.
struct LauncherWallpaperEditor: View {
    let model: LauncherHomeModel
    let size: CGSize

    var body: some View {
        let wallpaper = model.wallpapers.wallpaper
        VStack(spacing: 14) {
            Spacer()
            if wallpaper.style == .color || wallpaper.style == .gradient {
                swatches(wallpaper)
                    .transition(.opacity)
            }
            HStack(alignment: .top, spacing: size.width > 600 ? 36 : 18) {
                choice(.standard, String(localized: "Default")) {
                    LinearGradient(colors: LauncherWallpaper.standard(dark: false).map(Color.init), startPoint: .top,
                                   endPoint: .bottom)
                }
                choice(.color, String(localized: "Color")) { Color(wallpaper.color) }
                choice(.gradient, String(localized: "Gradient")) {
                    LinearGradient(colors: LauncherWallpaper(style: .gradient, color: wallpaper.color).stops(dark: false).map(Color.init),
                                   startPoint: .top, endPoint: .bottom)
                }
                choice(.photo, String(localized: "Photo")) {
                    if let photo = model.wallpapers.photo {
                        Image(uiImage: photo.soft).resizable().scaledToFill()
                            .overlay { Image(systemName: "photo.on.rectangle").foregroundStyle(.white) }
                    } else {
                        Image(systemName: "photo.on.rectangle")
                    }
                }
                Rectangle().fill(.white.opacity(0.4)).frame(width: 1, height: 42)
                blur(wallpaper)
            }
            .padding(.bottom, max(model.insets.bottom, 12) + 14)
        }
        .frame(width: size.width, height: size.height)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .animation(.easeInOut(duration: 0.2), value: wallpaper)
    }

    private func choice(_ style: LauncherWallpaper.Style, _ name: String, @ViewBuilder picture: () -> some View) -> some View {
        let chosen = model.wallpapers.wallpaper.style == style
        return Button {
            // A photo is chosen anew each time it is tapped, as on iOS.
            if style == .photo, chosen || model.wallpapers.photo == nil {
                model.pickPhoto()
            } else {
                model.wallpapers.change { $0.style = style }
            }
        } label: {
            round(name, ring: chosen, picture: picture)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private func blur(_ wallpaper: LauncherWallpaper) -> some View {
        let offered = wallpaper.style == .photo && model.wallpapers.photo != nil
        let on = offered && wallpaper.blurred
        return Button { model.wallpapers.change { $0.blurred.toggle() } } label: {
            round(String(localized: "Blur"), ring: false) {
                Image(systemName: "drop.fill")
                    .foregroundStyle(on ? .black : .white)
                    .frame(width: 40, height: 40)
                    .background(on ? Color.white : .clear)
            }
        }
        .buttonStyle(.plain)
        .disabled(!offered)
        .opacity(offered ? 1 : 0.4)
        .accessibilityLabel(String(localized: "Blur"))
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func round(_ name: String, ring: Bool, @ViewBuilder picture: () -> some View) -> some View {
        VStack(spacing: 8) {
            picture()
                .frame(width: 36, height: 36)
                .background(.white.opacity(0.16))
                .clipShape(Circle())
                .padding(3)
                .overlay { Circle().strokeBorder(.white, lineWidth: ring ? 2 : 0) }
            Text(name).font(.caption).lineLimit(1).fixedSize()
        }
        .frame(minWidth: 44)
        .contentShape(Rectangle())
    }

    private func swatches(_ wallpaper: LauncherWallpaper) -> some View {
        HStack(spacing: 10) {
            ForEach(LauncherWallpaper.colors, id: \.self) { color in
                Button { model.wallpapers.change { $0.color = color } } label: {
                    Circle()
                        .fill(Color(color))
                        .frame(width: 24, height: 24)
                        .padding(3)
                        .overlay { Circle().strokeBorder(.white, lineWidth: color == wallpaper.color ? 2 : 0) }
                }
                .buttonStyle(.plain)
            }
            ColorPicker(String(localized: "Color"), selection: Binding {
                Color(wallpaper.color)
            } set: { color in
                let shown = color.resolve(in: EnvironmentValues())
                model.wallpapers.change {
                    $0.color = LauncherColor(red: Double(shown.red), green: Double(shown.green), blue: Double(shown.blue))
                }
            }, supportsOpacity: false)
            .labelsHidden()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
    }
}
