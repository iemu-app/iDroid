// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI

/// The shared ruler with Andarium's interface feedback.
struct Ruler: View {
    @Binding var index: Int
    let count: Int
    var floor: Int = 0
    var majorEvery: Int = 1
    var majorOffset: Int = 0
    var minorEvery: Int = 1
    var majorNumber: ((Int) -> Int)?
    let label: (Int) -> String
    var valueText: ((Int) -> String)?
    var warnFrom: Int?
    var severeFrom: Int?
    var accessibilityName: String = ""

    var body: some View {
        GuestRuler(
            index: $index, count: count, floor: floor, majorEvery: majorEvery, majorOffset: majorOffset,
            minorEvery: minorEvery, majorNumber: majorNumber, label: label, valueText: valueText,
            warnFrom: warnFrom, severeFrom: severeFrom, accessibilityName: accessibilityName
        )
        .rulerFeedback(index: index)
    }
}

private extension View {
    func rulerFeedback(index: Int) -> some View {
        self.interfaceFeedback(.selection, trigger: index)
    }
}

typealias UsageBar = GuestUsageBar

/// Processor, memory and graphics memory, the three rows of the System sheet.
/// The first two have their value on the right and a ruler beneath, and keep
/// the limits of the host: the processor count stops at the vCPUs the device
/// offers, and memory runs from 1.5 GiB to the bound of the chosen vCPU count,
/// with the bound said beneath it. The third is the estimate of the guest's
/// graphics memory (VRAM) for the chosen memory and vCPUs, which the host
/// reads from the runtime (`MemoryPolicy.graphicsMemoryMiB`); it is left out
/// where the host gives none. While Camera is on (`cameraLive`) it is the pool
/// the GPU is given, less what the camera's host-side memory takes out of it.
struct SystemControls: View {
    @Binding var guest: Guest
    let host: HostDevice
    var cameraLive = false

    var body: some View {
        VStack(spacing: 0) {
            processor
            // Where the process has no room for any virtual machine's window,
            // no memory is offered: the row and the estimate that follows it
            // are left out (`MemoryPolicy.hasRoom`).
            if host.memory.hasRoom(vCPUs: guest.cores) {
                Divider().padding(.leading, 58)
                memory
                if let vram = host.memory.graphicsMemoryMiB(
                    forMemory: guest.memoryMiB, vCPUs: guest.cores, cameraLive: cameraLive)
                {
                    Divider().padding(.leading, 58)
                    GraphicsMemoryRow(
                        estimateMiB: vram,
                        warns: host.memory.risk(guest.memoryMiB, vCPUs: guest.cores, cameraLive: cameraLive) != .none
                    )
                }
            }
        }
        .glassEffect(.regular, in: .rect(cornerRadius: 30))
    }

    private var processor: some View {
        ControlRow(
            title: String(localized: "Processor"), symbol: "cpu",
            value: CountWords.vcpus(guest.cores)
        ) {
            Ruler(
                index: Binding(get: { guest.cores - 1 }, set: { guest.setCores($0 + 1, on: host) }),
                count: host.processorCount,
                label: { "\($0 + 1)" },
                accessibilityName: String(localized: "Processor")
            )
        } note: {
            EmptyView()
        }
    }

    private var memory: some View {
        // The picker follows the vCPU count live: more vCPUs hold more of the
        // process's memory, so the top of the ruler falls as the count rises.
        let stops = host.memory.stops(vCPUs: guest.cores)
        // Whole gibibytes are the long, labelled ticks: the first one is this
        // many steps above the bottom of the ruler.
        let bottom = stops.first ?? Limits.minimumMemoryMiB
        let steps = (1024 - bottom % 1024) % 1024 / Limits.memoryStepMiB
        // Sizes past the graphics line (what a new guest gets, or more where
        // the graphics memory does not fall below 992 MiB above it) turn
        // orange, and past the size where iOS is likely to close Andarium red
        // where that is a higher one; the line beneath says why while the
        // chosen size is one of them, the worse risk alone. Both sizes follow
        // the vCPU count as the top does.
        // While Camera is on (`cameraLive`) the line follows the pool the
        // VRAM row shows, not the budget.
        let graphicsLineMiB = host.memory.graphicsLineMiB(vCPUs: guest.cores, cameraLive: cameraLive)
        let safeMiB = host.memory.safeMemoryMiB(vCPUs: guest.cores)
        let distinct = safeMiB > graphicsLineMiB
        let risk = host.memory.risk(guest.memoryMiB, vCPUs: guest.cores, cameraLive: cameraLive)
        return ControlRow(
            title: String(localized: "Memory"), symbol: "memorychip", value: Formats.size(mib: guest.memoryMiB)
        ) {
            Ruler(
                index: Binding(
                    get: { stops.lastIndex(where: { $0 <= guest.memoryMiB }) ?? 0 },
                    set: { guest.memoryMiB = stops[min(max($0, 0), stops.count - 1)] }
                ),
                count: stops.count,
                majorEvery: 1024 / Limits.memoryStepMiB,
                majorOffset: steps,
                minorEvery: 256 / Limits.memoryStepMiB,
                majorNumber: { stops[$0] / 1024 },
                label: { Formats.gibibytes(mib: stops[$0]) },
                valueText: { Formats.size(mib: stops[$0]) },
                warnFrom: stops.firstIndex { $0 > graphicsLineMiB },
                severeFrom: distinct ? stops.firstIndex { $0 > safeMiB } : nil,
                accessibilityName: String(localized: "Memory")
            )
        } note: {
            switch risk {
            case .closing:
                Label(MemoryWarning.note(safeMiB: safeMiB), systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(distinct ? Color.red : Color.orange)
            case .graphics:
                Label(
                    GraphicsMemoryWarning.note(aboveMiB: graphicsLineMiB), systemImage: "exclamationmark.triangle.fill"
                )
                .foregroundStyle(.orange)
            case .none:
                EmptyView()
            }
        }
    }
}

/// The third row of the System sheet: the estimate of the guest's graphics
/// memory, orange while the chosen memory leaves it short
/// (`MemoryPolicy.isShortOfGraphicsMemory`), with the note that it is not part
/// of the RAM.
struct GraphicsMemoryRow: View {
    let estimateMiB: Int
    let warns: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ControlHeader(
                title: GraphicsMemoryWarning.title, symbol: "cube",
                value: String(
                    localized: "\u{2248} \(Formats.size(mib: estimateMiB))",
                    comment:
                        "An estimated size of graphics memory, as in ≈ 1.68 GiB: the sign for about, then the size."),
                valueColor: warns ? .orange : .primary
            )
            Text(GraphicsMemoryWarning.separateNote)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }
}

/// An existing guest's storage, the third row of Home's Virtual machine
/// section: the space Android's data takes. Its folders have no capacity of
/// their own: they use the device's free storage, so the row has no button.
struct StorageRow: View {
    let guest: Guest

    var body: some View {
        SystemRow(
            symbol: "internaldrive", title: String(localized: "Storage"),
            subtitle: MeterWords.used(Formats.size(bytes: guest.usedBytes)),
            button: nil
        ) {
            Text("Android’s data uses this device’s free storage.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

/// Andarium's icon tile in a shared ruler header.
struct ControlHeader: View {
    let title: String
    let symbol: String
    let value: String
    var valueColor: Color = .primary

    var body: some View {
        GuestRulerHeader(title: title, value: value, valueColor: valueColor, icon: IconTile(symbol: symbol))
    }
}

struct ControlRow<Dial: View, Note: View>: View {
    let title: String
    let symbol: String
    let value: String
    var valueColor: Color = .primary
    @ViewBuilder var dial: Dial
    @ViewBuilder var note: Note

    var body: some View {
        GuestRulerRow(
            title: title, value: value, valueColor: valueColor, icon: IconTile(symbol: symbol)
        ) {
            dial
        } note: {
            note
        }
    }
}

/// A form-width sheet of a set size on iPad. On iPhone the detents decide.
nonisolated struct FixedSheetSizing: PresentationSizing {
    let width: CGFloat
    let height: CGFloat

    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        ProposedViewSize(width: width, height: height)
    }
}
