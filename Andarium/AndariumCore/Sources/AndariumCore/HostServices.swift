// SPDX-License-Identifier: GPL-2.0-or-later

import Darwin
import Foundation

/// What the host and the guest's host services application
/// (`app.iemu.idroid.host`) say on vsock 5567. Each frame is a little-endian
/// header length (1 through 64 KiB) and body length (at most 64 MiB), a UTF-8
/// JSON header whose `t` names the message, and the body. A side ignores a
/// message or a field it does not know.
public enum HostServicesMessage: Equatable, Sendable {
    /// The host says it first on each connection, and the guest answers.
    case hello(version: Int, capabilities: [String])
    /// Text on one side's clipboard, for the other's. `sensitive` is Android's
    /// `ClipDescription.EXTRA_IS_SENSITIVE`.
    case clipboard(text: String, sensitive: Bool)
    /// The device's clipboard has new text, whose `changeCount` is `id`. A
    /// guest that says `clipboard.offer` in its hello gets this in place of
    /// the text, which it asks for when an application reads its clipboard:
    /// the device asks the person before an application reads what another
    /// one copied.
    case clipboardOffer(id: Int)
    /// The guest asks for offer `id`'s text.
    case clipboardRead(request: Int, id: Int)
    /// The device's answer: nil when the clipboard moved on, holds no text,
    /// or the person declined.
    case clipboardReply(request: Int, text: String?)
    /// The host's appearance and languages, which the guest applies.
    case config(HostServicesConfig)
    /// What a person shared with "Share via iOS" in Android's share sheet.
    case share(text: String?, subject: String?, files: [SharedFile])
    /// The guest's keyboard service reports its editor.
    case keyboard(GuestKeyboardEvent)
    /// An edit for the guest's editor, numbered so its reports can be matched.
    case keyboardEdit(GuestKeyboardEdit, sequence: Int)
    /// How much of the bottom of the guest's screen the device's keyboard
    /// covers, in guest pixels; 0 with no on-screen keyboard.
    case keyboardHeight(pixels: Int)
    /// The person put the device's keyboard away.
    case keyboardDismissed
    /// An http(s) link an Android application opened. `callbackScheme` is
    /// the custom scheme of an OAuth request's redirect that an Android
    /// application takes, for a sign-in.
    case open(url: String, callbackScheme: String?)
    /// The redirect a sign-in ended with, for the Android application.
    case openResult(url: String)
    /// Paths in shared storage, relative to /sdcard, that the device changed
    /// and Android's media index should read again.
    case mediaScan(paths: [String])
    /// Android's system chooser: what is shared and the Android activities
    /// that take it, for the device's share sheet.
    case shareSheet(ShareSheet)
    /// The person picked one of the sheet's Android targets.
    case sharePick(session: Int, target: Int)
    /// The sheet closed without an Android target: cancelled, or shared with
    /// one of the device's own.
    case shareCancel(session: Int)
    /// Android ended the share first; the sheet goes away.
    case shareDismiss(session: Int)
    /// A request for the device's photo picker or for a file it lent.
    case photos(request: Int, PhotoRequest)
    /// The device's answer to one, or to a camera capture.
    case photosReply(request: Int, PhotoReply)
    /// An application in the guest asks for a photo or a video; answered
    /// with `photosReply`.
    case cameraCapture(request: Int, video: Bool, seconds: Int)
    /// The application left before the device answered: close the camera.
    case cameraDismiss(request: Int)
    /// The application left before the person picked: close the picker.
    case photosDismiss(request: Int)
    /// A file an Android application views, for the device's Quick Look.
    case preview(request: Int, Preview)
    /// A piece of a file outside shared storage, sent before its `preview`.
    case previewData(id: Int, offset: Int, data: Data)
    /// The person closed the preview, or the device cannot show the file
    /// (`error`).
    case previewReply(request: Int, error: String?)
    /// The Android side left first: close the preview.
    case previewDismiss(request: Int)
    /// The milliseconds between fixes Android's "gps" and "network" providers
    /// want, 0 for none; both 0 stops the device's location.
    case locationRequest(gps: Int, network: Int)
    /// A fix of the device's location.
    case locationFix(LocationFix)
    /// A request of Android's geocoder; answered with `geocodeReply`.
    case geocode(request: Int, GeocodeRequest)
    /// The device's answer to one.
    case geocodeReply(request: Int, GeocodeReply)
    /// The device's network: metered on a cellular, expensive or constrained
    /// path.
    case networkState(metered: Bool)
    /// The guest's name servers, for its users' lookups (`GuestDNS`): sent
    /// when the guest connects and whenever they change.
    case networkDNS(GuestDNS)
    /// An Android notification, for the device's; the same key again updates it.
    case notificationPost(GuestNotification)
    /// Android removed the notification.
    case notificationRemove(key: String)
    /// The person opened the notification on the device.
    case notificationOpen(key: String)
    /// The person cleared the notification on the device.
    case notificationDismiss(key: String)
    /// The guest's media session that the device's Now Playing shows: the
    /// first of Android's active sessions that plays, or else the first that
    /// is paused; nil when there is none. The same artwork id again keeps the
    /// artwork, which is sent only when it changes.
    case nowPlaying(NowPlaying?)
    /// A control the person used on the device, for the session's transport
    /// controls.
    case nowPlayingCommand(NowPlayingCommand)
    /// The device shows Android's display only through the runtime's copy of
    /// it, in the Picture in Picture window: the guest composes every layer
    /// itself, the hardware-decoded video it otherwise leaves to the device
    /// included, until this says otherwise or the host goes away. Only for a
    /// guest that offers `mirrorCapability`.
    case displayMirror(on: Bool)
    /// Whether Android's sound reaches its output, held a few seconds past
    /// the last sound so that a gap between two tracks is none. Only from a
    /// guest that offers `soundCapability`.
    case sound(playing: Bool)
    /// The application is leaving the foreground, and iOS holds the guest soon
    /// after: the guest ends its system apps that sit cached, so that it holds
    /// less memory while it is held. Only for a guest that offers
    /// `backgroundCapability`.
    case background
    /// Whether something keeps Android's screen on (an app's window or wake
    /// lock): the device stays awake only while it does, since Android's
    /// screen never times out by itself.
    case screenKeepOn(Bool)
    /// The Android activities that take what other applications share, for
    /// the device's share extension to list.
    case shareTargets([ReceiveTarget])
    /// A piece of what the device shares into Android, sent before its
    /// `shareReceive`: the files' bytes one after another.
    case shareData(id: Int, offset: Int, data: Data)
    /// What the person shared from another application on the device, for an
    /// Android activity (`target`, "package/class") or Android's own choice.
    case shareReceive(ShareReceive)
    /// An Android WebView the device shows with one of its own.
    case webView(WebViewMessage)
    /// The native launcher's Home and multitasking cards.
    case launcher(LauncherMessage)
    /// Android's text-to-speech engine asks for the device's voices; answered
    /// with `speechVoicesReply`.
    case speechVoices(request: Int)
    /// The device's voices, in the order the guest takes them
    /// (`GuestSpeech.listed`).
    case speechVoicesReply(request: Int, voices: [HostSpeechVoice])
    /// The device's voices changed: the guest asks for them again.
    case speechChanged
    /// Text for the device to speak, whose audio comes back as `speechData`
    /// and then `speechDone`.
    case speechSpeak(SpeechRequest)
    /// A piece of an utterance's audio: 16-bit little-endian mono PCM at
    /// `sampleRate` Hz.
    case speechData(id: Int, sampleRate: Int, data: Data)
    /// All of the utterance's audio has gone, or the device could not speak
    /// it (`error`).
    case speechDone(id: Int, error: String?)
    /// The guest has taken `bytes` of the utterance's audio in all; the host
    /// keeps no more than `GuestSpeech.window` bytes beyond that on the way.
    case speechAck(id: Int, bytes: Int)
    /// Android stopped the utterance: the device ends it and sends nothing more
    /// of it.
    case speechStop(id: Int)
    /// A text message, call or email an Android application asked for, for
    /// the device's Messages, Phone or Mail.
    case link(GuestLink)
    /// The host asks for the guest's adb keys or changes them; answered with
    /// `adbKeysReply`.
    case adbKeys(request: Int, AdbKeysRequest)
    /// The guest's adb keys after a request.
    case adbKeysReply(request: Int, AdbKeysReply)
    /// Android's spell checker asks about some texts; answered with
    /// `spellReply`.
    case spellCheck(request: Int, SpellRequest)
    /// For each text of the request, the words the device does not know.
    case spellReply(request: Int, typos: [[SpellTypo]])
    /// Android's accessibility tree and what the host's assistive
    /// technologies do with it (`AndroidAccessibilityMessage`).
    case accessibility(AndroidAccessibilityMessage)
    /// A message of a kind this side does not know.
    case unknown(type: String)

    public static let version = 1

    /// An Android activity that takes shared text or files, with its icon as PNG.
    public struct ReceiveTarget: Equatable, Sendable, Codable {
        /// "package/class".
        public var component: String
        public var label: String
        public var icon: Data
        /// The MIME patterns its filters take for one item and for several;
        /// nil from a guest that does not say.
        public var types: [String]?
        public var multipleTypes: [String]?

        public init(component: String, label: String, icon: Data, types: [String]? = nil,
                    multipleTypes: [String]? = nil) {
            self.component = component
            self.label = label
            self.icon = icon
            self.types = types
            self.multipleTypes = multipleTypes
        }
    }

    public struct ShareReceive: Equatable, Sendable {
        public struct File: Equatable, Sendable {
            public var name: String
            public var mime: String
            public var size: Int

            public init(name: String, mime: String, size: Int) {
                self.name = name
                self.mime = mime
                self.size = size
            }
        }

        public var id: Int
        public var target: String?
        public var text: String?
        public var subject: String?
        public var files: [File]

        public init(id: Int, target: String? = nil, text: String? = nil, subject: String? = nil, files: [File] = []) {
            self.id = id
            self.target = target
            self.text = text
            self.subject = subject
            self.files = files
        }
    }

    public struct GuestNotification: Equatable, Sendable {
        public var key: String
        public var package: String
        /// The application's label.
        public var app: String
        public var title: String
        public var text: String
        /// Milliseconds since 1970.
        public var when: Int
        /// The application's icon, PNG.
        public var icon: Data?

        public init(key: String, package: String, app: String, title: String, text: String, when: Int,
                    icon: Data? = nil) {
            self.key = key
            self.package = package
            self.app = app
            self.title = title
            self.text = text
            self.when = when
            self.icon = icon
        }
    }

    public struct NowPlaying: Equatable, Sendable {
        public enum State: String, Sendable {
            case playing, paused, buffering, stopped
        }

        /// What the session's transport controls take.
        public enum Action: String, Sendable, CaseIterable {
            case play, pause, toggle, seek, next, previous, stop
        }

        public var state: State
        public var package: String
        /// The application's label.
        public var app: String
        public var title: String
        public var artist: String
        public var album: String
        /// Milliseconds; 0 when the session does not say.
        public var duration: Int
        /// Milliseconds into the item when the guest sent this.
        public var position: Int
        /// The rate the position moves at while playing.
        public var speed: Double
        public var actions: Set<Action>
        /// The artwork's id, 0 for none.
        public var art: Int
        /// PNG; nil when the artwork is the last one sent or there is none.
        public var artwork: Data?

        public init(state: State, package: String, app: String, title: String, artist: String = "",
                    album: String = "", duration: Int = 0, position: Int = 0, speed: Double = 1,
                    actions: Set<Action> = [], art: Int = 0, artwork: Data? = nil) {
            self.state = state
            self.package = package
            self.app = app
            self.title = title
            self.artist = artist
            self.album = album
            self.duration = duration
            self.position = position
            self.speed = speed
            self.actions = actions
            self.art = art
            self.artwork = artwork
        }
    }

    public enum NowPlayingCommand: Equatable, Sendable {
        case play, pause, toggle, next, previous, stop
        /// To the position, in milliseconds.
        case seek(milliseconds: Int)
    }

    public struct LocationFix: Equatable, Sendable {
        public var latitude: Double
        public var longitude: Double
        /// Meters, horizontal.
        public var accuracy: Double
        /// Milliseconds since 1970.
        public var time: Int
        public var altitude: Double?
        public var verticalAccuracy: Double?
        /// Meters per second.
        public var speed: Double?
        public var speedAccuracy: Double?
        /// Degrees from north.
        public var course: Double?
        public var courseAccuracy: Double?

        public init(latitude: Double, longitude: Double, accuracy: Double, time: Int, altitude: Double? = nil,
                    verticalAccuracy: Double? = nil, speed: Double? = nil, speedAccuracy: Double? = nil,
                    course: Double? = nil, courseAccuracy: Double? = nil) {
            self.latitude = latitude
            self.longitude = longitude
            self.accuracy = accuracy
            self.time = time
            self.altitude = altitude
            self.verticalAccuracy = verticalAccuracy
            self.speed = speed
            self.speedAccuracy = speedAccuracy
            self.course = course
            self.courseAccuracy = courseAccuracy
        }
    }

    /// A coordinate to name, or a name to place: at most `maximum` addresses,
    /// in the language of `locale` (BCP 47).
    public struct GeocodeRequest: Equatable, Sendable {
        public enum Query: Equatable, Sendable {
            case reverse(latitude: Double, longitude: Double)
            /// `bounds` is south, west, north and east, in degrees.
            case forward(name: String, bounds: [Double]?)
        }

        public var query: Query
        public var maximum: Int
        public var locale: String

        public init(query: Query, maximum: Int, locale: String) {
            self.query = query
            self.maximum = maximum
            self.locale = locale
        }
    }

    /// One address, as Android's `Address` holds it; a field the device does
    /// not know is nil. `countryCode` is ISO 3166-1.
    public struct GeocodedAddress: Equatable, Sendable {
        public var latitude: Double?
        public var longitude: Double?
        public var name: String?
        public var thoroughfare: String?
        public var subThoroughfare: String?
        public var locality: String?
        public var subLocality: String?
        public var adminArea: String?
        public var subAdminArea: String?
        public var postalCode: String?
        public var countryCode: String?
        public var countryName: String?
        public var lines: [String]

        public init(latitude: Double? = nil, longitude: Double? = nil, name: String? = nil,
                    thoroughfare: String? = nil, subThoroughfare: String? = nil, locality: String? = nil,
                    subLocality: String? = nil, adminArea: String? = nil, subAdminArea: String? = nil,
                    postalCode: String? = nil, countryCode: String? = nil, countryName: String? = nil,
                    lines: [String] = []) {
            self.latitude = latitude
            self.longitude = longitude
            self.name = name
            self.thoroughfare = thoroughfare
            self.subThoroughfare = subThoroughfare
            self.locality = locality
            self.subLocality = subLocality
            self.adminArea = adminArea
            self.subAdminArea = subAdminArea
            self.postalCode = postalCode
            self.countryCode = countryCode
            self.countryName = countryName
            self.lines = lines
        }

        fileprivate var texts: [(String, String?)] {
            [("name", name), ("thoroughfare", thoroughfare), ("subThoroughfare", subThoroughfare),
             ("locality", locality), ("subLocality", subLocality), ("adminArea", adminArea),
             ("subAdminArea", subAdminArea), ("postalCode", postalCode), ("countryCode", countryCode),
             ("countryName", countryName)]
        }

        fileprivate var fields: [String: Any] {
            var fields: [String: Any] = [:]
            if let latitude, let longitude {
                fields["lat"] = latitude
                fields["lon"] = longitude
            }
            for case let (key, value?) in texts { fields[key] = value }
            if !lines.isEmpty { fields["lines"] = lines }
            return fields
        }

        fileprivate init(fields: [String: Any]) {
            func text(_ key: String) -> String? { fields[key] as? String }
            let latitude = (fields["lat"] as? NSNumber)?.doubleValue
            let longitude = (fields["lon"] as? NSNumber)?.doubleValue
            let located = latitude != nil && longitude != nil
            self.init(latitude: located ? latitude : nil, longitude: located ? longitude : nil, name: text("name"),
                      thoroughfare: text("thoroughfare"), subThoroughfare: text("subThoroughfare"),
                      locality: text("locality"), subLocality: text("subLocality"), adminArea: text("adminArea"),
                      subAdminArea: text("subAdminArea"), postalCode: text("postalCode"),
                      countryCode: text("countryCode"), countryName: text("countryName"),
                      lines: fields["lines"] as? [String] ?? [])
        }
    }

    /// The addresses found, none when nothing matched, or why the device could
    /// not look.
    public enum GeocodeReply: Equatable, Sendable {
        case addresses([GeocodedAddress])
        case failed(String)
    }

    /// What `preview` opens: a file in shared storage, by its path relative to
    /// shared storage, or the pieces `previewData` sent for `id`.
    public struct Preview: Equatable, Sendable {
        public var name: String
        public var mime: String
        public var path: String?
        public var id: Int?
        public var size: Int?

        public init(name: String, mime: String, path: String? = nil, id: Int? = nil, size: Int? = nil) {
            self.name = name
            self.mime = mime
            self.path = path
            self.id = id
            self.size = size
        }
    }
    public static let maximumHeader = 64 * 1024
    public static let maximumBody = 64 * 1024 * 1024
    public static let maximumClipboard = 1024 * 1024
    /// What a guest that takes `background` names in its hello, and the host
    /// in its own.
    public static let backgroundCapability = "background"
    /// What a guest that takes `display.mirror` names in its hello, and the
    /// host in its own.
    public static let mirrorCapability = "display.mirror"
    /// What a guest that reports `sound` names in its hello, and the host in
    /// its own.
    public static let soundCapability = "sound"

    public struct SharedFile: Equatable, Sendable {
        public var name: String
        public var mime: String
        public var data: Data

        public init(name: String, mime: String, data: Data) {
            self.name = name
            self.mime = mime
            self.data = data
        }
    }

    /// An Android activity the chooser offers, with its icon as PNG.
    public struct ShareTarget: Equatable, Sendable {
        public var id: Int
        public var label: String
        public var icon: Data

        public init(id: Int, label: String, icon: Data) {
            self.id = id
            self.label = label
            self.icon = icon
        }
    }

    public struct ShareSheet: Equatable, Sendable {
        public var session: Int
        public var title: String?
        public var text: String?
        public var subject: String?
        public var files: [SharedFile]
        public var targets: [ShareTarget]

        public init(session: Int, title: String? = nil, text: String? = nil, subject: String? = nil,
                    files: [SharedFile] = [], targets: [ShareTarget] = []) {
            self.session = session
            self.title = title
            self.text = text
            self.subject = subject
            self.files = files
            self.targets = targets
        }
    }

    public enum Failure: Error, Equatable {
        case tooLarge
        case malformed
    }

    /// The message's frame.
    public func frame() throws -> Data {
        var header: [String: Any]
        var body = Data()
        switch self {
        case let .hello(version, capabilities):
            header = ["t": "hello", "v": version, "caps": capabilities]
        case let .clipboard(text, sensitive):
            header = ["t": "clipboard", "mime": "text/plain", "sensitive": sensitive]
            body = Data(text.utf8)
            guard body.count <= Self.maximumClipboard else { throw Failure.tooLarge }
        case let .clipboardOffer(id):
            header = ["t": "clipboard.offer", "id": id]
        case let .clipboardRead(request, id):
            header = ["t": "clipboard.read", "req": request, "id": id]
        case let .clipboardReply(request, text):
            header = ["t": "clipboard.reply", "req": request]
            if let text {
                header["text"] = true
                body = Data(text.utf8)
                guard body.count <= Self.maximumClipboard else { throw Failure.tooLarge }
            }
        case let .config(config):
            header = ["t": "config"]
            if let night = config.night { header["night"] = night }
            if let locales = config.locales { header["locales"] = locales.joined(separator: ",") }
            if let fontScale = config.fontScale { header["fontScale"] = fontScale }
            if let hour24 = config.hour24 { header["hour24"] = hour24 }
        case let .share(text, subject, files):
            header = ["t": "share"]
            if let text { header["text"] = text }
            if let subject { header["subject"] = subject }
            if !files.isEmpty {
                header["files"] = files.map { ["name": $0.name, "mime": $0.mime, "size": $0.data.count] }
            }
            for file in files { body.append(file.data) }
        case let .keyboard(event):
            header = Self.header(event)
        case let .keyboardEdit(edit, sequence):
            header = Self.header(edit)
            header["seq"] = sequence
        case let .keyboardHeight(pixels):
            header = ["t": "ime.height", "px": pixels]
        case .keyboardDismissed:
            header = ["t": "ime.dismissed"]
        case let .open(url, callbackScheme):
            header = ["t": "open", "url": url]
            if let callbackScheme { header["callback"] = callbackScheme }
        case let .openResult(url):
            header = ["t": "open.result", "url": url]
        case let .mediaScan(paths):
            header = ["t": "media.scan", "paths": paths]
        case let .shareSheet(sheet):
            header = ["t": "share.sheet", "session": sheet.session]
            if let title = sheet.title { header["title"] = title }
            if let text = sheet.text { header["text"] = text }
            if let subject = sheet.subject { header["subject"] = subject }
            if !sheet.files.isEmpty {
                header["files"] = sheet.files.map { ["name": $0.name, "mime": $0.mime, "size": $0.data.count] }
            }
            header["targets"] = sheet.targets.map { ["id": $0.id, "label": $0.label, "icon": $0.icon.count] }
            for file in sheet.files { body.append(file.data) }
            for target in sheet.targets { body.append(target.icon) }
        case let .sharePick(session, target):
            header = ["t": "share.pick", "session": session, "target": target]
        case let .shareCancel(session):
            header = ["t": "share.cancel", "session": session]
        case let .shareDismiss(session):
            header = ["t": "share.dismiss", "session": session]
        case let .photos(request, photo):
            header = Self.header(photo)
            header["req"] = request
        case let .photosReply(request, reply):
            header = ["t": "photos.reply", "req": request]
            switch reply {
            case let .photo(jpeg):
                header["kind"] = "preview"
                body = jpeg
            case let .picked(files):
                header["picked"] = files.map { ["handle": $0.handle, "size": $0.size, "mime": $0.mime, "name": $0.name] }
            case let .video(handle, size, mime):
                header["handle"] = handle
                header["size"] = size
                header["mime"] = mime
            case let .data(data):
                header["kind"] = "data"
                body = data
            case let .error(message):
                header["error"] = message
            }
        case let .cameraCapture(request, video, seconds):
            header = ["t": "camera.capture", "req": request, "video": video, "seconds": seconds]
        case let .preview(request, preview):
            header = ["t": "preview", "req": request, "name": preview.name, "mime": preview.mime]
            if let path = preview.path { header["path"] = path }
            if let id = preview.id { header["id"] = id }
            if let size = preview.size { header["size"] = size }
        case let .previewData(id, offset, data):
            header = ["t": "preview.data", "id": id, "offset": offset]
            body = data
        case let .previewReply(request, error):
            header = ["t": "preview.reply", "req": request]
            if let error { header["error"] = error }
        case let .previewDismiss(request):
            header = ["t": "preview.dismiss", "req": request]
        case let .locationRequest(gps, network):
            header = ["t": "location.request", "gps": gps, "network": network]
        case let .locationFix(fix):
            header = ["t": "location.fix", "lat": fix.latitude, "lon": fix.longitude, "acc": fix.accuracy,
                      "time": fix.time]
            let optional: [(String, Double?)] = [
                ("alt", fix.altitude), ("vacc", fix.verticalAccuracy), ("speed", fix.speed),
                ("sacc", fix.speedAccuracy), ("course", fix.course), ("cacc", fix.courseAccuracy),
            ]
            for case let (key, value?) in optional { header[key] = value }
        case let .geocode(request, geocode):
            header = ["t": "geocode", "req": request, "max": geocode.maximum, "locale": geocode.locale]
            switch geocode.query {
            case let .reverse(latitude, longitude):
                header["lat"] = latitude
                header["lon"] = longitude
            case let .forward(name, bounds):
                header["name"] = name
                if let bounds { header["bounds"] = bounds }
            }
        case let .geocodeReply(request, reply):
            header = ["t": "geocode.reply", "req": request]
            switch reply {
            case let .addresses(addresses): header["results"] = addresses.map(\.fields)
            case let .failed(error): header["error"] = error
            }
        case let .networkState(metered):
            header = ["t": "network.state", "metered": metered]
        case let .networkDNS(dns):
            header = dns.fields
            header["t"] = "net.dns"
        case let .notificationPost(notification):
            header = ["t": "notification.post", "key": notification.key, "package": notification.package,
                      "app": notification.app, "title": notification.title, "text": notification.text,
                      "when": notification.when]
            body = notification.icon ?? Data()
        case let .notificationRemove(key):
            header = ["t": "notification.remove", "key": key]
        case let .notificationOpen(key):
            header = ["t": "notification.open", "key": key]
        case let .notificationDismiss(key):
            header = ["t": "notification.dismiss", "key": key]
        case let .nowPlaying(playing):
            guard let playing else {
                header = ["t": "nowplaying", "state": "none"]
                break
            }
            header = ["t": "nowplaying", "state": playing.state.rawValue, "package": playing.package,
                      "app": playing.app, "title": playing.title, "artist": playing.artist,
                      "album": playing.album, "duration": playing.duration, "position": playing.position,
                      "speed": playing.speed, "actions": NowPlaying.Action.allCases.filter(playing.actions.contains)
                          .map(\.rawValue), "art": playing.art]
            body = playing.artwork ?? Data()
        case let .displayMirror(on):
            header = ["t": "display.mirror", "on": on]
        case let .sound(playing):
            header = ["t": "sound", "playing": playing]
        case .background:
            header = ["t": "background"]
        case let .screenKeepOn(on):
            header = ["t": "screen.keep_on", "on": on]
        case let .nowPlayingCommand(command):
            let action: String
            switch command {
            case .play: action = "play"
            case .pause: action = "pause"
            case .toggle: action = "toggle"
            case .next: action = "next"
            case .previous: action = "previous"
            case .stop: action = "stop"
            case .seek: action = "seek"
            }
            header = ["t": "nowplaying.command", "action": action]
            if case let .seek(milliseconds) = command { header["position"] = milliseconds }
        case let .shareTargets(targets):
            header = ["t": "share.targets",
                      "targets": targets.map { target -> [String: Any] in
                          var entry: [String: Any] = ["component": target.component, "label": target.label,
                                                      "icon": target.icon.count]
                          if let types = target.types { entry["types"] = types }
                          if let types = target.multipleTypes { entry["multipleTypes"] = types }
                          return entry
                      }]
            for target in targets { body.append(target.icon) }
        case let .shareData(id, offset, data):
            header = ["t": "share.data", "id": id, "offset": offset]
            body = data
        case let .shareReceive(share):
            header = ["t": "share.receive", "id": share.id,
                      "files": share.files.map { ["name": $0.name, "mime": $0.mime, "size": $0.size] }]
            if let target = share.target { header["target"] = target }
            if let text = share.text { header["text"] = text }
            if let subject = share.subject { header["subject"] = subject }
        case let .cameraDismiss(request):
            header = ["t": "camera.dismiss", "req": request]
        case let .photosDismiss(request):
            header = ["t": "photos.dismiss", "req": request]
        case let .webView(message):
            (header, body) = message.encoded()
        case let .launcher(message):
            (header, body) = message.encoded()
        case let .speechVoices(request):
            header = ["t": "speech.voices", "req": request]
        case let .speechVoicesReply(request, voices):
            header = ["t": "speech.reply", "req": request,
                      "voices": voices.map {
                          ["id": $0.identifier, "name": $0.name, "lang": $0.language, "quality": $0.quality.android]
                      }]
        case .speechChanged:
            header = ["t": "speech.changed"]
        case let .speechSpeak(request):
            header = ["t": "speech.speak", "id": request.id, "rate": request.rate, "pitch": request.pitch]
            if let voice = request.voice { header["voice"] = voice }
            if let language = request.language { header["lang"] = language }
            body = Data(request.text.utf8)
        case let .speechData(id, sampleRate, data):
            header = ["t": "speech.data", "id": id, "hz": sampleRate]
            body = data
        case let .speechDone(id, error):
            header = ["t": "speech.done", "id": id]
            if let error { header["error"] = error }
        case let .speechAck(id, bytes):
            header = ["t": "speech.ack", "id": id, "bytes": bytes]
        case let .speechStop(id):
            header = ["t": "speech.stop", "id": id]
        case let .link(link):
            header = ["t": "link", "url": link.url]
            if let body = link.body { header["body"] = body }
            if let subject = link.subject { header["subject"] = subject }
            if !link.to.isEmpty { header["to"] = link.to }
            if !link.cc.isEmpty { header["cc"] = link.cc }
            if !link.bcc.isEmpty { header["bcc"] = link.bcc }
        case let .adbKeys(request, keys):
            header = keys.header(request: request)
        case let .adbKeysReply(request, reply):
            header = reply.header(request: request)
        case let .spellCheck(request, spell):
            header = spell.header(request: request)
        case let .spellReply(request, typos):
            header = SpellTypo.header(request: request, typos: typos)
        case let .accessibility(message):
            (header, body) = message.encoded()
        case let .unknown(type):
            header = ["t": type]
        }
        let encoded = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
        guard encoded.count <= Self.maximumHeader, body.count <= Self.maximumBody else { throw Failure.tooLarge }
        var frame = Data(capacity: 8 + encoded.count + body.count)
        for length in [UInt32(encoded.count), UInt32(body.count)] {
            withUnsafeBytes(of: length.littleEndian) { frame.append(contentsOf: $0) }
        }
        frame.append(encoded)
        frame.append(body)
        return frame
    }

    /// The message a frame's header and body hold.
    static func decode(header: Data, body: Data) throws -> HostServicesMessage {
        guard let fields = (try? JSONSerialization.jsonObject(with: header)) as? [String: Any],
              let type = fields["t"] as? String
        else { throw Failure.malformed }
        switch type {
        case "hello":
            return .hello(version: fields["v"] as? Int ?? 0, capabilities: fields["caps"] as? [String] ?? [])
        case "clipboard":
            guard body.count <= maximumClipboard, let text = String(data: body, encoding: .utf8) else {
                throw Failure.malformed
            }
            return .clipboard(text: text, sensitive: fields["sensitive"] as? Bool ?? false)
        case "clipboard.offer":
            guard let id = fields["id"] as? Int else { throw Failure.malformed }
            return .clipboardOffer(id: id)
        case "clipboard.read":
            guard let request = fields["req"] as? Int, let id = fields["id"] as? Int else { throw Failure.malformed }
            return .clipboardRead(request: request, id: id)
        case "clipboard.reply":
            guard let request = fields["req"] as? Int else { throw Failure.malformed }
            guard fields["text"] as? Bool ?? false else { return .clipboardReply(request: request, text: nil) }
            guard body.count <= maximumClipboard, let text = String(data: body, encoding: .utf8) else {
                throw Failure.malformed
            }
            return .clipboardReply(request: request, text: text)
        case "config":
            let locales = (fields["locales"] as? String).map {
                $0.split(separator: ",").map { String($0) }.filter { !$0.isEmpty }
            }
            return .config(HostServicesConfig(
                night: fields["night"] as? Bool, locales: locales,
                fontScale: (fields["fontScale"] as? NSNumber)?.doubleValue, hour24: fields["hour24"] as? Bool))
        case "share":
            var files: [SharedFile] = []
            var offset = body.startIndex
            for entry in fields["files"] as? [[String: Any]] ?? [] {
                guard let size = entry["size"] as? Int, size >= 0, body.endIndex - offset >= size else {
                    throw Failure.malformed
                }
                files.append(SharedFile(
                    name: entry["name"] as? String ?? "", mime: entry["mime"] as? String ?? "",
                    data: body.subdata(in: offset..<(offset + size))))
                offset += size
            }
            guard offset == body.endIndex else { throw Failure.malformed }
            return .share(text: fields["text"] as? String, subject: fields["subject"] as? String, files: files)
        case "ime.start", "ime.selection", "ime.cursor", "ime.hide":
            return .keyboard(try keyboardEvent(type, fields))
        case "ime.commit", "ime.compose", "ime.finish", "ime.replace", "ime.delete", "ime.key":
            return .keyboardEdit(try keyboardEdit(type, fields), sequence: fields["seq"] as? Int ?? 0)
        case "ime.height":
            return .keyboardHeight(pixels: fields["px"] as? Int ?? 0)
        case "ime.dismissed":
            return .keyboardDismissed
        case "open":
            guard let url = fields["url"] as? String else { throw Failure.malformed }
            return .open(url: url, callbackScheme: fields["callback"] as? String)
        case "open.result":
            guard let url = fields["url"] as? String else { throw Failure.malformed }
            return .openResult(url: url)
        case "media.scan":
            return .mediaScan(paths: fields["paths"] as? [String] ?? [])
        case "share.sheet":
            var offset = body.startIndex
            func take(_ size: Any?) throws -> Data {
                guard let size = size as? Int, size >= 0, body.endIndex - offset >= size else {
                    throw Failure.malformed
                }
                defer { offset += size }
                return body.subdata(in: offset..<(offset + size))
            }
            var files: [SharedFile] = []
            for entry in fields["files"] as? [[String: Any]] ?? [] {
                files.append(SharedFile(name: entry["name"] as? String ?? "", mime: entry["mime"] as? String ?? "",
                                        data: try take(entry["size"])))
            }
            var targets: [ShareTarget] = []
            for entry in fields["targets"] as? [[String: Any]] ?? [] {
                guard let id = entry["id"] as? Int else { throw Failure.malformed }
                targets.append(ShareTarget(id: id, label: entry["label"] as? String ?? "", icon: try take(entry["icon"])))
            }
            guard offset == body.endIndex, let session = fields["session"] as? Int else { throw Failure.malformed }
            return .shareSheet(ShareSheet(
                session: session, title: fields["title"] as? String, text: fields["text"] as? String,
                subject: fields["subject"] as? String, files: files, targets: targets))
        case "photos.read", "photos.close", "photos.pick":
            guard let request = fields["req"] as? Int else { throw Failure.malformed }
            return .photos(request: request, try photoRequest(type, fields))
        case "photos.reply":
            guard let request = fields["req"] as? Int else { throw Failure.malformed }
            return .photosReply(request: request, try photoReply(fields, body))
        case "camera.capture":
            guard let request = fields["req"] as? Int else { throw Failure.malformed }
            return .cameraCapture(request: request, video: fields["video"] as? Bool ?? false,
                                  seconds: max(0, fields["seconds"] as? Int ?? 0))
        case "preview":
            guard let request = fields["req"] as? Int else { throw Failure.malformed }
            return .preview(request: request, Preview(
                name: fields["name"] as? String ?? "file", mime: fields["mime"] as? String ?? "",
                path: fields["path"] as? String, id: fields["id"] as? Int, size: fields["size"] as? Int))
        case "preview.data":
            guard let id = fields["id"] as? Int, let offset = fields["offset"] as? Int else { throw Failure.malformed }
            return .previewData(id: id, offset: offset, data: body)
        case "preview.reply":
            guard let request = fields["req"] as? Int else { throw Failure.malformed }
            return .previewReply(request: request, error: fields["error"] as? String)
        case "preview.dismiss":
            guard let request = fields["req"] as? Int else { throw Failure.malformed }
            return .previewDismiss(request: request)
        case "location.request":
            return .locationRequest(gps: fields["gps"] as? Int ?? 0, network: fields["network"] as? Int ?? 0)
        case "location.fix":
            func number(_ key: String) -> Double? { (fields[key] as? NSNumber)?.doubleValue }
            guard let latitude = number("lat"), let longitude = number("lon") else { throw Failure.malformed }
            return .locationFix(LocationFix(
                latitude: latitude, longitude: longitude, accuracy: number("acc") ?? 0,
                time: fields["time"] as? Int ?? 0, altitude: number("alt"), verticalAccuracy: number("vacc"),
                speed: number("speed"), speedAccuracy: number("sacc"), course: number("course"),
                courseAccuracy: number("cacc")))
        case "geocode":
            guard let request = fields["req"] as? Int else { throw Failure.malformed }
            let query: GeocodeRequest.Query
            if let latitude = (fields["lat"] as? NSNumber)?.doubleValue,
               let longitude = (fields["lon"] as? NSNumber)?.doubleValue {
                query = .reverse(latitude: latitude, longitude: longitude)
            } else if let name = fields["name"] as? String {
                let bounds = (fields["bounds"] as? [NSNumber])?.map(\.doubleValue)
                guard bounds == nil || bounds?.count == 4 else { throw Failure.malformed }
                query = .forward(name: name, bounds: bounds)
            } else {
                throw Failure.malformed
            }
            return .geocode(request: request, GeocodeRequest(
                query: query, maximum: max(1, fields["max"] as? Int ?? 1), locale: fields["locale"] as? String ?? ""))
        case "geocode.reply":
            guard let request = fields["req"] as? Int else { throw Failure.malformed }
            if let error = fields["error"] as? String { return .geocodeReply(request: request, .failed(error)) }
            let results = fields["results"] as? [[String: Any]] ?? []
            return .geocodeReply(request: request, .addresses(results.map(GeocodedAddress.init(fields:))))
        case "network.state":
            return .networkState(metered: fields["metered"] as? Bool ?? false)
        case "net.dns":
            return .networkDNS(try GuestDNS(fields: fields))
        case "notification.post":
            guard let key = fields["key"] as? String else { throw Failure.malformed }
            return .notificationPost(GuestNotification(
                key: key, package: fields["package"] as? String ?? "", app: fields["app"] as? String ?? "",
                title: fields["title"] as? String ?? "", text: fields["text"] as? String ?? "",
                when: fields["when"] as? Int ?? 0, icon: body.isEmpty ? nil : body))
        case "share.targets":
            var offset = 0
            var targets: [ReceiveTarget] = []
            for entry in fields["targets"] as? [[String: Any]] ?? [] {
                guard let component = entry["component"] as? String, let size = entry["icon"] as? Int, size >= 0,
                      offset + size <= body.count
                else { throw Failure.malformed }
                let start = body.startIndex + offset
                targets.append(ReceiveTarget(component: component, label: entry["label"] as? String ?? component,
                                             icon: Data(body[start..<start + size]),
                                             types: entry["types"] as? [String],
                                             multipleTypes: entry["multipleTypes"] as? [String]))
                offset += size
            }
            return .shareTargets(targets)
        case "share.data":
            guard let id = fields["id"] as? Int, let offset = fields["offset"] as? Int else { throw Failure.malformed }
            return .shareData(id: id, offset: offset, data: body)
        case "share.receive":
            guard let id = fields["id"] as? Int else { throw Failure.malformed }
            let files = try (fields["files"] as? [[String: Any]] ?? []).map { entry in
                guard let name = entry["name"] as? String, let size = entry["size"] as? Int, size >= 0 else {
                    throw Failure.malformed
                }
                return ShareReceive.File(name: name, mime: entry["mime"] as? String ?? "application/octet-stream", size: size)
            }
            return .shareReceive(ShareReceive(id: id, target: fields["target"] as? String, text: fields["text"] as? String,
                                              subject: fields["subject"] as? String, files: files))
        case "screen.keep_on":
            guard let on = fields["on"] as? Bool else { throw Failure.malformed }
            return .screenKeepOn(on)
        case "nowplaying":
            let state = fields["state"] as? String ?? "none"
            guard state != "none" else { return .nowPlaying(nil) }
            guard let known = NowPlaying.State(rawValue: state) else { return .nowPlaying(nil) }
            return .nowPlaying(NowPlaying(
                state: known, package: fields["package"] as? String ?? "", app: fields["app"] as? String ?? "",
                title: fields["title"] as? String ?? "", artist: fields["artist"] as? String ?? "",
                album: fields["album"] as? String ?? "", duration: max(0, fields["duration"] as? Int ?? 0),
                position: max(0, fields["position"] as? Int ?? 0),
                speed: (fields["speed"] as? NSNumber)?.doubleValue ?? 1,
                actions: Set((fields["actions"] as? [String] ?? []).compactMap(NowPlaying.Action.init(rawValue:))),
                art: fields["art"] as? Int ?? 0, artwork: body.isEmpty ? nil : body))
        case "display.mirror":
            guard let on = fields["on"] as? Bool else { throw Failure.malformed }
            return .displayMirror(on: on)
        case "sound":
            guard let playing = fields["playing"] as? Bool else { throw Failure.malformed }
            return .sound(playing: playing)
        case "background":
            return .background
        case "nowplaying.command":
            switch fields["action"] as? String {
            case "play": return .nowPlayingCommand(.play)
            case "pause": return .nowPlayingCommand(.pause)
            case "toggle": return .nowPlayingCommand(.toggle)
            case "next": return .nowPlayingCommand(.next)
            case "previous": return .nowPlayingCommand(.previous)
            case "stop": return .nowPlayingCommand(.stop)
            case "seek":
                guard let position = fields["position"] as? Int else { throw Failure.malformed }
                return .nowPlayingCommand(.seek(milliseconds: max(0, position)))
            default: return .unknown(type: type)
            }
        case "notification.remove", "notification.open", "notification.dismiss":
            guard let key = fields["key"] as? String else { throw Failure.malformed }
            switch type {
            case "notification.remove": return .notificationRemove(key: key)
            case "notification.open": return .notificationOpen(key: key)
            default: return .notificationDismiss(key: key)
            }
        case "camera.dismiss":
            guard let request = fields["req"] as? Int else { throw Failure.malformed }
            return .cameraDismiss(request: request)
        case "photos.dismiss":
            guard let request = fields["req"] as? Int else { throw Failure.malformed }
            return .photosDismiss(request: request)
        case "share.pick", "share.cancel", "share.dismiss":
            guard let session = fields["session"] as? Int else { throw Failure.malformed }
            switch type {
            case "share.pick":
                guard let target = fields["target"] as? Int else { throw Failure.malformed }
                return .sharePick(session: session, target: target)
            case "share.cancel": return .shareCancel(session: session)
            default: return .shareDismiss(session: session)
            }
        case "speech.voices":
            guard let request = fields["req"] as? Int else { throw Failure.malformed }
            return .speechVoices(request: request)
        case "speech.reply":
            guard let request = fields["req"] as? Int else { throw Failure.malformed }
            let voices = try (fields["voices"] as? [[String: Any]] ?? []).map { entry in
                guard let id = entry["id"] as? String, let language = entry["lang"] as? String else {
                    throw Failure.malformed
                }
                return HostSpeechVoice(identifier: id, name: entry["name"] as? String ?? id, language: language,
                                   quality: .init(android: entry["quality"] as? Int ?? 0))
            }
            return .speechVoicesReply(request: request, voices: voices)
        case "speech.changed":
            return .speechChanged
        case "speech.speak":
            guard let id = fields["id"] as? Int, let text = String(data: body, encoding: .utf8) else {
                throw Failure.malformed
            }
            return .speechSpeak(SpeechRequest(
                id: id, text: text, voice: fields["voice"] as? String, language: fields["lang"] as? String,
                rate: fields["rate"] as? Int ?? 100, pitch: fields["pitch"] as? Int ?? 100))
        case "speech.data":
            guard let id = fields["id"] as? Int, let rate = fields["hz"] as? Int, rate > 0, body.count % 2 == 0 else {
                throw Failure.malformed
            }
            return .speechData(id: id, sampleRate: rate, data: body)
        case "speech.done":
            guard let id = fields["id"] as? Int else { throw Failure.malformed }
            return .speechDone(id: id, error: fields["error"] as? String)
        case "speech.ack":
            guard let id = fields["id"] as? Int, let bytes = fields["bytes"] as? Int else { throw Failure.malformed }
            return .speechAck(id: id, bytes: max(0, bytes))
        case "speech.stop":
            guard let id = fields["id"] as? Int else { throw Failure.malformed }
            return .speechStop(id: id)
        case "link":
            guard let url = fields["url"] as? String else { throw Failure.malformed }
            return .link(GuestLink(url: url, body: fields["body"] as? String, subject: fields["subject"] as? String,
                                   to: fields["to"] as? [String] ?? [], cc: fields["cc"] as? [String] ?? [],
                                   bcc: fields["bcc"] as? [String] ?? []))
        case "adb.keys", "adb.keys.add", "adb.keys.remove":
            guard let request = fields["req"] as? Int, let keys = AdbKeysRequest.decode(type, fields) else {
                throw Failure.malformed
            }
            return .adbKeys(request: request, keys)
        case "spell.check":
            guard let request = fields["req"] as? Int, let spell = SpellRequest.decode(fields) else {
                throw Failure.malformed
            }
            return .spellCheck(request: request, spell)
        case "spell.reply":
            guard let request = fields["req"] as? Int, let typos = SpellTypo.decode(fields) else {
                throw Failure.malformed
            }
            return .spellReply(request: request, typos: typos)
        case "adb.keys.reply":
            guard let request = fields["req"] as? Int, let reply = AdbKeysReply.decode(fields) else {
                throw Failure.malformed
            }
            return .adbKeysReply(request: request, reply)
        default:
            if type.hasPrefix("webview."), let message = try WebViewMessage.decode(type, fields, body) {
                return .webView(message)
            }
            if type.hasPrefix("launcher."), let message = try LauncherMessage.decode(type, fields, body) {
                return .launcher(message)
            }
            if type.hasPrefix("a11y."), let message = AndroidAccessibilityMessage.decode(type, fields, body) {
                return .accessibility(message)
            }
            return .unknown(type: type)
        }
    }

    private static func header(_ request: PhotoRequest) -> [String: Any] {
        switch request {
        case let .read(handle, offset, length):
            ["t": "photos.read", "handle": handle, "offset": offset, "length": length]
        case let .close(handle): ["t": "photos.close", "handle": handle]
        case let .pick(maximum, filter): ["t": "photos.pick", "max": maximum, "filter": filter.rawValue]
        }
    }

    private static func photoRequest(_ type: String, _ fields: [String: Any]) throws -> PhotoRequest {
        func int(_ key: String) throws -> Int {
            guard let value = fields[key] as? Int else { throw Failure.malformed }
            return value
        }
        switch type {
        case "photos.read": return .read(handle: try int("handle"), offset: try int("offset"), length: try int("length"))
        case "photos.pick":
            return .pick(maximum: max(0, fields["max"] as? Int ?? 1),
                         filter: PhotoPickFilter(rawValue: fields["filter"] as? String ?? "") ?? .any)
        default: return .close(handle: try int("handle"))
        }
    }

    private static func photoReply(_ fields: [String: Any], _ body: Data) throws -> PhotoReply {
        if let error = fields["error"] as? String { return .error(error) }
        if let picked = fields["picked"] as? [[String: Any]] {
            return .picked(try picked.map { file in
                guard let handle = file["handle"] as? Int else { throw Failure.malformed }
                return PickedPhoto(handle: handle, size: file["size"] as? Int ?? 0,
                                   mime: file["mime"] as? String ?? "application/octet-stream",
                                   name: file["name"] as? String ?? "file")
            })
        }
        if let handle = fields["handle"] as? Int {
            return .video(handle: handle, size: fields["size"] as? Int ?? 0, mime: fields["mime"] as? String ?? "")
        }
        switch fields["kind"] as? String {
        case "preview": return .photo(jpeg: body)
        case "data": return .data(body)
        default: throw Failure.malformed
        }
    }

    private static func header(_ event: GuestKeyboardEvent) -> [String: Any] {
        func context(_ context: GuestKeyboardContext, into header: inout [String: Any]) {
            header["before"] = context.before
            header["selected"] = context.selected
            header["after"] = context.after
            header["seq"] = context.sequence
            if let composing = context.composing { header["composing"] = [composing.lowerBound, composing.upperBound] }
        }
        switch event {
        case let .start(editor, value):
            var header: [String: Any] = [
                "t": "ime.start", "inputType": editor.inputType, "imeOptions": editor.imeOptions,
                "action": editor.action,
            ]
            if let label = editor.actionLabel { header["actionLabel"] = label }
            if let hint = editor.hint { header["hint"] = hint }
            context(value, into: &header)
            return header
        case let .selection(value):
            var header: [String: Any] = ["t": "ime.selection"]
            context(value, into: &header)
            return header
        case let .cursor(x, y, width, height):
            return ["t": "ime.cursor", "x": x, "y": y, "w": width, "h": height]
        case .hide:
            return ["t": "ime.hide"]
        }
    }

    private static func header(_ edit: GuestKeyboardEdit) -> [String: Any] {
        switch edit {
        case let .commit(text): ["t": "ime.commit", "text": text]
        case let .compose(text): ["t": "ime.compose", "text": text]
        case .finish: ["t": "ime.finish"]
        case let .replace(before, after, text): ["t": "ime.replace", "before": before, "after": after, "text": text]
        case .delete: ["t": "ime.delete"]
        case let .key(code, meta): ["t": "ime.key", "code": code, "meta": meta]
        }
    }

    private static func keyboardEvent(_ type: String, _ fields: [String: Any]) throws -> GuestKeyboardEvent {
        func context() throws -> GuestKeyboardContext {
            var composing: Range<Int>?
            if let bounds = fields["composing"] as? [Int] {
                guard bounds.count == 2, bounds[0] <= bounds[1] else { throw Failure.malformed }
                composing = bounds[0]..<bounds[1]
            }
            return GuestKeyboardContext(
                before: fields["before"] as? String ?? "", selected: fields["selected"] as? String ?? "",
                after: fields["after"] as? String ?? "", composing: composing, sequence: fields["seq"] as? Int ?? 0)
        }
        switch type {
        case "ime.start":
            return .start(GuestKeyboardEditor(
                inputType: fields["inputType"] as? Int ?? 0, imeOptions: fields["imeOptions"] as? Int ?? 0,
                action: fields["action"] as? Int ?? 0, actionLabel: fields["actionLabel"] as? String,
                hint: fields["hint"] as? String), try context())
        case "ime.selection":
            return .selection(try context())
        case "ime.cursor":
            return .cursor(x: fields["x"] as? Int ?? 0, y: fields["y"] as? Int ?? 0,
                           width: fields["w"] as? Int ?? 1, height: fields["h"] as? Int ?? 1)
        default:
            return .hide
        }
    }

    private static func keyboardEdit(_ type: String, _ fields: [String: Any]) throws -> GuestKeyboardEdit {
        switch type {
        case "ime.commit": return .commit(fields["text"] as? String ?? "")
        case "ime.compose": return .compose(fields["text"] as? String ?? "")
        case "ime.finish": return .finish
        case "ime.replace":
            return .replace(before: fields["before"] as? Int ?? 0, after: fields["after"] as? Int ?? 0,
                            text: fields["text"] as? String ?? "")
        case "ime.delete": return .delete
        default: return .key(code: fields["code"] as? Int ?? 0, meta: fields["meta"] as? Int ?? 0)
        }
    }
}

/// The host's appearance and languages. A nil field leaves the guest's own.
public struct HostServicesConfig: Equatable, Sendable {
    public var night: Bool?
    /// BCP 47 tags, most preferred first.
    public var locales: [String]?
    public var fontScale: Double?
    /// Whether times read 13:00 rather than 1:00 PM.
    public var hour24: Bool?

    public init(night: Bool? = nil, locales: [String]? = nil, fontScale: Double? = nil, hour24: Bool? = nil) {
        self.night = night
        self.locales = locales
        self.fontScale = fontScale
        self.hour24 = hour24
    }

    /// Whether the host shows a 24-hour clock, from its hour format: the
    /// localized pattern of the "j" skeleton, which follows the person's
    /// 24-Hour Time setting. H and k are hours of 24, h and K of 12; nil for a
    /// pattern with neither.
    public static func hour24(hourFormat: String?) -> Bool? {
        guard let format = hourFormat else { return nil }
        var quoted = false
        for character in format {
            if character == "'" { quoted.toggle(); continue }
            if quoted { continue }
            if character == "H" || character == "k" { return true }
            if character == "h" || character == "K" { return false }
        }
        return nil
    }

    /// Android's font scale for the host's body text size: the ratio to the
    /// 17-point body text of the default size, to two decimals. The guest
    /// keeps it within its own range.
    public static func fontScale(bodyPointSize: Double) -> Double? {
        guard bodyPointSize.isFinite, bodyPointSize > 0 else { return nil }
        return (bodyPointSize / 17 * 100).rounded() / 100
    }
}

/// Reassembles the frames of a byte stream.
public struct HostServicesDecoder: Sendable {
    private var buffer = Data()

    public init() {}

    /// The messages `data` completes. A frame out of range or one that does
    /// not decode throws, and the connection is then of no further use.
    public mutating func feed(_ data: Data) throws -> [HostServicesMessage] {
        buffer.append(data)
        var messages: [HostServicesMessage] = []
        while buffer.count >= 8 {
            let (headerLength, bodyLength) = buffer.withUnsafeBytes {
                (Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))),
                 Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self))))
            }
            guard (1...HostServicesMessage.maximumHeader).contains(headerLength),
                  bodyLength <= HostServicesMessage.maximumBody
            else { throw HostServicesMessage.Failure.malformed }
            guard buffer.count >= 8 + headerLength + bodyLength else { break }
            let start = buffer.startIndex + 8
            let header = buffer.subdata(in: start..<(start + headerLength))
            let body = buffer.subdata(in: (start + headerLength)..<(start + headerLength + bodyLength))
            buffer.removeFirst(8 + headerLength + bodyLength)
            messages.append(try HostServicesMessage.decode(header: header, body: body))
        }
        return messages
    }
}

/// The connection to the guest's host services. It opens the stream with
/// `opener`, says hello, and reports the guest's answer as `connected`; every
/// other message arrives as `message`. Writes never block: what the socket
/// does not take waits, up to `maximumPending` bytes, beyond which a message
/// is dropped. A connection that fails or ends is opened again after a delay
/// that doubles up to `maximumRetryMilliseconds` and starts over once the
/// guest has answered. The first delay is short: Home shows nothing until the
/// guest answers, and a guest that has just booted may be too busy to answer
/// the first attempt. Events arrive on the stream's own queue, and a stop discards a
/// connection still being opened.
public final class HostServicesStream: @unchecked Sendable {
    public static let port: UInt32 = 5567
    public static let capabilities = [
        "clipboard", "config", "share", "sharesheet", "ime", "open", "media", "photos.pick", "camera", "preview",
        "location", "geocode", "network", "notifications", "share.receive", "webview", WebViewMessage.edgesCapability,
        WebViewMessage.apiCapability,
        WebViewMessage.proxyCapability,
        GuestDNS.capability,
        "nowplaying", HostServicesMessage.mirrorCapability, HostServicesMessage.soundCapability,
        "speech", "link", "launcher", "screen", SpellRequest.capability, AndroidAccessibilityMessage.capability,
        HostServicesMessage.backgroundCapability,
    ]
    public static let maximumPending = 80 * 1024 * 1024

    public enum Event: Sendable {
        case connected(capabilities: [String])
        case disconnected
        case message(HostServicesMessage)
    }

    private let opener: any GuestStreamOpener
    private let events: @Sendable (Event) -> Void
    private let initialRetryMilliseconds: Int
    private let maximumRetryMilliseconds: Int
    private let queue = DispatchQueue(label: "andarium-host-services")

    // Every field below is used on `queue` alone.
    private var running = false
    private var generation: UInt64 = 0
    private var descriptor: Int32 = -1
    private var closer: Closer?
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var pending = Data()
    private var decoder = HostServicesDecoder()
    private var greeted = false
    private var retryMilliseconds: Int
    /// The attempts since the start or the last answer, and when they began.
    private var attempts = 0
    private var attemptsBegan = ContinuousClock.now

    public init(
        opener: any GuestStreamOpener,
        initialRetryMilliseconds: Int = 100,
        maximumRetryMilliseconds: Int = 30000,
        events: @escaping @Sendable (Event) -> Void
    ) {
        self.opener = opener
        self.events = events
        self.initialRetryMilliseconds = initialRetryMilliseconds
        self.maximumRetryMilliseconds = maximumRetryMilliseconds
        retryMilliseconds = initialRetryMilliseconds
    }

    deinit {
        // The queue's blocks hold the stream, so none is left to run.
        if let reader { reader.cancel() }
        if let writer { writer.cancel() }
    }

    public func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            generation &+= 1
            retryMilliseconds = initialRetryMilliseconds
            attempts = 0
            attemptsBegan = .now
            connect(epoch: generation)
        }
    }

    public func stop() {
        queue.async { [self] in
            running = false
            generation &+= 1
            if closeStream() { events(.disconnected) }
        }
    }

    /// Sends `message` on the connection there is now, if any.
    public func send(_ message: HostServicesMessage) {
        guard let frame = try? message.frame() else { return }
        queue.async { [self] in
            guard descriptor >= 0 else { return }
            guard pending.count + frame.count <= Self.maximumPending else {
                print("Andarium: a host services message was dropped: \(pending.count) bytes wait")
                return
            }
            pending.append(frame)
            flush()
        }
    }

    /// Sends `message` once the bytes waiting leave room for it, so a sender of
    /// many pieces goes at the guest's pace instead of having them dropped;
    /// false when there is no connection, or no room came within `seconds`.
    public func sendWhenRoom(_ message: HostServicesMessage, seconds: Double = 60) async -> Bool {
        guard let frame = try? message.frame() else { return false }
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            let sent: Bool? = queue.sync {
                guard descriptor >= 0 else { return false }
                guard pending.count + frame.count <= Self.maximumPending / 2 else { return nil }
                pending.append(frame)
                flush()
                return true
            }
            if let sent { return sent }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    /// Closes the descriptor once the reader and the writer have both let it
    /// go, so a number another stream reuses is never closed.
    private final class Closer: @unchecked Sendable {
        let descriptor: Int32
        var holders = 1
        init(_ descriptor: Int32) { self.descriptor = descriptor }
        func release() {
            holders -= 1
            if holders == 0 { Darwin.close(descriptor) }
        }
    }

    private func connect(epoch: UInt64) {
        guard running, generation == epoch, descriptor < 0 else { return }
        attempts += 1
        guard let opened = try? opener.openStream() else { return retry(epoch: epoch) }
        guard running, generation == epoch else { Darwin.close(opened); return }
        var one: Int32 = 1
        guard setsockopt(opened, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0,
              let hello = try? HostServicesMessage.hello(
                  version: HostServicesMessage.version, capabilities: Self.capabilities).frame()
        else {
            Darwin.close(opened)
            return retry(epoch: epoch)
        }
        descriptor = opened
        decoder = HostServicesDecoder()
        greeted = false
        let closer = Closer(opened)
        self.closer = closer
        let source = DispatchSource.makeReadSource(fileDescriptor: opened, queue: queue)
        source.setEventHandler { [weak self] in self?.readAvailable(epoch: epoch) }
        source.setCancelHandler { closer.release() }
        reader = source
        source.resume()
        pending = hello
        flush()
    }

    private func retry(epoch: UInt64) {
        let delay = retryMilliseconds
        retryMilliseconds = min(retryMilliseconds * 2, maximumRetryMilliseconds)
        queue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
            self?.connect(epoch: epoch)
        }
    }

    /// Answers whether a connection was closed.
    private func closeStream() -> Bool {
        guard descriptor >= 0 else { return false }
        descriptor = -1
        pending.removeAll()
        let wasGreeted = greeted
        greeted = false
        if let writer {
            self.writer = nil
            writer.cancel()
        }
        if let reader {
            self.reader = nil
            reader.cancel()
        }
        closer = nil
        return wasGreeted
    }

    /// The connection ended without a stop.
    private func lost(epoch: UInt64) {
        guard generation == epoch else { return }
        if closeStream() {
            attempts = 0
            attemptsBegan = .now
            events(.disconnected)
        }
        retry(epoch: epoch)
    }

    private func flush() {
        while !pending.isEmpty, descriptor >= 0 {
            let sent = pending.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, MSG_DONTWAIT) }
            if sent > 0 {
                pending.removeFirst(sent)
            } else if sent < 0 && (errno == EAGAIN || errno == EINTR) {
                armWriter()
                return
            } else {
                return lost(epoch: generation)
            }
        }
        if let writer {
            self.writer = nil
            writer.cancel()
        }
    }

    private func armWriter() {
        guard writer == nil, let closer else { return }
        closer.holders += 1
        let source = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.flush() }
        source.setCancelHandler { closer.release() }
        writer = source
        source.resume()
    }

    private func readAvailable(epoch: UInt64) {
        guard generation == epoch, descriptor >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let count = recv(descriptor, &buffer, buffer.count, MSG_DONTWAIT)
        if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard count > 0 else { return lost(epoch: epoch) }
        let messages: [HostServicesMessage]
        do {
            messages = try decoder.feed(Data(buffer.prefix(count)))
        } catch {
            return lost(epoch: epoch)
        }
        for message in messages {
            if case let .hello(_, capabilities) = message {
                guard !greeted else { continue }
                greeted = true
                retryMilliseconds = initialRetryMilliseconds
                let waited = attemptsBegan.duration(to: .now) / .milliseconds(1)
                print("Andarium: the guest's host services answered attempt \(attempts), after \(Int(waited)) ms")
                events(.connected(capabilities: capabilities))
            } else {
                events(.message(message))
            }
        }
    }
}

/// Where a changed file lies in shared storage, for a scan.
public enum SharedStoragePath {
    /// `url`'s path relative to `root`, or nil when it is not beneath it.
    public static func relative(_ url: URL, to root: URL) -> String? {
        let base = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let path = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        guard path.count > base.count, Array(path.prefix(base.count)) == base else { return nil }
        return path.dropFirst(base.count).joined(separator: "/")
    }

    /// The regular file a path the guest names, relative to `root`, stands
    /// for; nil when the path is absolute, climbs with "..", or reaches
    /// outside `root` through a symbolic link, or no regular file is there.
    public static func file(_ path: String, in root: URL) -> URL? {
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard !path.hasPrefix("/"), !components.isEmpty, !components.contains(where: { $0 == ".." || $0 == "." })
        else { return nil }
        let url = root.appendingPathComponent(components.joined(separator: "/"), isDirectory: false)
        guard relative(url, to: root) != nil,
              (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
        else { return nil }
        return url
    }
}
