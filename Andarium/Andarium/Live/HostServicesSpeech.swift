// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import AVFoundation
import Foundation

/// The device's voices as the host services' text-to-speech engine
/// (`app.iemu.idroid.host.HostSpeech`, `speech`), beside the speech relay of
/// `SpeechBridge`: the guest lists the device's voices (`GuestSpeech.listed`),
/// and the device writes each utterance with `AVSpeechSynthesizer` into PCM
/// that goes back to Android in pieces at the guest's pace (`SpeechPacer`), so
/// Android plays it through its own audio or writes it to a file. One utterance
/// at a time: a new one, a stop or the guest going away ends the one before.
@MainActor
final class HostServicesSpeech {
    private let send: (HostServicesMessage) -> Void
    private let finisher = SpeechFinisher()
    private lazy var synthesizer: AVSpeechSynthesizer = {
        let synthesizer = AVSpeechSynthesizer()
        // Writing plays nothing, and the guest's own audio keeps its session.
        synthesizer.usesApplicationAudioSession = false
        synthesizer.delegate = finisher
        return synthesizer
    }()
    private var voices: [HostSpeechVoice]?
    /// The list being made, and which one: a change of the voices makes a new one.
    private var listing: Task<[HostSpeechVoice], Never>?
    private var listings = 0
    /// The utterance that waits for the list.
    private var waiting: Int?
    private var changes: NSObjectProtocol?
    private var current: Utterance?

    private final class Utterance {
        let id: Int
        let utterance: AVSpeechUtterance
        let converter: SpeechConversion
        var pacer = SpeechPacer()

        init(id: Int, utterance: AVSpeechUtterance, converter: SpeechConversion) {
            self.id = id
            self.utterance = utterance
            self.converter = converter
        }
    }

    init(send: @escaping (HostServicesMessage) -> Void) {
        self.send = send
        finisher.finished = { [weak self] utterance in self?.synthesizerFinished(utterance) }
    }

    /// A guest that takes `speech` is told when the person adds or removes a voice.
    func connect(changed: @escaping () -> Void) {
        if let changes { NotificationCenter.default.removeObserver(changes) }
        changes = NotificationCenter.default.addObserver(
            forName: AVSpeechSynthesizer.availableVoicesDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.voices = nil
                self?.listing = nil
                changed()
            }
        }
    }

    /// The guest went away: the utterance ends and nothing more goes.
    func disconnect() {
        if let changes { NotificationCenter.default.removeObserver(changes) }
        changes = nil
        cancel()
    }

    func answerVoices(_ request: Int) {
        if let voices { return send(.speechVoicesReply(request: request, voices: voices)) }
        Task { send(.speechVoicesReply(request: request, voices: await deviceVoices())) }
    }

    func speak(_ request: SpeechRequest) {
        cancel()
        if let voices { return speak(request, with: voices) }
        waiting = request.id
        Task {
            let voices = await deviceVoices()
            guard waiting == request.id else { return }
            waiting = nil
            speak(request, with: voices)
        }
    }

    private func speak(_ request: SpeechRequest, with voices: [HostSpeechVoice]) {
        let utterance = AVSpeechUtterance(string: request.text)
        utterance.voice = GuestSpeech.voice(for: request, in: voices).flatMap(AVSpeechSynthesisVoice.init(identifier:))
            ?? request.language.flatMap { AVSpeechSynthesisVoice(language: $0) }
        utterance.rate = GuestSpeech.rate(android: request.rate)
        utterance.pitchMultiplier = GuestSpeech.pitch(android: request.pitch)
        let converter = SpeechConversion()
        let job = Utterance(id: request.id, utterance: utterance, converter: converter)
        current = job
        let id = request.id
        synthesizer.write(utterance, toBufferCallback: Self.callback(converter) { [weak self] output in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.received(output, id: id) } }
        })
    }

    /// The guest has taken `bytes` of the utterance: more may go.
    func taken(_ id: Int, bytes: Int) {
        guard let job = current, job.id == id else { return }
        job.pacer.taken(bytes)
        pump(job)
    }

    func stop(_ id: Int) {
        guard current?.id == id || waiting == id else { return }
        cancel()
    }

    private func cancel() {
        waiting = nil
        guard current != nil else { return }
        current = nil
        synthesizer.stopSpeaking(at: .immediate)
    }

    /// The device's voices for the guest, kept until they change. The system
    /// takes a third of a second to list them, and the guest asks as soon as it
    /// is connected, which is when the person first uses it: they are listed
    /// away from the main thread.
    private func deviceVoices() async -> [HostSpeechVoice] {
        if let voices { return voices }
        if listing == nil {
            listings += 1
            listing = Task.detached(priority: .utility) { Self.systemVoices() }
        }
        guard let listing else { return [] }
        let number = listings
        let listed = await listing.value
        if number == listings, self.listing != nil { voices = listed }
        return listed
    }

    /// Novelty voices and the person's own (Personal Voice) are left out.
    private nonisolated static func systemVoices() -> [HostSpeechVoice] {
        let all = AVSpeechSynthesisVoice.speechVoices()
        let excluded = Set(all.filter { $0.voiceTraits.contains(.isNoveltyVoice) || $0.voiceTraits.contains(.isPersonalVoice) }
            .map(\.identifier))
        return GuestSpeech.listed(
            all.map {
                HostSpeechVoice(identifier: $0.identifier, name: $0.name, language: $0.language,
                            quality: HostSpeechVoice.Quality(rawValue: $0.quality.rawValue) ?? .standard)
            },
            excluding: excluded
        ) { AVSpeechSynthesisVoice(language: $0)?.identifier }
    }

    private func received(_ output: SpeechConversion.Output, id: Int) {
        guard let job = current, job.id == id else { return }
        switch output {
        case let .audio(data):
            job.pacer.append(data)
        case let .end(data):
            job.pacer.append(data)
            job.pacer.end()
        }
        pump(job)
    }

    private func pump(_ job: Utterance) {
        for output in job.pacer.next() {
            switch output {
            case let .data(data):
                send(.speechData(id: job.id, sampleRate: GuestSpeech.sampleRate, data: data))
            case let .done(error):
                send(.speechDone(id: job.id, error: error))
            }
        }
        if job.pacer.isOver, current === job { current = nil }
    }

    /// The synthesizer says it finished: the end its last, empty buffer
    /// brings, for a system that sends none.
    private func synthesizerFinished(_ utterance: ObjectIdentifier) {
        guard let job = current, ObjectIdentifier(job.utterance) == utterance else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let job = self.current, ObjectIdentifier(job.utterance) == utterance,
                      let tail = job.converter.finish()
                else { return }
                self.received(.end(tail), id: job.id)
            }
        }
    }

    /// The synthesizer's buffer callback, which runs on a queue of its own:
    /// each buffer is converted there and handed on, an empty one being the end.
    nonisolated private static func callback(
        _ converter: SpeechConversion, deliver: @escaping @Sendable (SpeechConversion.Output) -> Void
    ) -> @Sendable (AVAudioBuffer) -> Void {
        { buffer in
            guard let buffer = buffer as? AVAudioPCMBuffer else { return }
            if buffer.frameLength == 0 {
                if let tail = converter.finish() { deliver(.end(tail)) }
            } else if let audio = converter.convert(buffer), !audio.isEmpty {
                deliver(.audio(audio))
            }
        }
    }
}

/// One utterance's conversion, from the synthesizer's queue and, for the end,
/// the main thread.
private nonisolated final class SpeechConversion: @unchecked Sendable {
    enum Output: Sendable {
        case audio(Data)
        case end(Data)
    }

    private let lock = NSLock()
    private let converter = SpeechAudioConverter()
    private var finished = false

    /// The buffer in the guest's format; nil once the conversion has finished.
    func convert(_ buffer: AVAudioPCMBuffer) -> Data? {
        lock.withLock { finished ? nil : converter.convert(buffer) }
    }

    /// The rest of the audio, once; nil after that.
    func finish() -> Data? {
        lock.withLock {
            guard !finished else { return nil }
            finished = true
            return converter.finish()
        }
    }
}

/// The synthesizer's delegate, whose calls come on a queue of its own.
private nonisolated final class SpeechFinisher: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    /// Set once, before the synthesizer has a delegate; called on the main thread.
    var finished: (@MainActor @Sendable (ObjectIdentifier) -> Void)?

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        let finished = finished
        DispatchQueue.main.async { MainActor.assumeIsolated { finished?(id) } }
    }
}
