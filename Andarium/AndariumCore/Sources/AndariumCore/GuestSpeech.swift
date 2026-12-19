// SPDX-License-Identifier: GPL-2.0-or-later

import AVFAudio
import Foundation

/// A voice of the device's speech synthesizer, as Android's text-to-speech
/// engine (`app.iemu.idroid.host.HostSpeech`) lists it.
public struct HostSpeechVoice: Equatable, Sendable {
    /// `AVSpeechSynthesisVoiceQuality`'s raw values.
    public enum Quality: Int, Sendable, Comparable {
        case standard = 1, enhanced, premium

        public static func < (lhs: Quality, rhs: Quality) -> Bool { lhs.rawValue < rhs.rawValue }

        /// Android's `Voice.QUALITY_NORMAL`, `QUALITY_HIGH` and `QUALITY_VERY_HIGH`.
        public var android: Int {
            switch self {
            case .standard: 300
            case .enhanced: 400
            case .premium: 500
            }
        }

        public init(android: Int) {
            self = android >= 500 ? .premium : android >= 400 ? .enhanced : .standard
        }
    }

    /// `AVSpeechSynthesisVoice.identifier`, which is also the Android voice's name.
    public var identifier: String
    public var name: String
    /// BCP 47.
    public var language: String
    public var quality: Quality

    public init(identifier: String, name: String, language: String, quality: Quality) {
        self.identifier = identifier
        self.name = name
        self.language = language
        self.quality = quality
    }
}

/// Text the guest's engine asks the device to speak. `rate` and `pitch` are
/// Android's, 100 being normal; `voice` is a `HostSpeechVoice.identifier` and
/// `language` a BCP 47 tag, either possibly absent.
public struct SpeechRequest: Equatable, Sendable {
    public var id: Int
    public var text: String
    public var voice: String?
    public var language: String?
    public var rate: Int
    public var pitch: Int

    public init(id: Int, text: String, voice: String? = nil, language: String? = nil, rate: Int = 100,
                pitch: Int = 100) {
        self.id = id
        self.text = text
        self.voice = voice
        self.language = language
        self.rate = rate
        self.pitch = pitch
    }
}

/// What the device's speech synthesizer gives Android: its voices, in the
/// order the guest takes them, and each utterance as PCM.
public enum GuestSpeech {
    /// The audio's one format: 16-bit little-endian mono PCM at this rate.
    public static let sampleRate = 24_000
    /// The largest piece of audio in one `speechData`.
    public static let piece = 8192
    /// How far the host's audio may run ahead of what the guest has taken:
    /// two seconds.
    public static let window = sampleRate * 2 * 2

    /// `AVSpeechUtterance.rate` for Android's speech rate: on a log scale
    /// around the device's normal rate (0.5), each doubling of Android's
    /// adding a quarter, within the device's 0 through 1. A rate that is not
    /// positive is normal.
    public static func rate(android: Int) -> Float {
        guard android > 0 else { return 0.5 }
        let rate = 0.5 + 0.25 * log2(Double(android) / 100)
        return Float(min(1, max(0, rate)))
    }

    /// `AVSpeechUtterance.pitchMultiplier` for Android's pitch, within the
    /// device's 0.5 through 2. A pitch that is not positive is normal.
    public static func pitch(android: Int) -> Float {
        guard android > 0 else { return 1 }
        return Float(min(2, max(0.5, Double(android) / 100)))
    }

    /// The voices the guest lists, from the device's: the identifiers in
    /// `excluded` and repeats left out, and the rest in the order the guest
    /// takes them, where the first voice of a language or of a locale is its
    /// default. `defaultFor` names the voice the device picks for a language
    /// tag (`AVSpeechSynthesisVoice(language:)`). A voice the device picks for
    /// the bare language comes first, then one it picks for its own tag, then
    /// higher quality, then by tag and name.
    public static func listed(_ voices: [HostSpeechVoice], excluding excluded: Set<String> = [],
                              defaultFor: (String) -> String?) -> [HostSpeechVoice] {
        var seen: Set<String> = []
        var defaults: [String: String?] = [:]
        func picked(_ tag: String) -> String? {
            if let known = defaults[tag] { return known }
            let found = defaultFor(tag)
            defaults[tag] = found
            return found
        }
        var ranked: [(voice: HostSpeechVoice, base: Bool, own: Bool)] = []
        for var voice in voices where !excluded.contains(voice.identifier) && seen.insert(voice.identifier).inserted {
            voice.language = normalized(voice.language)
            ranked.append((voice, picked(base(voice.language)) == voice.identifier,
                           picked(voice.language) == voice.identifier))
        }
        ranked.sort { left, right in
            if left.base != right.base { return left.base }
            if left.own != right.own { return left.own }
            if left.voice.quality != right.voice.quality { return left.voice.quality > right.voice.quality }
            if left.voice.language != right.voice.language { return left.voice.language < right.voice.language }
            if left.voice.name != right.voice.name { return left.voice.name < right.voice.name }
            return left.voice.identifier < right.voice.identifier
        }
        return ranked.map(\.voice)
    }

    /// The identifier of the voice that speaks `request`, from `voices` in
    /// the guest's order: its own voice when listed, else the first of its
    /// language tag, else the first of its language; nil for the device's
    /// default voice.
    public static func voice(for request: SpeechRequest, in voices: [HostSpeechVoice]) -> String? {
        if let voice = request.voice, voices.contains(where: { $0.identifier == voice }) { return voice }
        guard let language = request.language.map(normalized), !language.isEmpty else { return nil }
        let tags = voices.map { normalized($0.language) }
        if let exact = tags.firstIndex(of: language) { return voices[exact].identifier }
        let wanted = base(language)
        return tags.firstIndex { base($0) == wanted }.map { voices[$0].identifier }
    }

    /// A BCP 47 tag in one spelling: hyphens, and lowercase but for the
    /// region (`zh-Hant-TW` stays as it is, `en_us` reads `en-US`).
    static func normalized(_ tag: String) -> String {
        tag.replacingOccurrences(of: "_", with: "-").split(separator: "-").enumerated().map { index, part in
            guard index > 0 else { return part.lowercased() }
            if part.count == 2 { return part.uppercased() }
            if part.count == 4, part.allSatisfy(\.isLetter) { return part.prefix(1).uppercased() + part.dropFirst().lowercased() }
            return part.lowercased()
        }.joined(separator: "-")
    }

    private static func base(_ tag: String) -> String {
        String(tag.prefix { $0 != "-" })
    }
}

/// What of an utterance's audio goes to the guest when: pieces of at most
/// `piece` bytes, no more than `window` bytes beyond what the guest says it
/// has taken, and the end once every piece has gone. An error ends it at
/// once and drops what has not gone.
public struct SpeechPacer: Sendable {
    public enum Output: Equatable, Sendable {
        case data(Data)
        case done(error: String?)
    }

    public let window: Int
    public let piece: Int
    private var pieces: [Data] = []
    private var head = 0
    private var sent = 0
    private var taken = 0
    private var ended = false
    private var error: String?
    /// Whether the end has gone, after which nothing more does.
    public private(set) var isOver = false

    public init(window: Int = GuestSpeech.window, piece: Int = GuestSpeech.piece) {
        self.window = max(1, window)
        self.piece = max(2, piece & ~1)
    }

    /// More audio, whole 16-bit samples.
    public mutating func append(_ audio: Data) {
        guard !ended else { return }
        var start = audio.startIndex
        while start < audio.endIndex {
            let end = min(audio.endIndex, start + piece)
            pieces.append(Data(audio[start..<end]))
            start = end
        }
    }

    /// The synthesizer ended, with `error` when it failed.
    public mutating func end(error: String? = nil) {
        guard !ended else { return }
        ended = true
        self.error = error
    }

    /// The guest has taken `bytes` of the audio in all.
    public mutating func taken(_ bytes: Int) {
        taken = max(taken, min(bytes, sent))
    }

    /// What may go now.
    public mutating func next() -> [Output] {
        var outputs: [Output] = []
        while !isOver {
            if let error {
                pieces.removeAll()
                head = 0
                isOver = true
                outputs.append(.done(error: error))
            } else if head < pieces.count {
                let data = pieces[head]
                guard sent - taken + data.count <= window else { break }
                head += 1
                sent += data.count
                outputs.append(.data(data))
            } else if ended {
                isOver = true
                outputs.append(.done(error: nil))
            } else {
                break
            }
        }
        if head > 64, head * 2 > pieces.count {
            pieces.removeFirst(head)
            head = 0
        }
        return outputs
    }
}

/// The synthesizer's buffers as the audio's format (`GuestSpeech.sampleRate`,
/// 16-bit mono): what the sample rate conversion holds back comes with a later
/// buffer, or from `finish()`. A buffer of another format drains the
/// conversion of the one before. Not thread-safe.
public final class SpeechAudioConverter {
    public static let format = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: Double(GuestSpeech.sampleRate), channels: 1, interleaved: true)!

    private var converter: AVAudioConverter?
    private var finished = false

    public init() {}

    public func convert(_ buffer: AVAudioPCMBuffer) -> Data {
        guard !finished, buffer.frameLength > 0 else { return Data() }
        var data = Data()
        if let converter, converter.inputFormat != buffer.format {
            data = run(converter, nil)
            self.converter = nil
        }
        if converter == nil {
            guard let made = AVAudioConverter(from: buffer.format, to: Self.format) else { return data }
            made.downmix = true
            converter = made
        }
        if let converter { data.append(run(converter, buffer)) }
        return data
    }

    /// What the conversion still holds; nothing converts after it.
    public func finish() -> Data {
        guard !finished else { return Data() }
        finished = true
        defer { converter = nil }
        return converter.map { run($0, nil) } ?? Data()
    }

    /// Converts `buffer`, or with nil drains what the converter holds.
    private func run(_ converter: AVAudioConverter, _ buffer: AVAudioPCMBuffer?) -> Data {
        let ratio = Self.format.sampleRate / converter.inputFormat.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer?.frameLength ?? 0) * ratio).rounded(.up)) + 1024
        var data = Data()
        var supplied = false
        while let output = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: capacity) {
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, status in
                if let buffer, !supplied {
                    supplied = true
                    status.pointee = .haveData
                    return buffer
                }
                status.pointee = buffer == nil ? .endOfStream : .noDataNow
                return nil
            }
            if output.frameLength > 0, let samples = output.int16ChannelData {
                data.append(Data(bytes: samples[0], count: Int(output.frameLength) * 2))
            }
            guard status == .haveData else { break }
        }
        return data
    }
}
