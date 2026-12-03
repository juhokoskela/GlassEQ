import Foundation

public enum EQProgrammeComparisonSelection: UInt8, Codable, Equatable, Sendable {
    case equalized
    case reference
}

public struct EQProgrammeComparisonSnapshot: Codable, Equatable, Sendable {
    public var isActive: Bool
    public var isReady: Bool
    public var selection: EQProgrammeComparisonSelection

    public init(
        isActive: Bool = false,
        isReady: Bool = false,
        selection: EQProgrammeComparisonSelection = .equalized
    ) {
        self.isActive = isActive
        self.isReady = isReady
        self.selection = selection
    }
}

struct ProgrammeLoudnessGains: Equatable, Sendable {
    var equalized: Float = 1
    var reference: Float = 1
}

struct RealtimeProgrammeLoudnessMatcher: Sendable {
    private static let gatingBlockSegmentCount = 4
    private static let minimumGatedBlockCount = 4
    private static let matchHoldSegmentCount = 25  // 2.5 seconds at 100 ms per segment.
    private static let maximumAttenuationDB = -60.0

    // Precomputed off the audio thread so the first gate never triggers lazy static initialization.
    private let absoluteGateEnergy: Double
    private let matchedEnergyRatio: Double
    private var equalizedWeighting: [KWeightingChannel]
    private var referenceWeighting: [KWeightingChannel]
    // Each vector holds equalized and reference values for the same programme window.
    private var segmentEnergy = InlineArray<30, SIMD2<Double>>(repeating: .zero)
    private let segmentFrameCount: Int
    private let gainSmoothingCoefficient: Double
    private var segmentFrames = 0
    private var energyAccumulator = SIMD2<Double>.zero
    private var segmentWriteIndex = 0
    private var storedSegmentCount = 0
    private var targetGains = SIMD2<Double>(repeating: 1)
    private var currentGains = SIMD2<Double>(repeating: 1)
    private var readySegmentsRemaining = 0

    var isReady: Bool { readySegmentsRemaining > 0 }

    init(
        sampleRate: Double,
        channelCount: Int,
        gainSmoothingSeconds: Double = 0.5
    ) {
        self.absoluteGateEnergy = pow(10, (-70.0 + 0.691) / 10)
        self.matchedEnergyRatio = pow(10, 0.5 / 10)
        let validSampleRate =
            sampleRate.isFinite && sampleRate > 0
            ? sampleRate
            : 48_000
        let channels = max(channelCount, 1)
        self.equalizedWeighting = (0..<channels).map { _ in
            KWeightingChannel(sampleRate: validSampleRate)
        }
        self.referenceWeighting = (0..<channels).map { _ in
            KWeightingChannel(sampleRate: validSampleRate)
        }
        self.segmentFrameCount = max(Int((validSampleRate * 0.1).rounded()), 1)
        let smoothingSeconds =
            gainSmoothingSeconds.isFinite && gainSmoothingSeconds > 0
            ? gainSmoothingSeconds
            : 0.5
        self.gainSmoothingCoefficient = 1 - exp(-1 / (validSampleRate * smoothingSeconds))
    }

    mutating func reset() {
        for index in equalizedWeighting.indices {
            equalizedWeighting[index].reset()
            referenceWeighting[index].reset()
        }
        segmentFrames = 0
        energyAccumulator = .zero
        segmentWriteIndex = 0
        storedSegmentCount = 0
        targetGains = .init(repeating: 1)
        currentGains = targetGains
        readySegmentsRemaining = 0
    }

    mutating func observeFrame(
        equalized: UnsafeBufferPointer<Float>,
        reference: UnsafeBufferPointer<Float>,
        sampleOffset: Int,
        channelCount: Int
    ) -> ProgrammeLoudnessGains {
        let availableSamples = min(
            max(equalized.count - sampleOffset, 0),
            max(reference.count - sampleOffset, 0)
        )
        let channels = min(max(channelCount, 1), equalizedWeighting.count, availableSamples)
        for channel in 0..<channels {
            let wet = equalizedWeighting[channel].process(equalized[sampleOffset + channel])
            let dry = referenceWeighting[channel].process(reference[sampleOffset + channel])
            energyAccumulator += SIMD2(Double(wet * wet), Double(dry * dry))
        }

        segmentFrames += 1
        if segmentFrames >= segmentFrameCount {
            finishSegment()
        }
        currentGains += (targetGains - currentGains) * gainSmoothingCoefficient
        return gains
    }

    var gains: ProgrammeLoudnessGains {
        ProgrammeLoudnessGains(
            equalized: Float(currentGains.x),
            reference: Float(currentGains.y)
        )
    }

    private mutating func finishSegment() {
        let divisor = Double(max(segmentFrames, 1))
        segmentEnergy[segmentWriteIndex] = energyAccumulator / divisor
        segmentWriteIndex = (segmentWriteIndex + 1) % segmentEnergy.count
        storedSegmentCount = min(storedSegmentCount + 1, segmentEnergy.count)
        segmentFrames = 0
        energyAccumulator = .zero

        updateProgrammeMatch()
    }

    private mutating func updateProgrammeMatch() {
        guard storedSegmentCount >= Self.gatingBlockSegmentCount else {
            return
        }

        // Borrow inline storage once as a span so the gate scan does not copy the 480-byte buffer.
        let segments = segmentEnergy.span
        let oldest = (segmentWriteIndex - storedSegmentCount + segments.count) % segments.count

        // Gate both branches with the same programme windows. Independent gates could compare
        // different passages and turn the matcher itself into an A/B bias.
        var absoluteGatedJointEnergy = 0.0
        var absoluteGatedBlockCount = 0
        for blockEnd in (Self.gatingBlockSegmentCount - 1)..<storedSegmentCount {
            let block = Self.blockEnergy(endingAt: blockEnd, in: segments, oldest: oldest)
            let jointEnergy = max(block.x, block.y)
            if jointEnergy >= absoluteGateEnergy {
                absoluteGatedJointEnergy += jointEnergy
                absoluteGatedBlockCount += 1
            }
        }
        guard absoluteGatedBlockCount >= Self.minimumGatedBlockCount else {
            readySegmentsRemaining = 0
            return
        }
        // A loud transient can lift the relative gate above programme that is still audible.
        readySegmentsRemaining = max(readySegmentsRemaining - 1, 0)

        let relativeGate =
            absoluteGatedJointEnergy
            / Double(absoluteGatedBlockCount)
            * 0.1
        let gate = max(absoluteGateEnergy, relativeGate)
        var gatedEnergy = SIMD2<Double>.zero
        var gatedBlockCount = 0
        for blockEnd in (Self.gatingBlockSegmentCount - 1)..<storedSegmentCount {
            let block = Self.blockEnergy(endingAt: blockEnd, in: segments, oldest: oldest)
            guard max(block.x, block.y) >= gate else {
                continue
            }
            gatedEnergy += block
            gatedBlockCount += 1
        }
        guard gatedBlockCount >= Self.minimumGatedBlockCount,
            gatedEnergy.x.isFinite, gatedEnergy.y.isFinite,
            gatedEnergy.x > 0, gatedEnergy.y > 0
        else {
            return
        }

        let outputEnergy = gatedEnergy * currentGains * currentGains
        if max(outputEnergy.x, outputEnergy.y) <= min(outputEnergy.x, outputEnergy.y) * matchedEnergyRatio {
            readySegmentsRemaining = Self.matchHoldSegmentCount
        }
        let differenceDB = 10 * log10(gatedEnergy.x / gatedEnergy.y)
        // Never boost the quieter branch: matching by attenuation preserves the profile's
        // available headroom and cannot manufacture a new clipping path.
        let attenuation = pow(10, max(-abs(differenceDB), Self.maximumAttenuationDB) / 20)
        targetGains = differenceDB > 0 ? SIMD2(attenuation, 1) : SIMD2(1, attenuation)
    }

    private static func blockEnergy(
        endingAt orderedEndIndex: Int,
        in segments: Span<SIMD2<Double>>,
        oldest: Int
    ) -> SIMD2<Double> {
        var sum = SIMD2<Double>.zero
        let count = segments.count
        let first = orderedEndIndex - gatingBlockSegmentCount + 1
        for orderedIndex in first...orderedEndIndex {
            sum += segments[(oldest + orderedIndex) % count]
        }
        return sum / Double(gatingBlockSegmentCount)
    }

}

private struct KWeightingChannel: Sendable {
    private var shelf: KWeightingBiquad
    private var highPass: KWeightingBiquad

    init(sampleRate: Double) {
        self.shelf = KWeightingBiquad(coefficients: .kWeightingShelf(sampleRate: sampleRate))
        self.highPass = KWeightingBiquad(coefficients: .kWeightingHighPass(sampleRate: sampleRate))
    }

    mutating func process(_ sample: Float) -> Float {
        highPass.process(shelf.process(sample))
    }

    mutating func reset() {
        shelf.reset()
        highPass.reset()
    }
}

private struct KWeightingBiquad: Sendable {
    private let coefficients: KWeightingCoefficients
    private var z1: Float = 0
    private var z2: Float = 0

    init(coefficients: KWeightingCoefficients) {
        self.coefficients = coefficients
    }

    mutating func process(_ input: Float) -> Float {
        let output = coefficients.b0 * input + z1
        let nextZ1 = coefficients.b1 * input - coefficients.a1 * output + z2
        let nextZ2 = coefficients.b2 * input - coefficients.a2 * output
        guard output.isFinite, nextZ1.isFinite, nextZ2.isFinite else {
            reset()
            return 0
        }
        z1 = nextZ1
        z2 = nextZ2
        return output
    }

    mutating func reset() {
        z1 = 0
        z2 = 0
    }
}

struct KWeightingCoefficients: Sendable {
    var b0: Float
    var b1: Float
    var b2: Float
    var a1: Float
    var a2: Float

    static func kWeightingShelf(sampleRate: Double) -> Self {
        let frequency = 1_681.974_450_955_533
        let gainDB = 3.999_843_853_973_347
        let q = 0.707_175_236_955_419_6
        let k = tan(.pi * frequency / sampleRate)
        let highGain = pow(10, gainDB / 20)
        let bandGain = pow(highGain, 0.499_666_774_154_541_6)
        let denominator = 1 + k / q + k * k
        return Self(
            b0: Float((highGain + bandGain * k / q + k * k) / denominator),
            b1: Float(2 * (k * k - highGain) / denominator),
            b2: Float((highGain - bandGain * k / q + k * k) / denominator),
            a1: Float(2 * (k * k - 1) / denominator),
            a2: Float((1 - k / q + k * k) / denominator)
        )
    }

    static func kWeightingHighPass(sampleRate: Double) -> Self {
        let frequency = 38.135_470_876_024_44
        let q = 0.500_327_037_323_877_3
        let k = tan(.pi * frequency / sampleRate)
        let denominator = 1 + k / q + k * k
        return Self(
            b0: 1,
            b1: -2,
            b2: 1,
            a1: Float(2 * (k * k - 1) / denominator),
            a2: Float((1 - k / q + k * k) / denominator)
        )
    }
}
