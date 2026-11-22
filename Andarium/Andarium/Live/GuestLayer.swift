// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit

/// The guest's display, kept under the boot and the run so it is one view
/// from the first frame to the last. The runtime draws into it; the boot
/// screen covers it until the guest has something to show.
struct GuestLayer: View {
    @Environment(AppModel.self) private var model
    /// Whether the window scene fills the screen. Until the view is in a
    /// scene, it is taken to be a window, which is the system's own default.
    @State private var coversScreen = false

    var body: some View {
        if showsGuest {
            ZStack {
                Color.black.ignoresSafeArea()
                GuestDisplayView(
                    keyboardVisible: .constant(false), retinaMode: model.retina,
                    // A touch beside the side keys reaches the guest, and
                    // puts the keys away.
                    touchDidBegin: { model.session.closeSideKeys() },
                    displayLayerView: Self.regionView,
                    videoViewDidChange: { (model.driver as? LiveRuntime)?.videoViewDidChange($0) }
                ) { view, geometry in
                    (model.driver as? LiveRuntime)?.viewDidLayout(view, geometry)
                }
                // In a window, iPadOS draws its window controls over the
                // top-left corner of the content, which would cover the
                // guest's status bar; the system knows where they are. A
                // scene that covers the screen has none.
                .containerCornerOffset(SceneCoverage.cornerOffsetEdges(coversScreen: coversScreen), sizeToFit: true)
            }
            .background {
                SceneCoverageReader { coversScreen = $0 }
            }
        }
    }

    /// The view for a region the guest leaves to the device: the web view of
    /// an Android WebView, or, for a region nothing here fills, a plain block
    /// with its id.
    @MainActor
    private static func regionView(_ id: UInt32) -> UIView? {
        if let web = GuestWebViews.shared.view(for: Int(id)) { return web }
        let view = UIView()
        view.backgroundColor = .systemTeal
        let label = UILabel()
        label.text = "\(id)"
        label.textColor = .white
        label.font = .preferredFont(forTextStyle: .largeTitle)
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        return view
    }

    private var showsGuest: Bool {
        switch model.phase {
        case .booting, .running: true
        case .home, .failed: false
        }
    }
}
