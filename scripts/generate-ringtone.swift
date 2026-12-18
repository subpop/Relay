#!/usr/bin/env swift
// Generates Relay/Resources/Ringtone.caf, the incoming-call ringtone the
// ringing window loops: a muted three-note bell (G4, B4, D5) with harmonic
// overtones, repeating every 3 seconds. Each cycle opens with a short
// silence, so an audio device waking up doesn't clip the first ring. 24
// seconds long, an exact multiple of the cycle, so it loops seamlessly.
// Synthesized here, so it carries no third-party licence.
//
// Usage: swift scripts/generate-ringtone.swift
// Writes 16-bit PCM, then encodes it as Apple Lossless with afconvert (no
// encoder delay, so the loop stays seamless).

import AVFoundation
import Foundation

let rate = 48_000.0
let length = 24.0
let cycle = 3.0
/// Silence at the start of each cycle.
let leadIn = 0.25
let cutoff = 2_000.0
let output = "Relay/Resources/Ringtone.caf"

/// A softly struck bell: slow attack, long decay, and harmonic overtones
/// (with a trace of the bell's inharmonic partial) that fade faster than
/// the fundamental.
func bell(_ t: Double, start: Double, freq: Double, decay: Double) -> Double {
    let x = t - start
    guard x >= 0, x < decay * 7 else { return 0 }
    let attack = min(1, x / 0.018)
    var v = sin(2 * .pi * freq * x) * exp(-x / decay)
    let overtones: [(ratio: Double, gain: Double, decay: Double)] = [
        (2, 0.30, 0.55), (3, 0.14, 0.35), (4, 0.07, 0.25), (2.76, 0.06, 0.2),
    ]
    for o in overtones { v += o.gain * sin(2 * .pi * freq * o.ratio * x) * exp(-x / (decay * o.decay)) }
    return attack * v
}

func ring(_ c: Double) -> Double {
    0.16 * (bell(c, start: leadIn, freq: 392.00, decay: 0.55)
        + bell(c, start: leadIn + 0.2, freq: 493.88, decay: 0.55)
        + bell(c, start: leadIn + 0.4, freq: 587.33, decay: 0.8))
}

/// This cycle's ring plus the previous one's fading tail, so cycles join
/// without a click (including where the file loops back to its start).
func sample(_ t: Double) -> Double {
    let c = t.truncatingRemainder(dividingBy: cycle)
    return ring(c) + ring(c + cycle)
}

let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
let frames = AVAudioFrameCount(length * rate)
let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
buffer.frameLength = frames
let samples = buffer.floatChannelData![0]
// One-pole low-pass to soften the top end.
let alpha = 1 - exp(-2 * .pi * cutoff / rate)
var y = 0.0
for i in 0..<Int(frames) {
    y += alpha * (sample(Double(i) / rate) - y)
    samples[i] = Float(y)
}

let pcm = URL(filePath: NSTemporaryDirectory()).appending(path: "Ringtone-pcm.caf")
try? FileManager.default.removeItem(at: pcm)
let file = try AVAudioFile(forWriting: pcm, settings: [
    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
    AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
    AVLinearPCMIsNonInterleaved: false,
])
try file.write(from: buffer)

let convert = Process()
convert.executableURL = URL(filePath: "/usr/bin/afconvert")
convert.arguments = [pcm.path, output, "-d", "alac", "-f", "caff"]
try convert.run()
convert.waitUntilExit()
try? FileManager.default.removeItem(at: pcm)
guard convert.terminationStatus == 0 else { fatalError("afconvert failed") }
print("Wrote \(output)")
