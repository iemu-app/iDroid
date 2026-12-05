// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation

/// The guest's adb keys (`adb.keys`): the lines of its adb_keys, which is
/// their authority, listed, added and removed through the guest's host
/// services, which have Android's adb service do each change. Every request
/// is answered with the keys as they are afterwards.
@MainActor
final class GuestAdbKeys {
    enum Failure: Error, Equatable {
        /// No guest that offers its keys is connected, or it went away.
        case unavailable
        /// The guest did not answer in time.
        case timedOut
    }

    /// How long a request waits for the guest's answer.
    static let timeout = Duration.seconds(10)

    private var send: ((HostServicesMessage) -> Void)?
    private var next = 1
    private var waiting: [Int: CheckedContinuation<AdbKeysReply, any Error>] = [:]

    /// A guest that offers `adb.keys` is connected.
    var offered: Bool { send != nil }

    func connect(_ send: @escaping (HostServicesMessage) -> Void) {
        self.send = send
    }

    /// The guest went away: the requests it did not answer fail.
    func disconnect() {
        send = nil
        let failed = waiting
        waiting = [:]
        for continuation in failed.values { continuation.resume(throwing: Failure.unavailable) }
    }

    func perform(_ request: AdbKeysRequest) async throws -> AdbKeysReply {
        guard let send else { throw Failure.unavailable }
        let id = next
        next += 1
        let timer = Task { [weak self] in
            try await Task.sleep(for: Self.timeout)
            self?.waiting.removeValue(forKey: id)?.resume(throwing: Failure.timedOut)
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            waiting[id] = continuation
            send(.adbKeys(request: id, request))
        }
    }

    func answer(_ request: Int, _ reply: AdbKeysReply) {
        waiting.removeValue(forKey: request)?.resume(returning: reply)
    }
}
