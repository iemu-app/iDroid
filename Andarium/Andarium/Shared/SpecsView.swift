// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI

/// The specs page: what Home is while there is no virtual machine, on the
/// first launch and after an erase. It offers the processors, the memory and
/// the resolution, and the permissions, prefilled with the host's defaults
/// (`Guest.fresh`) or, after a factory reset, the choices the guest had
/// (`AppModel.specs`). Start sets the virtual machine up with them and starts
/// Android; from then on a launch goes straight to Android.
struct SpecsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                header
                notices
                VStack(alignment: .leading, spacing: 8) {
                    Text("Virtual machine").homeSectionHeading()
                    SystemControls(
                        guest: Binding(get: { model.specs }, set: { model.specsDraft = $0 }), host: model.host,
                        cameraLive: CameraSession.mode(choice: model.specs.camera, access: model.cameraAccess) == .live)
                    HomeGroup { ResolutionRow() } footer: { EmptyView() }
                }
                CapabilitiesSection()
            }
            .frame(maxWidth: 560)
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 20)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaBar(edge: .bottom) { startBar }
        // A camera that came without a change of access is planned for before
        // the person reads the graphics memory.
        .task { model.refreshCameraReserve() }
        .onCardHalf(.specs)
    }

    private var header: some View {
        VStack(spacing: 6) {
            StackMark(lit: false, width: 72)
                .padding(.bottom, 8)
            Text("Set up your virtual machine")
                .font(.title2.weight(.bold))
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text("Choose what it runs with. You can change these later.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
    }

    @ViewBuilder
    private var notices: some View {
        if !model.host.runsGuestGraphics {
            NoticeCard(
                symbol: "cpu", color: .orange,
                title: DeviceRequirement.title,
                text: DeviceRequirement.explanation(deviceName: model.host.name)
            )
        }
        if !model.canCreate {
            NoticeCard(
                symbol: "externaldrive.badge.exclamationmark", color: .orange,
                title: StartSpaceWords.title,
                text: String(localized: "Setting up the virtual machine needs \(Formats.size(bytes: model.createRequirementBytes)) of free space. This \(model.host.name) has \(Formats.size(bytes: model.host.freeStorageBytes)). Free up space in Settings › General › \(model.host.name) Storage.")
            )
        }
    }

    /// Start, at the foot of the page as it is on Home.
    private var startBar: some View {
        Button {
            model.createFromSpecs()
        } label: {
            Label("Start", systemImage: "play.fill")
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .font(.body.weight(.semibold))
        .foregroundStyle(.white)
        .background(Capsule().fill(Color.accentColor))
        .glassEffect(.regular.tint(Color.accentColor).interactive(), in: .capsule)
        .opacity(startable ? 1 : 0.4)
        .disabled(!startable)
        .accessibilityIdentifier("specs-start")
        .frame(maxWidth: 520)
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
        .background {
            LinearGradient(
                stops: [
                    .init(color: Color(.systemGroupedBackground).opacity(0), location: 0),
                    .init(color: Color(.systemGroupedBackground).opacity(0.92), location: 0.45),
                    .init(color: Color(.systemGroupedBackground), location: 1),
                ],
                startPoint: .top, endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        }
    }

    private var startable: Bool { model.canCreate && model.host.runsGuestGraphics && model.busy == nil }
}
