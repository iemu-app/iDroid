// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import CoreLocation
import Foundation
import MapKit

/// Android's geocoder (`geocode`), answered by MapKit's: a coordinate's
/// address, or the places a name stands for. The device knows a place's name,
/// city, region and formatted address, so the other fields of Android's
/// `Address` stay empty. Requests run one at a time, in arrival order.
@MainActor
final class GeocodeBridge {
    private let send: (HostServicesMessage) -> Void
    private var waiting: [(request: Int, geocode: HostServicesMessage.GeocodeRequest)] = []
    private var running: Task<Void, Never>?

    init(send: @escaping (HostServicesMessage) -> Void) {
        self.send = send
    }

    func request(_ request: Int, _ geocode: HostServicesMessage.GeocodeRequest) {
        waiting.append((request, geocode))
        next()
    }

    /// The guest went away: what waits is dropped, and the request in flight is
    /// not answered.
    func stop() {
        waiting.removeAll()
        running?.cancel()
        running = nil
    }

    private func next() {
        guard running == nil, !waiting.isEmpty else { return }
        let (request, geocode) = waiting.removeFirst()
        running = Task { [weak self] in
            let reply = await Self.answer(geocode)
            guard let self, !Task.isCancelled else { return }
            self.send(.geocodeReply(request: request, reply))
            self.running = nil
            self.next()
        }
    }

    private static func answer(_ geocode: HostServicesMessage.GeocodeRequest) async -> HostServicesMessage.GeocodeReply {
        let locale = geocode.locale.isEmpty ? nil : Locale(identifier: geocode.locale)
        do {
            let items: [MKMapItem]
            switch geocode.query {
            case let .reverse(latitude, longitude):
                guard let request = MKReverseGeocodingRequest(
                    location: CLLocation(latitude: latitude, longitude: longitude))
                else { return .addresses([]) }
                request.preferredLocale = locale
                items = try await request.mapItems
            case let .forward(name, bounds):
                guard let request = MKGeocodingRequest(addressString: name) else { return .addresses([]) }
                if let bounds, bounds.count == 4 {
                    let (south, west, north, east) = (bounds[0], bounds[1], bounds[2], bounds[3])
                    request.region = MKCoordinateRegion(
                        center: CLLocationCoordinate2D(latitude: (south + north) / 2, longitude: (west + east) / 2),
                        span: MKCoordinateSpan(latitudeDelta: abs(north - south), longitudeDelta: abs(east - west)))
                }
                request.preferredLocale = locale
                items = try await request.mapItems
            }
            return .addresses(items.prefix(max(1, geocode.maximum)).map(address))
        } catch let error as MKError where error.code == .placemarkNotFound {
            return .addresses([])
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private static func address(_ item: MKMapItem) -> HostServicesMessage.GeocodedAddress {
        let place = item.addressRepresentations
        let lines = (place?.fullAddress(includingRegion: true, singleLine: false) ?? item.address?.fullAddress)?
            .split(whereSeparator: \.isNewline).map(String.init) ?? []
        return HostServicesMessage.GeocodedAddress(
            latitude: item.location.coordinate.latitude, longitude: item.location.coordinate.longitude,
            name: item.name, locality: place?.cityName, countryCode: place?.region?.identifier,
            countryName: place?.regionName, lines: lines)
    }
}
