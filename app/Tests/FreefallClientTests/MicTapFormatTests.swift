import AVFoundation
import Testing
@testable import FreefallClient

/// Public #1207: a 48 kHz USB mic with a 44.1 kHz output device. The tap was
/// installed with the node's output format (44.1 kHz), the hardware ran at
/// 48 kHz, and installTap raised "format mismatch". Synthetic formats only:
/// no audio device, tap or permission prompt.
@Suite struct MicTapFormatTests {
    func format(_ rate: Double, _ channels: AVAudioChannelCount) throws -> AVAudioFormat {
        try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
    }

    @Test func theTapUsesTheInputHardwareFormat() throws {
        let hardware = try format(48_000, 1)
        let node = try format(44_100, 1)  // the output device's rate
        let tap = MicStreamer.tapFormat(hardware: hardware, node: node)
        #expect(tap.sampleRate == 48_000)
        #expect(tap == hardware)
    }

    @Test func theNodeFormatIsTheFallbackWhenTheHardwareReportsNone() throws {
        let node = try format(44_100, 1)
        #expect(MicStreamer.tapFormat(hardware: AVAudioFormat(), node: node) == node)
    }

    /// The chosen format feeds the converter: 48 kHz hardware PCM still
    /// comes out as 24 kHz mono PCM16.
    @Test(arguments: [44_100.0, 48_000.0, 96_000.0])
    func theConverterTakesTheHardwareRate(_ rate: Double) throws {
        let hardware = try format(rate, 1)
        let tap = MicStreamer.tapFormat(hardware: hardware, node: try format(44_100, 1))
        let input = try #require(AVAudioPCMBuffer(pcmFormat: tap, frameCapacity: AVAudioFrameCount(rate / 10)))
        input.frameLength = input.frameCapacity
        let data = try #require(input.floatChannelData)
        for i in 0..<Int(input.frameLength) { data[0][i] = 0.25 * sin(2 * .pi * 440 * Float(i) / Float(rate)) }
        let samples = try #require(PCMConverter(from: tap)).convert(input)
        #expect(samples.count >= 960)  // at least one 40 ms packet at 24 kHz
        #expect(AudioLevel.rms(samples) > 0.1)
    }

    @Test func micStreamerRebuildsConverterWhenBluetoothFormatChanges() throws {
        let streamer = MicStreamer()
        var emitted: [Data] = []
        streamer.onChunk = { emitted.append($0) }

        func makeTone(rate: Double, channels: AVAudioChannelCount) throws -> AVAudioPCMBuffer {
            let fmt = try format(rate, channels)
            let buf = try #require(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(rate / 10)))
            buf.frameLength = buf.frameCapacity
            let data = try #require(buf.floatChannelData)
            for ch in 0..<Int(channels) {
                for i in 0..<Int(buf.frameLength) {
                    data[ch][i] = 0.25 * sin(2 * .pi * 440 * Float(i) / Float(rate))
                }
            }
            return buf
        }

        streamer.handle(try makeTone(rate: 48_000, channels: 1))
        let countAfterFirst = emitted.count
        #expect(countAfterFirst > 0)

        // Simulate Bluetooth A2DP <-> HFP mid-capture format switch (16 kHz / 1 ch and 44.1 kHz / 2 ch).
        let hfp = try makeTone(rate: 16_000, channels: 1)
        streamer.handle(hfp)
        #expect(emitted.count > countAfterFirst)
        let countAfterHFP = emitted.count

        let a2dp = try makeTone(rate: 44_100, channels: 2)
        streamer.handle(a2dp)
        #expect(emitted.count > countAfterHFP)
        #expect(PCMConverter.formatsMatch(try format(44_100, 2), a2dp.format))
        #expect(!PCMConverter.formatsMatch(try format(16_000, 1), a2dp.format))
    }
}
