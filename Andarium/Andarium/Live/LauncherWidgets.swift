// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import CoreLocation
import SwiftUI
import UIKit

/// A widget on Home or the Today page. A long press offers to remove it, and
/// while Home is edited it takes no touch of its own.
struct LauncherWidgetView: View {
    let model: LauncherHomeModel
    let widget: LauncherWidget
    @State private var longer: CGFloat = 160

    var body: some View {
        let id = LauncherItemID.widget(widget.id)
        let corner = LauncherWidgetFace.corner
        let handle = LauncherItemHandle(item: LauncherLifted(id: id, place: .home), reach: .zero,
                                        picture: .seen(corner: corner), removes: true) { model.actions(on: widget) }
        LauncherWidgetFace(model: model, widget: widget)
            .contentShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay {
                if model.editing { Color.clear.contentShape(Rectangle()).onTapGesture {} }
            }
            .onGeometryChange(for: CGFloat.self) { max($0.size.width, $0.size.height) } action: { longer = $0 }
            .launcherEdited(id, in: model, at: .home, size: longer, corner: corner)
            .opacity(model.isAway(id, from: .home) ? 0 : 1)
            .launcherMarked(handle, in: model)
            .launcherActions(handle)
    }
}

/// What a widget shows: the built-in kinds drawn here (clock, search,
/// weather), an Android widget's own view or its placeholder
/// (`LauncherWidgetHosting`), or an empty slot for a kind this version does
/// not know.
struct LauncherWidgetFace: View {
    let model: LauncherHomeModel
    let widget: LauncherWidget
    /// For the gallery, which shows a widget that has nothing of its own yet.
    var sample = false
    static let corner: CGFloat = 22

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.corner, style: .continuous)
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.regularMaterial, in: shape)
            .clipShape(shape)
    }

    @ViewBuilder
    private var content: some View {
        switch widget.kind {
        case .clock:
            LauncherClockWidget(span: widget.span)
        case .search:
            LauncherSearchWidget(model: model)
        case .weather:
            LauncherWeatherWidget(source: model.weather, span: widget.span, sample: sample)
        case .android:
            if let view = model.androidWidgets?.view(for: widget) {
                LauncherHostedWidget(view: view)
            } else {
                LauncherAndroidWidget(model: model, widget: widget)
            }
        default:
            Image(systemName: "square.dashed")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }
}

/// The time and the date, in the device's language, region and 12 or 24
/// hour clock.
private struct LauncherClockWidget: View {
    let span: LauncherSpan

    var body: some View {
        TimelineView(.everyMinute) { context in
            VStack(spacing: 2) {
                Text(context.date, format: .dateTime.hour().minute())
                    .font(.system(size: span.columns >= 4 ? 56 : 40, weight: .light, design: .rounded))
                    .monospacedDigit()
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                Text(context.date, format: .dateTime.weekday(.wide).month(.wide).day())
                    .font(span.columns >= 4 ? .headline : .caption)
                    .foregroundStyle(.secondary)
                    .minimumScaleFactor(0.7)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .padding(10)
            .accessibilityElement(children: .combine)
        }
    }
}

/// A search box: it opens Home's search, which finds apps and offers a web
/// search.
private struct LauncherSearchWidget: View {
    let model: LauncherHomeModel

    var body: some View {
        Button { model.openSearch() } label: {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .accessibilityHidden(true)
                Text(String(localized: "Search"))
                Spacer()
            }
            .font(.title3)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The weather now where the device approximately is: the sky and the
/// temperature, in the region's unit.
private struct LauncherWeatherWidget: View {
    let source: LauncherWeatherSource?
    let span: LauncherSpan
    let sample: Bool

    private var state: LauncherWeatherSource.State {
        if case let .ready(report) = source?.state { return .ready(report) }
        return sample ? .ready(LauncherWeatherReport(celsius: 23, condition: .partlyCloudy, day: true))
            : source?.state ?? .waiting
    }

    var body: some View {
        Group {
            switch state {
            case .waiting:
                ProgressView()
            case .needsAccess:
                Button { source?.ask() } label: {
                    message(String(localized: "Allow Location"), symbol: "location")
                }
                .buttonStyle(.plain)
            case .denied:
                Button { LauncherWeatherSource.openSettings() } label: {
                    message(String(localized: "Location Is Off"), symbol: "location.slash")
                }
                .buttonStyle(.plain)
            case .failed:
                message(String(localized: "Weather Unavailable"), symbol: "cloud")
            case let .ready(report):
                forecast(report)
            }
        }
        .padding(12)
    }

    private func message(_ text: String, symbol: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.title2)
                .accessibilityHidden(true)
            Text(String(localized: "Weather"))
                .font(.caption.weight(.semibold))
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }

    private func forecast(_ report: LauncherWeatherReport) -> some View {
        let temperature = Measurement(value: report.celsius, unit: UnitTemperature.celsius)
            .formatted(.measurement(width: .narrow, usage: .weather, numberFormatStyle: .number.precision(.fractionLength(0))))
        let wide = span.columns >= 4
        return VStack(alignment: wide ? .leading : .center, spacing: 4) {
            HStack(spacing: 10) {
                Image(systemName: Self.symbol(report.condition, day: report.day))
                    .symbolRenderingMode(.multicolor)
                    .font(.system(size: wide ? 44 : 32))
                    .accessibilityHidden(true)
                Text(verbatim: temperature)
                    .font(.system(size: wide ? 44 : 32, weight: .light, design: .rounded))
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
            }
            Text(Self.name(report.condition))
                .font(wide ? .headline : .caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if wide {
                Text(verbatim: "Open-Meteo")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: wide ? .leading : .center)
        .accessibilityElement(children: .combine)
    }

    static func name(_ condition: LauncherWeatherCondition) -> String {
        switch condition {
        case .clear: String(localized: "weather.clear", defaultValue: "Clear")
        case .mainlyClear: String(localized: "Mostly Clear")
        case .partlyCloudy: String(localized: "Partly Cloudy")
        case .overcast: String(localized: "Cloudy")
        case .fog: String(localized: "Fog")
        case .drizzle: String(localized: "Drizzle")
        case .freezingDrizzle: String(localized: "Freezing Drizzle")
        case .rain: String(localized: "Rain")
        case .freezingRain: String(localized: "Freezing Rain")
        case .snow: String(localized: "Snow")
        case .snowGrains: String(localized: "Snow Grains")
        case .rainShowers: String(localized: "Rain Showers")
        case .snowShowers: String(localized: "Snow Showers")
        case .thunderstorm: String(localized: "Thunderstorm")
        case .thunderstormHail: String(localized: "Thunderstorm with Hail")
        case .unknown: String(localized: "Weather")
        }
    }

    static func symbol(_ condition: LauncherWeatherCondition, day: Bool) -> String {
        switch condition {
        case .clear: day ? "sun.max.fill" : "moon.stars.fill"
        case .mainlyClear, .partlyCloudy: day ? "cloud.sun.fill" : "cloud.moon.fill"
        case .overcast, .unknown: "cloud.fill"
        case .fog: "cloud.fog.fill"
        case .drizzle: "cloud.drizzle.fill"
        case .freezingDrizzle, .freezingRain: "cloud.sleet.fill"
        case .rain: "cloud.rain.fill"
        case .rainShowers: "cloud.heavyrain.fill"
        case .snow, .snowGrains, .snowShowers: "cloud.snow.fill"
        case .thunderstorm: "cloud.bolt.fill"
        case .thunderstormHail: "cloud.bolt.rain.fill"
        }
    }
}

/// An Android widget's own view, in its slot.
private struct LauncherHostedWidget: UIViewRepresentable {
    let view: UIView
    func makeUIView(context: Context) -> UIView { view }
    func updateUIView(_ view: UIView, context: Context) {}
}

/// An Android widget's slot: its app's icon where the launcher lists the
/// provider's package, and that Android widgets are not available.
private struct LauncherAndroidWidget: View {
    let model: LauncherHomeModel
    let widget: LauncherWidget

    var body: some View {
        let package = widget.provider?.component.packageName
        let app = model.apps.first { $0.component.packageName == package }
        VStack(spacing: 6) {
            if let app {
                LauncherIconImage(image: model.icons[app.component.identifier], app: app, size: 40)
            } else {
                Image(systemName: "square.grid.2x2")
                    .font(.title)
                    .accessibilityHidden(true)
            }
            Text(String(localized: "Android Widget"))
                .font(.caption.weight(.semibold))
            Text(String(localized: "Not Available"))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(8)
        .accessibilityElement(children: .combine)
    }
}

/// The weather widget's forecast, while a weather widget is on Home: the
/// device's location at reduced accuracy, read once per request, rounded to
/// a tenth of a degree and sent to Open-Meteo at most every half hour in the
/// process's life and only while Home shows (`LauncherWeather`). It asks for
/// the location only when the person adds the widget or taps it.
@Observable
final class LauncherWeatherSource: NSObject, CLLocationManagerDelegate {
    enum State: Equatable {
        case waiting
        case needsAccess
        case denied
        case failed
        case ready(LauncherWeatherReport)
    }

    private(set) var state = LauncherWeatherSource.last.map(State.ready) ?? .waiting
    var shown = false {
        didSet { if shown != oldValue { update() } }
    }

    @ObservationIgnored private var manager: CLLocationManager?
    /// The requests and the last forecast of the process, which a widget
    /// added again starts from.
    private static var schedule = LauncherWeatherSchedule()
    private static var last: LauncherWeatherReport?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var locating = false
    private static let session = URLSession(configuration: .ephemeral)

    /// The one manager, made on the first use: making it reads no location.
    private var locations: CLLocationManager {
        if let manager { return manager }
        let made = CLLocationManager()
        made.desiredAccuracy = kCLLocationAccuracyReduced
        made.delegate = self
        manager = made
        return made
    }

    /// Asks for the location if iOS has not asked yet, or opens Settings
    /// where the person turned it off.
    func ask() {
        switch locations.authorizationStatus {
        case .notDetermined: locations.requestWhenInUseAuthorization()
        case .denied, .restricted: break
        default: update()
        }
    }

    static func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    private func update() {
        timer?.cancel()
        timer = nil
        guard shown else { return }
        switch locations.authorizationStatus {
        case .notDetermined:
            if case .ready = state {} else { state = .needsAccess }
            return
        case .denied, .restricted:
            state = .denied
            return
        default:
            break
        }
        if case .needsAccess = state { state = .waiting }
        if case .denied = state { state = .waiting }
        let wait = Self.schedule.wait(at: Date())
        if wait == 0 { locate() }
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait > 0 ? wait : LauncherWeather.interval))
            guard !Task.isCancelled else { return }
            self?.update()
        }
    }

    private func locate() {
        guard !locating else { return }
        locating = true
        locations.requestLocation()
    }

    private func request(_ location: CLLocation) {
        let now = Date()
        guard shown, Self.schedule.due(at: now),
              let url = LauncherWeather.url(latitude: location.coordinate.latitude,
                                            longitude: location.coordinate.longitude)
        else { return }
        Self.schedule.requested(at: now)
        Task { [weak self] in
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            let data = try? await Self.session.data(for: request)
            let report = data.flatMap { ($0.1 as? HTTPURLResponse)?.statusCode == 200 ? LauncherWeather.report($0.0) : nil }
            guard let self else { return }
            if let report {
                Self.last = report
                self.state = .ready(report)
            } else if case .ready = self.state {
                // The last forecast stays until a later one replaces it.
            } else {
                self.state = .failed
            }
        }
    }

    // MARK: Core Location, on the main thread where the manager was made

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated { update() }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        MainActor.assumeIsolated {
            locating = false
            if let location = locations.last { request(location) }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        MainActor.assumeIsolated {
            locating = false
            if case .ready = state {} else if manager.authorizationStatus != .denied { state = .failed }
        }
    }
}
