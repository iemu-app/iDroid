// SPDX-License-Identifier: GPL-2.0-or-later

import AVFAudio
import Foundation
import Testing
@testable import AndariumCore

// The speech engine's frames as both sides write them, Android's rate and
// pitch on the device's scales, the voice list's order and the voice a request
// gets, the pacing of an utterance's audio, and the conversion of the
// synthesizer's buffers to the guest's format.
struct GuestSpeechTests {
    private func decoded(_ json: String, body: Data = Data()) throws -> [HostServicesMessage] {
        var frame = Data()
        let header = Data(json.utf8)
        withUnsafeBytes(of: UInt32(header.count).littleEndian) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(body.count).littleEndian) { frame.append(contentsOf: $0) }
        frame.append(header)
        frame.append(body)
        var decoder = HostServicesDecoder()
        return try decoder.feed(frame)
    }

    @Test func everySpeechAndLinkMessageSurvivesItsFrame() throws {
        let messages: [HostServicesMessage] = [
            .speechVoices(request: 3),
            .speechVoicesReply(request: 3, voices: [
                .init(identifier: "com.apple.voice.premium.zh-TW.Meijia", name: "美佳", language: "zh-TW",
                      quality: .premium),
                .init(identifier: "com.apple.voice.compact.en-US.Samantha", name: "Samantha", language: "en-US",
                      quality: .standard),
                .init(identifier: "com.apple.voice.enhanced.en-GB.Daniel", name: "Daniel", language: "en-GB",
                      quality: .enhanced),
            ]),
            .speechVoicesReply(request: 4, voices: []),
            .speechChanged,
            .speechSpeak(.init(id: 7, text: "你好，世界", voice: "com.apple.voice.premium.zh-TW.Meijia",
                               language: "zh-TW", rate: 150, pitch: 90)),
            .speechSpeak(.init(id: 8, text: "")),
            .speechData(id: 7, sampleRate: 24_000, data: Data([1, 0, 255, 127])),
            .speechData(id: 7, sampleRate: 24_000, data: Data()),
            .speechDone(id: 7, error: nil),
            .speechDone(id: 8, error: "no voice"),
            .speechAck(id: 7, bytes: 8192),
            .speechStop(id: 7),
            .link(.init(url: "smsto:+15551234", body: "Hi")),
            .link(.init(url: "mailto:", subject: "主旨", to: ["a@example.org", "b@example.org"], cc: ["c@example.org"],
                        bcc: ["d@example.org"])),
            .link(.init(url: "tel:123")),
        ]
        for message in messages {
            var decoder = HostServicesDecoder()
            #expect(try decoder.feed(message.frame()) == [message])
        }
    }

    /// As the guest's JSONObject writes them, and what is refused.
    @Test func theGuestsSpeechFramesAreReadAsItWritesThem() throws {
        #expect(try decoded(#"{"t":"speech.speak","id":2,"rate":100,"pitch":100,"lang":"en-US"}"#,
                            body: Data("Hello".utf8))
            == [.speechSpeak(.init(id: 2, text: "Hello", language: "en-US"))])
        #expect(try decoded(#"{"t":"speech.ack","id":2,"bytes":-1}"#) == [.speechAck(id: 2, bytes: 0)])
        #expect(try decoded(#"{"t":"speech.reply","req":1,"voices":[{"id":"v","lang":"fr-FR","quality":200}]}"#)
            == [.speechVoicesReply(request: 1, voices: [.init(identifier: "v", name: "v", language: "fr-FR",
                                                                 quality: .standard)])])
        #expect(throws: HostServicesMessage.Failure.malformed) {
            try decoded(#"{"t":"speech.speak","id":2}"#, body: Data([0xff, 0xfe]))
        }
        #expect(throws: HostServicesMessage.Failure.malformed) {
            try decoded(#"{"t":"speech.data","id":2,"hz":24000}"#, body: Data([1, 2, 3]))
        }
        #expect(throws: HostServicesMessage.Failure.malformed) { try decoded(#"{"t":"speech.stop"}"#) }
        #expect(throws: HostServicesMessage.Failure.malformed) {
            try decoded(#"{"t":"speech.reply","req":1,"voices":[{"name":"no id"}]}"#)
        }
        #expect(throws: HostServicesMessage.Failure.malformed) { try decoded(#"{"t":"link"}"#) }
    }

    @Test func androidsRateIsALogScaleAroundTheDevicesNormal() {
        #expect(GuestSpeech.rate(android: 100) == 0.5)
        #expect(GuestSpeech.rate(android: 200) == 0.75)
        #expect(GuestSpeech.rate(android: 50) == 0.25)
        #expect(GuestSpeech.rate(android: 400) == 1)
        #expect(GuestSpeech.rate(android: 600) == 1)
        #expect(GuestSpeech.rate(android: 25) == 0)
        #expect(GuestSpeech.rate(android: 10) == 0)
        #expect(GuestSpeech.rate(android: 0) == 0.5)
        #expect(GuestSpeech.rate(android: -50) == 0.5)
        let rates = stride(from: 10, through: 600, by: 10).map { GuestSpeech.rate(android: $0) }
        #expect(zip(rates, rates.dropFirst()).allSatisfy { $0 <= $1 })
    }

    @Test func androidsPitchIsTheMultiplierWithinTheDevicesRange() {
        #expect(GuestSpeech.pitch(android: 100) == 1)
        #expect(GuestSpeech.pitch(android: 150) == 1.5)
        #expect(GuestSpeech.pitch(android: 25) == 0.5)
        #expect(GuestSpeech.pitch(android: 400) == 2)
        #expect(GuestSpeech.pitch(android: 0) == 1)
    }

    @Test func qualityIsAndroidsVoiceQuality() {
        #expect(HostSpeechVoice.Quality.allAndroid == [300, 400, 500])
        #expect(HostSpeechVoice.Quality(android: 100) == .standard)
        #expect(HostSpeechVoice.Quality(android: 450) == .enhanced)
        #expect(HostSpeechVoice.Quality(android: 500) == .premium)
    }

    private let voices: [HostSpeechVoice] = [
        .init(identifier: "en-AU.Karen", name: "Karen", language: "en-AU", quality: .standard),
        .init(identifier: "en-GB.Daniel", name: "Daniel", language: "en-GB", quality: .standard),
        .init(identifier: "en-GB.Arthur", name: "Arthur", language: "en-GB", quality: .premium),
        .init(identifier: "en-US.Samantha", name: "Samantha", language: "en-US", quality: .standard),
        .init(identifier: "en-US.Ava", name: "Ava", language: "en-US", quality: .enhanced),
        .init(identifier: "en-US.Zoe", name: "Zoe", language: "en_us", quality: .enhanced),
        .init(identifier: "en-US.Bells", name: "Bells", language: "en-US", quality: .standard),
        .init(identifier: "zh-TW.Meijia", name: "美佳", language: "zh-TW", quality: .standard),
        .init(identifier: "en-US.Samantha", name: "Samantha again", language: "en-US", quality: .premium),
    ]

    /// The device picks Samantha for English and for en-US, and Daniel for en-GB.
    private func devicePick(_ tag: String) -> String? {
        ["en": "en-US.Samantha", "en-US": "en-US.Samantha", "en-GB": "en-GB.Daniel", "zh-TW": "zh-TW.Meijia",
         "zh": "zh-TW.Meijia"][tag]
    }

    @Test func eachLanguagesFirstVoiceIsTheOneTheDevicePicks() {
        let listed = GuestSpeech.listed(voices, excluding: ["en-US.Bells"], defaultFor: devicePick)
        #expect(listed.map(\.identifier) == [
            "en-US.Samantha", "zh-TW.Meijia", "en-GB.Daniel", "en-GB.Arthur", "en-US.Ava", "en-US.Zoe",
            "en-AU.Karen",
        ])
        #expect(listed.first { $0.identifier == "en-US.Zoe" }?.language == "en-US")
        #expect(listed.first { $0.identifier == "en-US.Samantha" }?.name == "Samantha")
        // A device that picks no voice still lists them, by quality.
        #expect(GuestSpeech.listed(voices, defaultFor: { _ in nil }).first?.identifier == "en-GB.Arthur")
    }

    @Test func aRequestGetsItsVoiceItsLocalesOrItsLanguages() {
        let listed = GuestSpeech.listed(voices, defaultFor: devicePick)
        func voice(_ voice: String?, _ language: String?) -> String? {
            GuestSpeech.voice(for: .init(id: 1, text: "", voice: voice, language: language), in: listed)
        }
        #expect(voice("en-GB.Arthur", "zh-TW") == "en-GB.Arthur")
        #expect(voice("gone", "en-GB") == "en-GB.Daniel")
        #expect(voice(nil, "en_gb") == "en-GB.Daniel")
        #expect(voice(nil, "en-NZ") == "en-US.Samantha")
        #expect(voice(nil, "en") == "en-US.Samantha")
        #expect(voice(nil, "zh-Hant-TW") == "zh-TW.Meijia")
        #expect(voice(nil, "fr-FR") == nil)
        #expect(voice(nil, nil) == nil)
        #expect(voice(nil, "") == nil)
    }

    @Test func tagsHaveOneSpelling() {
        #expect(GuestSpeech.normalized("en_us") == "en-US")
        #expect(GuestSpeech.normalized("ZH-hant-tw") == "zh-Hant-TW")
        #expect(GuestSpeech.normalized("en-scotland") == "en-scotland")
        #expect(GuestSpeech.normalized("ar-001") == "ar-001")
    }

    @Test func audioGoesInPiecesWithinTheWindowAndThenTheEnd() {
        var pacer = SpeechPacer(window: 8, piece: 4)
        #expect(pacer.next() == [])
        pacer.append(Data(0..<14))
        #expect(pacer.next() == [.data(Data(0..<4)), .data(Data(4..<8))])
        #expect(pacer.next() == [])
        pacer.taken(4)
        #expect(pacer.next() == [.data(Data(8..<12))])
        pacer.end()
        pacer.taken(100)
        #expect(pacer.next() == [.data(Data(12..<14)), .done(error: nil)])
        #expect(pacer.isOver)
        pacer.append(Data([1, 2]))
        #expect(pacer.next() == [])
    }

    @Test func anErrorEndsTheUtteranceAtOnce() {
        var pacer = SpeechPacer(window: 4, piece: 4)
        pacer.append(Data(0..<12))
        #expect(pacer.next() == [.data(Data(0..<4))])
        pacer.end(error: "failed")
        #expect(pacer.next() == [.done(error: "failed")])
        #expect(pacer.isOver)
        pacer.taken(4)
        #expect(pacer.next() == [])
    }

    @Test func anEmptyUtteranceIsJustItsEnd() {
        var pacer = SpeechPacer()
        pacer.end()
        #expect(pacer.next() == [.done(error: nil)])
    }

    @Test func aLongUtteranceGoesWhole() {
        var pacer = SpeechPacer()
        let audio = Data((0..<(GuestSpeech.sampleRate * 2 * 30)).map { UInt8(truncatingIfNeeded: $0) })
        pacer.append(audio)
        pacer.end()
        var received = Data()
        var done = false
        while !done {
            let outputs = pacer.next()
            #expect(!outputs.isEmpty)
            for output in outputs {
                switch output {
                case let .data(piece):
                    #expect(piece.count <= GuestSpeech.piece)
                    received.append(piece)
                case .done: done = true
                }
            }
            pacer.taken(received.count)
        }
        #expect(received == audio)
    }

    private func sine(rate: Double, frames: Int, format: AVAudioCommonFormat) throws -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(commonFormat: format, sampleRate: rate, channels: 1, interleaved: false))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(frames, 16))))
        buffer.frameLength = AVAudioFrameCount(frames)
        for frame in 0..<frames {
            let value = 0.5 * sin(2 * Double.pi * 440 * Double(frame) / rate)
            if let samples = buffer.floatChannelData {
                samples[0][frame] = Float(value)
            } else if let samples = buffer.int16ChannelData {
                samples[0][frame] = Int16(value * 32767)
            }
        }
        return buffer
    }

    private func samples(_ data: Data) -> [Int16] {
        data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    }

    @Test func theSynthesizersBuffersBecomeTheGuestsFormat() throws {
        let converter = SpeechAudioConverter()
        var audio = Data()
        // A tenth of a second at a time: 22.05 kHz float, then 48 kHz 16-bit.
        for _ in 0..<5 { audio.append(converter.convert(try sine(rate: 22_050, frames: 2205, format: .pcmFormatFloat32))) }
        audio.append(converter.convert(try sine(rate: 48_000, frames: 4800, format: .pcmFormatInt16)))
        audio.append(converter.finish())
        #expect(audio.count % 2 == 0)
        let frames = audio.count / 2
        // Six tenths of a second at 24 kHz, give or take the converters' edges.
        #expect(abs(frames - 14_400) < 200)
        let peak = samples(audio).map { abs(Int($0)) }.max() ?? 0
        #expect(peak > 14_000 && peak < 18_000)
        #expect(converter.finish().isEmpty)
        #expect(converter.convert(try sine(rate: 24_000, frames: 100, format: .pcmFormatFloat32)).isEmpty)
    }

    @Test func anEmptyBufferConvertsToNothing() throws {
        let converter = SpeechAudioConverter()
        let empty = try sine(rate: 22_050, frames: 0, format: .pcmFormatFloat32)
        #expect(converter.convert(empty).isEmpty)
        #expect(converter.finish().isEmpty)
    }
}

private extension HostSpeechVoice.Quality {
    static var allAndroid: [Int] { [Self.standard, .enhanced, .premium].map(\.android) }
}
