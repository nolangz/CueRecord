//
//  CaptionAudioResampler.swift
//  CueRecord
//
//  Converts mono audio to the 16 kHz the speech model expects.
//
//  AVAssetReader can resample while it decodes, but it does so one buffer at a
//  time and its buffer boundaries change from run to run, which leaves small
//  glitches that garble recognition. This converter carries its state across
//  buffers, so the result is the same however the audio is chunked.
//

import Foundation

nonisolated struct CaptionAudioResampler: Sendable {
    /// Input samples per output sample.
    private let step: Double
    /// Filter reach either side of the centre, in input samples.
    private let halfWidth: Int
    private let phaseCount: Int
    /// `phaseCount` filters of `2 * halfWidth + 1` taps each, one per
    /// fractional position between two input samples.
    private let taps: [Float]

    /// Input still needed for output yet to be produced; `pending[0]` is the
    /// input sample with index `pendingStart`.
    private var pending: [Float]
    private var pendingStart: Int
    private var inputCount = 0
    private var outputCount = 0

    init(inputRate: Double, outputRate: Double = 16_000, zeroCrossings: Int = 10) {
        let inputRate = max(1, inputRate)
        step = inputRate / outputRate

        // Low-pass just below the lower of the two Nyquist frequencies.
        let cutoff = min(1, outputRate / inputRate) * 0.94
        halfWidth = Int((Double(zeroCrossings) / cutoff).rounded(.up))
        // A whole-number ratio (48 kHz to 16 kHz) always lands on a sample.
        phaseCount = step == step.rounded() ? 1 : 512

        let tapCount = 2 * halfWidth + 1
        var taps = [Float](repeating: 0, count: phaseCount * tapCount)
        for phase in 0..<phaseCount {
            let fraction = Double(phase) / Double(phaseCount)
            var sum = 0.0
            var filter = [Double](repeating: 0, count: tapCount)
            for tap in 0..<tapCount {
                // Distance from the output position to this input sample.
                let distance = Double(tap - halfWidth) - fraction
                let x = distance * cutoff
                let sinc = abs(x) < 1e-9 ? 1 : sin(.pi * x) / (.pi * x)
                let window = 0.5 + 0.5 * cos(.pi * min(1, abs(distance) / Double(halfWidth + 1)))
                filter[tap] = sinc * window
                sum += filter[tap]
            }
            for tap in 0..<tapCount {
                taps[phase * tapCount + tap] = Float(filter[tap] / sum)
            }
        }
        self.taps = taps

        pending = [Float](repeating: 0, count: halfWidth)
        pendingStart = -halfWidth
    }

    mutating func process(_ input: [Float]) -> [Float] {
        pending += input
        inputCount += input.count
        return drain(upTo: inputCount)
    }

    /// The last few samples, once there is no more input.
    mutating func finish() -> [Float] {
        pending += [Float](repeating: 0, count: halfWidth + 1)
        return drain(upTo: inputCount + halfWidth + 1)
    }

    private mutating func drain(upTo availableEnd: Int) -> [Float] {
        let tapCount = 2 * halfWidth + 1
        var output: [Float] = []

        while true {
            let position = Double(outputCount) * step
            let centre = Int(position.rounded(.down))
            // No output beyond the end of the real input.
            guard centre < inputCount, centre + halfWidth < availableEnd else { break }

            var phase = Int(((position - Double(centre)) * Double(phaseCount)).rounded())
            var first = centre - halfWidth
            if phase == phaseCount {
                phase = 0
                first += 1
            }
            guard first + tapCount <= availableEnd else { break }

            let offset = first - pendingStart
            let tapOffset = phase * tapCount
            var sample: Float = 0
            pending.withUnsafeBufferPointer { samples in
                taps.withUnsafeBufferPointer { filter in
                    for tap in 0..<tapCount {
                        sample += samples[offset + tap] * filter[tapOffset + tap]
                    }
                }
            }
            output.append(sample)
            outputCount += 1
        }

        // Keep only what later output can still reach.
        let nextCentre = Int((Double(outputCount) * step).rounded(.down))
        let keepFrom = min(nextCentre - halfWidth, availableEnd) - pendingStart
        if keepFrom > 0 {
            pending.removeFirst(min(keepFrom, pending.count))
            pendingStart += keepFrom
        }
        return output
    }
}
