// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The weather widget's forecast: Open-Meteo's current conditions (no key)
/// for the device's approximate location, rounded to a tenth of a degree
/// before it leaves the device, read at most every `interval` and only while
/// Home shows.
public enum LauncherWeather {
    public static let interval: TimeInterval = 30 * 60

    /// The request for a location; nil for one that is no place on Earth.
    public static func url(latitude: Double, longitude: Double) -> URL? {
        guard latitude.isFinite, longitude.isFinite, (-90...90).contains(latitude), (-180...180).contains(longitude)
        else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.open-meteo.com"
        components.path = "/v1/forecast"
        components.queryItems = [
            URLQueryItem(name: "latitude", value: tenth(latitude)),
            URLQueryItem(name: "longitude", value: tenth(longitude)),
            URLQueryItem(name: "current", value: "temperature_2m,weather_code,is_day"),
        ]
        return components.url
    }

    /// A coordinate to a tenth of a degree, written without the locale.
    static func tenth(_ degrees: Double) -> String {
        // Adding zero turns a negative zero positive.
        String(format: "%.1f", (degrees * 10).rounded() / 10 + 0)
    }

    /// The current conditions of Open-Meteo's answer.
    public static func report(_ data: Data) -> LauncherWeatherReport? {
        guard let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let current = fields["current"] as? [String: Any],
              let temperature = number(current["temperature_2m"]), temperature.isFinite,
              let code = number(current["weather_code"]), code.rounded() == code, abs(code) < 1000
        else { return nil }
        let day = number(current["is_day"]).map { $0 != 0 } ?? true
        return LauncherWeatherReport(celsius: temperature, condition: LauncherWeatherCondition(code: Int(code)), day: day)
    }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }
}

/// The weather now: the temperature in degrees Celsius, the sky, and
/// whether it is day.
public struct LauncherWeatherReport: Equatable, Sendable {
    public var celsius: Double
    public var condition: LauncherWeatherCondition
    public var day: Bool

    public init(celsius: Double, condition: LauncherWeatherCondition, day: Bool) {
        self.celsius = celsius
        self.condition = condition
        self.day = day
    }
}

/// The sky by WMO weather interpretation code (WMO 4677, as Open-Meteo
/// gives it).
public enum LauncherWeatherCondition: Equatable, Sendable {
    case clear, mainlyClear, partlyCloudy, overcast, fog
    case drizzle, freezingDrizzle, rain, freezingRain, snow, snowGrains
    case rainShowers, snowShowers, thunderstorm, thunderstormHail
    case unknown

    public init(code: Int) {
        self = switch code {
        case 0: .clear
        case 1: .mainlyClear
        case 2: .partlyCloudy
        case 3: .overcast
        case 45, 48: .fog
        case 51, 53, 55: .drizzle
        case 56, 57: .freezingDrizzle
        case 61, 63, 65: .rain
        case 66, 67: .freezingRain
        case 71, 73, 75: .snow
        case 77: .snowGrains
        case 80, 81, 82: .rainShowers
        case 85, 86: .snowShowers
        case 95: .thunderstorm
        case 96, 99: .thunderstormHail
        default: .unknown
        }
    }
}

/// When the weather is read: at most once every `LauncherWeather.interval`,
/// counting from each request, and only while Home shows.
public struct LauncherWeatherSchedule: Equatable, Sendable {
    public private(set) var lastRequest: Date?

    public init(lastRequest: Date? = nil) {
        self.lastRequest = lastRequest
    }

    /// How long until the next request may go; 0 when it may now.
    public func wait(at now: Date) -> TimeInterval {
        guard let lastRequest else { return 0 }
        // A clock set back before the last request lets the next one go.
        let since = now.timeIntervalSince(lastRequest)
        guard since >= 0 else { return 0 }
        return max(0, LauncherWeather.interval - since)
    }

    public func due(at now: Date) -> Bool {
        wait(at: now) == 0
    }

    public mutating func requested(at now: Date) {
        lastRequest = now
    }
}
