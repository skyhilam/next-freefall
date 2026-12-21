import AVFoundation
import Foundation
import Testing
@testable import FreefallClient

/// Spoken replies: the on-device voice renders real audio for a `say` line.
/// Rendered to buffers with AVSpeechSynthesizer.write, never played.
/// FREEFALL_REPLY_WAV=<path> also writes the audio to a WAV there, so a
/// speech-to-text check can compare it with the reply text (README: Voice that stays on your Mac).
@Suite struct SpokenReplyTests {
    static let reply = "I typed hello"

    /// Owns an `AVSpeechSynthesizer` across `write(_:toBufferCallback:)` and
    /// guarantees the continuation resumes at most once whether completion
    /// arrives via an empty buffer (macOS 14/15), `didFinish`/`didCancel`
    /// delegate callback (macOS 26/27), or timeout.
    final class SpeechRenderer: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
        let synth = AVSpeechSynthesizer()
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var timeoutItem: DispatchWorkItem?
        private var frames = 0
        private var rate = 0.0
        private var peak: Float = 0
        private var file: AVAudioFile?
        private(set) var resumeCount = 0

        override init() {
            super.init()
            synth.delegate = self
        }

        deinit {
            finish()
        }

        func finish() {
            lock.lock()
            let done = continuation
            continuation = nil
            let item = timeoutItem
            timeoutItem = nil
            if done != nil { resumeCount += 1 }
            lock.unlock()
            item?.cancel()
            done?.resume()
        }

        func handleBuffer(_ buffer: AVAudioBuffer, to path: String?) {
            guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else {
                finish()
                return
            }
            lock.lock()
            frames += Int(pcm.frameLength)
            rate = pcm.format.sampleRate
            if let ch = pcm.floatChannelData?[0] {
                for i in 0..<Int(pcm.frameLength) { peak = max(peak, abs(ch[i])) }
            } else if let ch = pcm.int16ChannelData?[0] {
                for i in 0..<Int(pcm.frameLength) { peak = max(peak, abs(Float(ch[i]) / 32768)) }
            }
            if let path {
                if file == nil {
                    file = try? AVAudioFile(
                        forWriting: URL(fileURLWithPath: path),
                        settings: pcm.format.settings,
                        commonFormat: pcm.format.commonFormat,
                        interleaved: pcm.format.isInterleaved
                    )
                }
                try? file?.write(from: pcm)
            }
            lock.unlock()
        }

        func awaitCompletion(timeout: Double = 10.0, start: () -> Void) async {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                let item = DispatchWorkItem { [weak self] in
                    self?.finish()
                }
                lock.lock()
                continuation = done
                timeoutItem = item
                lock.unlock()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: item)
                start()
            }
        }

        func render(_ u: AVSpeechUtterance, to path: String?, timeout: Double = 10.0) async
            -> (frames: Int, rate: Double, peak: Float)
        {
            await awaitCompletion(timeout: timeout) { [weak self] in
                guard let self else { return }
                self.synth.write(u) { [weak self] buffer in
                    self?.handleBuffer(buffer, to: path)
                }
            }
            return lock.withLock { (frames, rate, peak) }
        }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
            finish()
        }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
            finish()
        }
    }

    /// Renders `u` and returns (frames, sample rate, peak 0...1).
    static func render(_ u: AVSpeechUtterance, to path: String?, timeout: Double = 10.0) async
        -> (frames: Int, rate: Double, peak: Float)
    {
        let renderer = SpeechRenderer()
        let result = await renderer.render(u, to: path, timeout: timeout)
        withExtendedLifetime(renderer) {}
        return result
    }

    @Test func renderCompletionResumesExactlyOnceAcrossDelegateAndEmptyBuffer() async {
        let dummy = AVSpeechUtterance(string: "x")

        // 1) didFinish alone (macOS 26/27) resumes once.
        let r1 = SpeechRenderer()
        await r1.awaitCompletion(timeout: 2.0) {
            r1.speechSynthesizer(r1.synth, didFinish: dummy)
        }
        #expect(r1.resumeCount == 1)

        // 2) Empty buffer followed by duplicate didFinish and didCancel resumes once without crashing.
        let r2 = SpeechRenderer()
        let empty = AVAudioPCMBuffer(
            pcmFormat: AVAudioFormat(standardFormatWithSampleRate: 22050, channels: 1)!,
            frameCapacity: 1
        )!
        await r2.awaitCompletion(timeout: 2.0) {
            r2.handleBuffer(empty, to: nil)
            r2.speechSynthesizer(r2.synth, didFinish: dummy)
            r2.speechSynthesizer(r2.synth, didCancel: dummy)
        }
        #expect(r2.resumeCount == 1)

        // 3) Timeout fires when neither signal arrives (no leak / no hang).
        let r3 = SpeechRenderer()
        await r3.awaitCompletion(timeout: 0.05) {}
        #expect(r3.resumeCount == 1)
    }

    @Test func onDeviceVoiceRendersTheReply() async throws {
        let speech = SystemSpeech()
        #expect(speech.utterance("   ") == nil)  // a blank line is never spoken
        let u = try #require(speech.utterance("  \(Self.reply)\n"))
        #expect(u.speechString == Self.reply)
        let out = ProcessInfo.processInfo.environment["FREEFALL_REPLY_WAV"]
        let r = await Self.render(u, to: out)
        #expect(r.rate > 0)
        let seconds = Double(r.frames) / r.rate
        // Three words at normal speed: well under a second is silence or a
        // stub, several seconds a stuck voice.
        #expect(seconds > 0.4 && seconds < 5, "rendered \(seconds) s")
        #expect(r.peak > 0.05, "peak \(r.peak): the audio is not silent")
    }
}
