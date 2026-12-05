// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// How a start boots: Android, the one system the release carries.
public enum StartMode: String, Hashable, Codable, Sendable {
    case normal
}

/// Why a start takes as long as it does. An update is a normal start of a
/// newer Android; the instance on disk decides which a start is
/// (`StartPlan`).
public enum BootKind: Hashable, Sendable {
    case normal, firstStart, upgrade, restart
}

/// The one guest Andarium keeps: Android's data with the processors and
/// memory it runs with. Its data has no capacity: it takes the device's free
/// space (`GuestStorage`).
public struct Guest: Equatable, Codable, Sendable {
    public var cores: Int
    public var memoryMiB: Int
    /// The person's choice to share this device's microphone with the guest.
    /// Ask for a new guest; a switch stored before there were three choices
    /// reads as `PermissionChoice(storedSwitch:)`, as for the camera and the
    /// location.
    public var microphone: PermissionChoice
    /// The person's choice to share this device's cameras with the guest, read
    /// when the guest starts and never during a run (`CameraSession`).
    public var camera: PermissionChoice
    /// The person's choice to share this device's location with the guest's
    /// GNSS receiver.
    public var location: PermissionChoice
    /// The person's choice to let the guest play its haptics (Android's
    /// vibrator and haptic feedback) on this device's Taptic Engine. On for
    /// a new guest and for one stored before the switch existed. A game
    /// controller's rumble is the controller's and not governed by it.
    public var haptics: Bool
    /// The person's choice to start Android with root (Magisk), and what the
    /// application keeps beside it (`RootState`). Off for a new guest and for
    /// one stored before the switch existed.
    public var root = RootState()
    /// Whether iCloud and computer backups include the guest's files. Off by
    /// default: the guest is several GiB that Android can set up again.
    public var includeInBackups: Bool
    /// Whether Android's shared storage (/sdcard) is the host directory the
    /// Files app shows (`GuestLocations.sharedStorage`) rather than part of
    /// /data. Decided when the guest is created, so a guest never loses sight
    /// of its files; a guest stored before it existed keeps it in /data.
    public var sharedStorageInFiles: Bool
    /// How the guest reaches the network, read when it starts. The host's
    /// network for a new guest and for one stored before the choice existed;
    /// a guest keeps it through a factory reset.
    public var network: GuestNetworkMode

    // Measured when the guest is loaded; never stored.

    /// Data the guest has written: the space its storage occupies.
    public var usedBytes: UInt64 = 0

    /// A capacity an earlier version stored is not read, and a save drops it.
    private enum CodingKeys: String, CodingKey {
        case cores, memoryMiB, microphone
        case includeInBackups, location, haptics, camera, root
        case sharedStorageInFiles, network
    }

    public init(
        cores: Int, memoryMiB: Int, microphone: PermissionChoice = .ask, includeInBackups: Bool = false,
        location: PermissionChoice = .ask, haptics: Bool = true, camera: PermissionChoice = .ask,
        root: RootState = RootState(),
        sharedStorageInFiles: Bool = false, network: GuestNetworkMode = .standard, usedBytes: UInt64 = 0
    ) {
        self.cores = cores
        self.memoryMiB = memoryMiB
        self.microphone = microphone
        self.location = location
        self.haptics = haptics
        self.camera = camera
        self.root = root
        self.includeInBackups = includeInBackups
        self.sharedStorageInFiles = sharedStorageInFiles
        self.network = network
        self.usedBytes = usedBytes
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        cores = try values.decode(Int.self, forKey: .cores)
        memoryMiB = try values.decode(Int.self, forKey: .memoryMiB)
        microphone = PermissionChoice.decode(.microphone, in: values)
        location = PermissionChoice.decode(.location, in: values)
        includeInBackups = try values.decode(Bool.self, forKey: .includeInBackups)
        haptics = try values.decodeIfPresent(Bool.self, forKey: .haptics) ?? true
        camera = PermissionChoice.decode(.camera, in: values)
        root = try values.decodeIfPresent(RootState.self, forKey: .root) ?? RootState()
        sharedStorageInFiles = try values.decodeIfPresent(Bool.self, forKey: .sharedStorageInFiles) ?? false
        network = GuestNetworkMode(stored: try? values.decodeIfPresent(String.self, forKey: .network))
    }

    public var usedGiB: Double { Double(usedBytes) / Double(Limits.bytesPerGiB) }

    /// The same choices with nothing in it: what Android's own factory reset
    /// leaves behind, and what the specs page offers after a factory reset.
    public var erased: Guest {
        var guest = self
        guest.usedBytes = 0
        // The data held the Magisk app and what it was given: the choice stays
        // and the application's memory of them goes.
        guest.root.attention = nil
        guest.root.dataReplaced()
        return guest
    }

    /// A new guest with the host's choices, so setting one up asks for neither:
    /// every vCPU the host offers (its processors, at most the count the
    /// memory budget is measured for) and the default memory at that count.
    public static func fresh(on host: HostDevice) -> Guest {
        Guest(cores: host.processorCount, memoryMiB: host.memory.defaultMemoryMiB(vCPUs: host.processorCount))
    }

    /// The processor ruler's choice. Each added vCPU holds more of the
    /// process's memory, so raising the count takes memory above the new
    /// bound down to it; lowering the count leaves memory as it is.
    public mutating func setCores(_ count: Int, on host: HostDevice) {
        let raised = count > cores
        cores = count
        if raised { memoryMiB = min(memoryMiB, host.memory.maximumMiB(vCPUs: count)) }
    }

    /// The memory this guest loads with: a stored size below the minimum or
    /// above the bound of its vCPU count, or off the steps, comes to the
    /// nearest allowed size. A stored size of zero is none (a guest set up
    /// where no size could start, `TwoDiskStorage.save`) and takes the host's
    /// default for its vCPU count; where no size can start, zero.
    public func memoryWithinBound(on host: HostDevice) -> Guest {
        var guest = self
        let size = memoryMiB > 0 ? memoryMiB : host.memory.defaultMemoryMiB(vCPUs: cores)
        guest.memoryMiB = host.memory.clamped(size, vCPUs: cores)
        return guest
    }
}
