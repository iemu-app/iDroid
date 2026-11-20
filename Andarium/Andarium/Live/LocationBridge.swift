// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import CoreLocation
import Foundation
import Network
import UIKit

/// The device's location for Android's "gps" and "network" providers
/// (`locationRequest`). It runs only while one of them wants fixes, as
/// accurate as the more demanding one, and the person is asked for access
/// the first time one does while Andarium is in front.
@MainActor
final class LocationBridge: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private let send: (HostServicesMessage) -> Void
    private var gps = 0
    private var network = 0
    private var running = false

    init(send: @escaping (HostServicesMessage) -> Void) {
        self.send = send
        super.init()
        manager.delegate = self
    }

    func request(gps: Int, network: Int) {
        self.gps = gps
        self.network = network
        update()
    }

    func stop() {
        request(gps: 0, network: 0)
    }

    /// Andarium came to the front: a request that waited for the person can ask now.
    func update() {
        guard gps > 0 || network > 0 else {
            if running { manager.stopUpdatingLocation() }
            running = false
            return
        }
        switch manager.authorizationStatus {
        case .notDetermined:
            if UIApplication.shared.applicationState == .active { manager.requestWhenInUseAuthorization() }
            return
        case .authorizedAlways, .authorizedWhenInUse:
            break
        default:
            return
        }
        manager.desiredAccuracy = gps > 0 ? kCLLocationAccuracyBest : kCLLocationAccuracyHundredMeters
        manager.distanceFilter = kCLDistanceFilterNone
        if !running { manager.startUpdatingLocation() }
        running = true
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated { update() }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let last = locations.last else { return }
        let fix = Self.fix(last)
        MainActor.assumeIsolated { send(.locationFix(fix)) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {}

    private nonisolated static func fix(_ location: CLLocation) -> HostServicesMessage.LocationFix {
        let vertical = location.verticalAccuracy >= 0
        return HostServicesMessage.LocationFix(
            latitude: location.coordinate.latitude, longitude: location.coordinate.longitude,
            accuracy: max(0, location.horizontalAccuracy),
            time: Int(location.timestamp.timeIntervalSince1970 * 1000),
            altitude: vertical ? location.altitude : nil,
            verticalAccuracy: vertical ? location.verticalAccuracy : nil,
            speed: location.speed >= 0 ? location.speed : nil,
            speedAccuracy: location.speedAccuracy >= 0 ? location.speedAccuracy : nil,
            course: location.course >= 0 ? location.course : nil,
            courseAccuracy: location.courseAccuracy >= 0 ? location.courseAccuracy : nil)
    }
}

/// The device's network path, whose cost the guest's network takes on:
/// metered when the path is expensive (cellular, a personal hotspot) or
/// constrained (Low Data Mode).
nonisolated final class NetworkPathWatcher: @unchecked Sendable {
    private let monitor = NWPathMonitor()

    init(changed: @escaping @Sendable (Bool) -> Void) {
        monitor.pathUpdateHandler = { path in changed(path.isExpensive || path.isConstrained) }
        monitor.start(queue: DispatchQueue(label: "andarium-network-path"))
    }

    func stop() {
        monitor.cancel()
    }
}
