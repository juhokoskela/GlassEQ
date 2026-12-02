import Accelerate
import Foundation

public enum EQRouteFrequencyPolicy {
    public static let maximumProfileFrequency = 20_000.0
    public static let maximumSampleRateFraction = 0.45

    public static func maximumUsableFrequency(sampleRate: Double) -> Double {
        guard sampleRate.isFinite, sampleRate > 0 else {
            return maximumProfileFrequency
        }
        return min(maximumProfileFrequency, sampleRate * maximumSampleRateFraction)
    }

    public static func supports(_ filter: EQFilter, sampleRate: Double) -> Bool {
        sampleRate.isFinite
            && sampleRate > 0
            && filter.frequency.isFinite
            && filter.frequency <= maximumUsableFrequency(sampleRate: sampleRate)
    }

    public static func inactiveEnabledFilterCount(profile: EQProfile, sampleRate: Double) -> Int {
        profile.activeChannels.reduce(0) { count, channel in
            count + profile[channel: channel].filters.count { $0.isEnabled && !supports($0, sampleRate: sampleRate) }
        }
    }
}

public struct BiquadCoefficients: Equatable, Sendable {
    public var b0: Double
    public var b1: Double
    public var b2: Double
    public var a1: Double
    public var a2: Double

    public init(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
        self.b0 = b0
        self.b1 = b1
        self.b2 = b2
        self.a1 = a1
        self.a2 = a2
    }

    static func enabled(for filters: [EQFilter], sampleRate: Double, maximumUsableFrequency: Double? = nil) -> [Self] {
        filters.compactMap { filter in
            guard filter.isEnabled else { return nil }
            return make(filter: filter, sampleRate: sampleRate, maximumUsableFrequency: maximumUsableFrequency)
        }
    }

    public static let identity = BiquadCoefficients(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)

    public static func make(
        filter: EQFilter,
        sampleRate: Double,
        maximumUsableFrequency: Double? = nil
    ) -> BiquadCoefficients {
        let processingCeiling = EQRouteFrequencyPolicy.maximumUsableFrequency(sampleRate: sampleRate)
        let routeCeiling = maximumUsableFrequency ?? processingCeiling
        guard filter.isEnabled,
            sampleRate.isFinite,
            sampleRate > 0,
            routeCeiling.isFinite,
            routeCeiling > 0,
            filter.frequency.isFinite,
            filter.frequency <= min(processingCeiling, routeCeiling)
        else {
            return .identity
        }

        if filter.gainDB == 0, filter.q.isFinite {
            switch filter.kind {
            case .peak, .lowShelf, .highShelf: return .identity
            case .highPass, .lowPass: break
            }
        }

        let frequency = max(filter.frequency, 1)
        let q = max(filter.q, 0.000_1)
        let omega = 2 * Double.pi * frequency / sampleRate
        let sinOmega = sin(omega)
        let cosOmega = cos(omega)
        let alpha = sinOmega / (2 * q)
        let amplitude = pow(10, filter.gainDB / 40)

        let raw: (b0: Double, b1: Double, b2: Double, a0: Double, a1: Double, a2: Double)

        switch filter.kind {
        case .peak:
            raw = (
                b0: 1 + alpha * amplitude,
                b1: -2 * cosOmega,
                b2: 1 - alpha * amplitude,
                a0: 1 + alpha / amplitude,
                a1: -2 * cosOmega,
                a2: 1 - alpha / amplitude
            )
        case .lowShelf, .highShelf:
            let sum = amplitude + 1
            let difference = amplitude - 1
            let low = (outer: sum - difference * cosOmega, middle: difference - sum * cosOmega)
            let high = (outer: sum + difference * cosOmega, middle: -(difference + sum * cosOmega))
            let (numerator, denominator) = filter.kind == .lowShelf ? (low, high) : (high, low)
            let damping = 2 * sqrt(amplitude) * alpha
            raw = (
                b0: amplitude * (numerator.outer + damping),
                b1: 2 * amplitude * numerator.middle,
                b2: amplitude * (numerator.outer - damping),
                a0: denominator.outer + damping,
                a1: 2 * denominator.middle,
                a2: denominator.outer - damping
            )
        case .highPass, .lowPass:
            let lowPass = filter.kind == .lowPass
            let gain = lowPass ? 1 - cosOmega : 1 + cosOmega
            raw = (
                b0: gain / 2, b1: lowPass ? gain : -gain, b2: gain / 2,
                a0: 1 + alpha, a1: -2 * cosOmega, a2: 1 - alpha
            )
        }

        return BiquadCoefficients(
            b0: raw.b0 / raw.a0,
            b1: raw.b1 / raw.a0,
            b2: raw.b2 / raw.a0,
            a1: raw.a1 / raw.a0,
            a2: raw.a2 / raw.a0
        )
    }
}

struct RenderBiquadCoefficients: Equatable, Sendable {
    var b0: Float
    var b1: Float
    var b2: Float
    var a1: Float
    var a2: Float

    init(_ coefficients: BiquadCoefficients) {
        self.b0 = Float(coefficients.b0)
        self.b1 = Float(coefficients.b1)
        self.b2 = Float(coefficients.b2)
        self.a1 = Float(coefficients.a1)
        self.a2 = Float(coefficients.a2)
    }

    var hasStablePoles: Bool {
        let a1 = Double(a1)
        let a2 = Double(a2)
        return abs(a2) < 1
            && 1 + a1 + a2 > 0
            && 1 - a1 + a2 > 0
    }

    var isNumericallySafe: Bool {
        b0.isFinite
            && b1.isFinite
            && b2.isFinite
            && a1.isFinite
            && a2.isFinite
            && hasStablePoles
    }
}

public struct BiquadState: Sendable {
    private static let denormalFlushThreshold: Float = 1.0e-20

    public var z1: Float = 0
    public var z2: Float = 0

    public init() {}

    mutating func process(_ input: Float, coefficients c: RenderBiquadCoefficients) -> Float {
        processWithDiagnostics(input, coefficients: c).sample
    }

    mutating func processWithDiagnostics(
        _ input: Float,
        coefficients c: RenderBiquadCoefficients
    ) -> (sample: Float, encounteredNonFinite: Bool) {
        let y = c.b0 * input + z1
        let nextZ1 = c.b1 * input - c.a1 * y + z2
        let nextZ2 = c.b2 * input - c.a2 * y
        let encounteredNonFinite =
            !input.isFinite
            || !y.isFinite
            || !nextZ1.isFinite
            || !nextZ2.isFinite
        z1 = Self.flushDenormal(nextZ1)
        z2 = Self.flushDenormal(nextZ2)
        return (Self.flushDenormal(y), encounteredNonFinite)
    }

    public mutating func process(_ input: Float, coefficients c: BiquadCoefficients) -> Float {
        let x = Double(input)
        let y = c.b0 * x + Double(z1)
        z1 = Self.flushDenormal(Float(c.b1 * x - c.a1 * y + Double(z2)))
        z2 = Self.flushDenormal(Float(c.b2 * x - c.a2 * y))
        return Self.flushDenormal(Float(y))
    }

    private static func flushDenormal(_ value: Float) -> Float {
        let magnitude = abs(value)
        return magnitude >= denormalFlushThreshold && magnitude <= .greatestFiniteMagnitude ? value : 0
    }
}

public struct FrequencyResponsePoint: Equatable, Sendable {
    public var frequency: Double
    public var magnitudeDB: Double

    public init(frequency: Double, magnitudeDB: Double) {
        self.frequency = frequency
        self.magnitudeDB = magnitudeDB
    }
}

public enum FrequencyResponse {
    public static func magnitudeDB(
        for coefficients: BiquadCoefficients,
        frequency: Double,
        sampleRate: Double
    ) -> Double {
        let omega = 2 * Double.pi * frequency / sampleRate
        let z1r = cos(-omega)
        let z1i = sin(-omega)
        let z2r = cos(-2 * omega)
        let z2i = sin(-2 * omega)

        let numeratorReal = coefficients.b0 + coefficients.b1 * z1r + coefficients.b2 * z2r
        let numeratorImag = coefficients.b1 * z1i + coefficients.b2 * z2i
        let denominatorReal = 1 + coefficients.a1 * z1r + coefficients.a2 * z2r
        let denominatorImag = coefficients.a1 * z1i + coefficients.a2 * z2i

        let numerator = hypot(numeratorReal, numeratorImag)
        let denominator = max(hypot(denominatorReal, denominatorImag), .leastNonzeroMagnitude)
        return 20 * log10(max(numerator / denominator, .leastNonzeroMagnitude))
    }

    public static func magnitudeDB(
        for filters: [EQFilter],
        preampDB: Double,
        frequency: Double,
        sampleRate: Double
    ) -> Double {
        magnitudeDB(
            for: BiquadCoefficients.enabled(for: filters, sampleRate: sampleRate),
            preampDB: preampDB,
            frequency: frequency,
            sampleRate: sampleRate
        )
    }

    public static func points(
        for filters: [EQFilter],
        preampDB: Double,
        sampleRate: Double = 48_000,
        count: Int = 96
    ) -> [FrequencyResponsePoint] {
        let coefficients = BiquadCoefficients.enabled(for: filters, sampleRate: sampleRate)
        return responsePoints(sampleRate: sampleRate, count: count) { frequency in
            magnitudeDB(for: coefficients, preampDB: preampDB, frequency: frequency, sampleRate: sampleRate)
        }
    }

    package static func renderedPoints(
        for filters: [EQFilter], sampleRate: Double, including frequencies: [Double]
    ) -> [FrequencyResponsePoint] {
        let responses = BiquadCoefficients.enabled(for: filters, sampleRate: sampleRate)
            .map { BiquadMagnitudeSquared(RenderBiquadCoefficients($0)) }
        return responsePoints(sampleRate: sampleRate, count: 96, including: frequencies) { frequency in
            let sine = sin(.pi * frequency / sampleRate)
            return cascadeMagnitudeDB(responses, at: sine * sine)
        }
    }

    public static func peakMagnitudeDB(
        for filters: [EQFilter],
        preampDB: Double,
        sampleRate: Double = 48_000
    ) -> Double {
        peakMagnitudeDB(
            for: filters,
            preampDB: preampDB,
            sampleRate: sampleRate,
            cancellationCheck: {}
        )
    }

    public static func peakMagnitudeDB(
        for filters: [EQFilter],
        preampDB: Double,
        sampleRate: Double = 48_000,
        cancellationCheck: @Sendable () throws -> Void
    ) rethrows -> Double {
        try cancellationCheck()
        let coefficients = BiquadCoefficients.enabled(for: filters, sampleRate: sampleRate)
            .map(RenderBiquadCoefficients.init)
        guard coefficients.allSatisfy(\.isNumericallySafe) else {
            return .infinity
        }
        return preampDB
            + (try boundedPeakMagnitudeDB(
                for: coefficients,
                cancellationCheck: cancellationCheck
            ))
    }

    public static func points(
        for source: EQConvolutionSource?,
        preampDB: Double,
        sampleRate: Double = 48_000,
        count: Int = 96
    ) -> [FrequencyResponsePoint] {
        points(
            for: source,
            preampDB: preampDB,
            sampleRate: sampleRate,
            count: count,
            cancellationCheck: {}
        )
    }

    public static func points(
        for source: EQConvolutionSource?,
        preampDB: Double,
        sampleRate: Double = 48_000,
        count: Int = 96,
        cancellationCheck: @Sendable () throws -> Void
    ) rethrows -> [FrequencyResponsePoint] {
        try cancellationCheck()
        func points(_ gain: (Double) throws -> Double) throws -> [FrequencyResponsePoint] {
            try responsePoints(sampleRate: sampleRate, count: count) { frequency in
                try cancellationCheck()
                return preampDB + (try gain(frequency))
            }
        }

        switch source {
        case .magnitudeCurve(let curve):
            let sortedPoints = curve.points.sorted { $0.frequency < $1.frequency }
            let adjustedPoints = MinimumPhaseFIRCompiler.routeAdjustedPoints(
                sortedPoints,
                maximumUsableFrequency: max(20, EQRouteFrequencyPolicy.maximumUsableFrequency(sampleRate: sampleRate)),
                nyquistFrequency: sampleRate / 2
            )
            return try points { MinimumPhaseFIRCompiler.interpolatedGainDB(frequency: $0, points: adjustedPoints) }
        case .impulseResponse(let impulse):
            return try points {
                try impulseResponseMagnitudeDB(impulse, frequency: $0, cancellationCheck: cancellationCheck)
            }
        case nil:
            return try points { _ in 0 }
        }
    }

    private static func impulseResponseMagnitudeDB(
        _ impulse: ImpulseResponseSource,
        frequency: Double,
        cancellationCheck: @Sendable () throws -> Void
    ) rethrows -> Double {
        let samples = impulse.samples
        let blockLength = min(128, samples.count)
        guard blockLength > 0 else { return 20 * log10(Double.leastNonzeroMagnitude) }

        let omega = -2 * Double.pi * min(frequency, impulse.sampleRate / 2) / impulse.sampleRate
        let phases = (0..<blockLength).map { Double($0) * omega }
        var sines = [Double](repeating: 0, count: blockLength)
        var cosines = sines
        vForce.sincos(phases, sinResult: &sines, cosResult: &cosines)
        let blockCosine = cos(Double(blockLength) * omega)
        let blockSine = sin(Double(blockLength) * omega)

        // Horner's rule combines short DTFTs at the requested frequency. The
        // last block is visited first, with its missing coefficients already zero.
        var coefficients = [Double](repeating: 0, count: blockLength)
        var real = 0.0
        var imaginary = 0.0
        let lastBlock = (samples.count - 1) / blockLength
        for blockIndex in (0...lastBlock).reversed() {
            let start = blockIndex * blockLength
            if start.isMultiple(of: 256) { try cancellationCheck() }
            let block = samples[start..<min(start + blockLength, samples.count)]
            vDSP.convertElements(of: block, to: &coefficients)
            let blockReal = vDSP.dot(coefficients, cosines)
            let blockImaginary = vDSP.dot(coefficients, sines)
            let nextReal = blockReal + real * blockCosine - imaginary * blockSine
            imaginary = blockImaginary + real * blockSine + imaginary * blockCosine
            real = nextReal
        }
        return 20 * log10(max(hypot(real, imaginary), .leastNonzeroMagnitude))
    }

    public static func peakMagnitudeDB(
        for source: EQConvolutionSource?,
        preampDB: Double,
        sampleRate: Double = 48_000
    ) -> Double {
        do {
            return try peakMagnitudeDB(
                for: source,
                preampDB: preampDB,
                sampleRate: sampleRate,
                cancellationCheck: {}
            )
        } catch {
            return .infinity
        }
    }

    public static func peakMagnitudeDB(
        for source: EQConvolutionSource?,
        preampDB: Double,
        sampleRate: Double = 48_000,
        cancellationCheck: @Sendable () throws -> Void
    ) throws -> Double {
        try cancellationCheck()
        let maximumFrequency = EQRouteFrequencyPolicy.maximumUsableFrequency(
            sampleRate: sampleRate
        )
        let samples: [Float]
        switch source {
        case .magnitudeCurve(let curve):
            do {
                samples = try MinimumPhaseFIRCompiler.compile(
                    points: curve.points,
                    sampleRate: sampleRate,
                    maximumUsableFrequency: maximumFrequency,
                    cancellationCheck: cancellationCheck
                )
            } catch is MinimumPhaseFIRCompilerError {
                return .infinity
            }
        case .impulseResponse(let impulse):
            samples = impulse.samples
        case nil:
            return preampDB
        }
        return preampDB + (try convolutionPeakUpperBoundDB(samples, cancellationCheck: cancellationCheck))
    }

    private static func convolutionPeakUpperBoundDB(
        _ impulseResponse: [Float],
        cancellationCheck: @Sendable () throws -> Void
    ) throws -> Double {
        do {
            return try MinimumPhaseFIRCompiler.certifiedPeakMagnitudeDB(
                impulseResponse: impulseResponse,
                cancellationCheck: cancellationCheck
            )
        } catch is MinimumPhaseFIRCompilerError {
            return try MinimumPhaseFIRCompiler.coefficientL1UpperBoundDB(
                impulseResponse,
                cancellationCheck: cancellationCheck
            )
        }
    }

    private static func boundedPeakMagnitudeDB(
        for coefficients: [RenderBiquadCoefficients],
        cancellationCheck: @Sendable () throws -> Void
    ) rethrows -> Double {
        try cancellationCheck()
        guard !coefficients.isEmpty else {
            return 0
        }

        let responses = coefficients.map(BiquadMagnitudeSquared.init)
        func intervalForRange(_ lower: Double, _ upper: Double) -> PeakSearchInterval {
            PeakSearchInterval(
                lower: lower, upper: upper, upperBoundDB: cascadeUpperBoundDB(responses, lower: lower, upper: upper))
        }
        var intervals = PeakSearchQueue(intervalForRange(0, 1))
        var bestMagnitudeDB =
            [0.0, 0.5, 1.0]
            .map { cascadeMagnitudeDB(responses, at: $0) }
            .max() ?? 0

        let toleranceDB = 0.01
        let maximumIterations = 8_192
        for iteration in 0..<maximumIterations {
            if iteration.isMultiple(of: 16) {
                try cancellationCheck()
            }
            guard let interval = intervals.removeMaximum() else {
                return bestMagnitudeDB
            }
            guard interval.upperBoundDB.isFinite else {
                return .infinity
            }
            if interval.upperBoundDB - bestMagnitudeDB <= toleranceDB {
                return max(bestMagnitudeDB, interval.upperBoundDB)
            }

            let middle = (interval.lower + interval.upper) / 2
            guard middle > interval.lower, middle < interval.upper else {
                return max(bestMagnitudeDB, interval.upperBoundDB)
            }
            bestMagnitudeDB = max(
                bestMagnitudeDB,
                cascadeMagnitudeDB(responses, at: middle)
            )
            intervals.insert(intervalForRange(interval.lower, middle))
            intervals.insert(intervalForRange(middle, interval.upper))
        }

        try cancellationCheck()
        return max(
            bestMagnitudeDB,
            intervals.maximumUpperBoundDB ?? bestMagnitudeDB
        )
    }

    private static func cascadeMagnitudeDB(
        _ responses: [BiquadMagnitudeSquared],
        at position: Double
    ) -> Double {
        responses.reduce(0.0) { magnitudeDB, response in
            let ratio = max(response.ratio(at: position), .leastNonzeroMagnitude)
            return magnitudeDB + 10 * log10(ratio)
        }
    }

    private static func cascadeUpperBoundDB(
        _ responses: [BiquadMagnitudeSquared],
        lower: Double,
        upper: Double
    ) -> Double {
        responses.reduce(0.0) { magnitudeDB, response in
            let maximumRatio = response.maximumRatio(lower: lower, upper: upper)
            guard maximumRatio.isFinite else {
                return .infinity
            }
            return magnitudeDB + 10 * log10(max(maximumRatio, .leastNonzeroMagnitude))
        }
    }

    private static func magnitudeDB(
        for coefficients: [BiquadCoefficients],
        preampDB: Double,
        frequency: Double,
        sampleRate: Double
    ) -> Double {
        coefficients.reduce(preampDB) { magnitude, coefficients in
            magnitude + magnitudeDB(for: coefficients, frequency: frequency, sampleRate: sampleRate)
        }
    }

    private static func responsePoints(
        sampleRate: Double, count: Int, including frequencies: [Double] = [], magnitudeDB: (Double) throws -> Double
    ) rethrows -> [FrequencyResponsePoint] {
        let minimum = 20.0
        let maximum = max(minimum, EQRouteFrequencyPolicy.maximumUsableFrequency(sampleRate: sampleRate))
        let count = max(count, 2)
        let lower = log10(minimum)
        let width = log10(maximum) - lower
        var grid = (0..<count).map { index in
            pow(10, lower + width * (Double(index) / Double(count - 1)))
        }
        grid[0] = minimum
        grid[count - 1] = maximum
        if !frequencies.isEmpty {
            grid = Set(grid).union(frequencies.lazy.filter { (minimum...maximum).contains($0) }).sorted()
        }
        return try grid.map { FrequencyResponsePoint(frequency: $0, magnitudeDB: try magnitudeDB($0)) }
    }
}

private struct PeakSearchInterval {
    var lower: Double
    var upper: Double
    var upperBoundDB: Double
}

private struct PeakSearchQueue {
    private var storage: [PeakSearchInterval]

    init(_ interval: PeakSearchInterval) {
        self.storage = [interval]
    }

    var maximumUpperBoundDB: Double? {
        storage.first?.upperBoundDB
    }

    mutating func insert(_ interval: PeakSearchInterval) {
        storage.append(interval)
        var child = storage.count - 1
        while child > 0 {
            let parent = (child - 1) / 2
            guard storage[child].upperBoundDB > storage[parent].upperBoundDB else {
                return
            }
            storage.swapAt(child, parent)
            child = parent
        }
    }

    mutating func removeMaximum() -> PeakSearchInterval? {
        guard !storage.isEmpty else {
            return nil
        }
        guard storage.count > 1 else {
            return storage.removeLast()
        }
        let maximum = storage[0]
        storage[0] = storage.removeLast()
        var parent = 0
        while true {
            let left = parent * 2 + 1
            guard left < storage.count else {
                break
            }
            let right = left + 1
            let rightIsLarger =
                right < storage.count
                && storage[right].upperBoundDB > storage[left].upperBoundDB
            let child = rightIsLarger ? right : left
            guard storage[child].upperBoundDB > storage[parent].upperBoundDB else {
                break
            }
            storage.swapAt(parent, child)
            parent = child
        }
        return maximum
    }
}

private struct BiquadMagnitudeSquared {
    private struct Terms {
        var sum: Double
        var pair: Double
        var difference: Double

        init(_ c0: Double, _ c1: Double, _ c2: Double) {
            sum = c0 + c1 + c2
            pair = c0 + c2
            difference = c0 - c2
        }

        var polynomial: (constant: Double, linear: Double, quadratic: Double) {
            (
                constant: sum * sum,
                linear: 4 * (difference * difference - sum * pair),
                quadratic: 4 * (pair * pair - difference * difference)
            )
        }

        func value(at position: Double) -> Double {
            let real = sum - 2 * pair * position
            return real * real
                + 4 * position * (1 - position) * difference * difference
        }
    }

    private let numerator: Terms
    private let denominator: Terms
    private let stationaryPoints: [Double]

    init(_ coefficients: RenderBiquadCoefficients) {
        numerator = Terms(Double(coefficients.b0), Double(coefficients.b1), Double(coefficients.b2))
        denominator = Terms(1, Double(coefficients.a1), Double(coefficients.a2))
        stationaryPoints = Self.stationaryPoints(numerator: numerator, denominator: denominator)
    }

    func ratio(at position: Double) -> Double {
        let denominatorValue = denominator.value(at: position)
        guard denominatorValue.isFinite, denominatorValue > 0 else {
            return .infinity
        }
        return numerator.value(at: position) / denominatorValue
    }

    func maximumRatio(lower: Double, upper: Double) -> Double {
        var maximum = max(ratio(at: lower), ratio(at: upper))
        for position in stationaryPoints where position > lower && position < upper {
            maximum = max(maximum, ratio(at: position))
        }
        return maximum.nextUp
    }

    private static func stationaryPoints(numerator: Terms, denominator: Terms) -> [Double] {
        let n = numerator.polynomial
        let d = denominator.polynomial
        let quadratic = n.quadratic * d.linear - n.linear * d.quadratic
        let linear = 2 * (n.quadratic * d.constant - n.constant * d.quadratic)
        let constant = n.linear * d.constant - n.constant * d.linear

        if quadratic == 0 {
            guard linear != 0 else {
                return []
            }
            return [-constant / linear]
        }

        var discriminant = linear * linear - 4 * quadratic * constant
        let discriminantScale = linear * linear + abs(4 * quadratic * constant)
        if discriminant < 0,
            abs(discriminant) <= 64 * Double.ulpOfOne * discriminantScale
        {
            discriminant = 0
        }
        guard discriminant >= 0, discriminant.isFinite else {
            return []
        }

        let root = sqrt(discriminant)
        let signedRoot = linear >= 0 ? root : -root
        let firstTerm = -0.5 * (linear + signedRoot)
        guard firstTerm != 0 else {
            return [-linear / (2 * quadratic)]
        }
        return [
            firstTerm / quadratic,
            constant / firstTerm,
        ]
    }
}

public enum EQProfileAnalysis {
    public static func recommendedPreampDB(
        profile: EQProfile,
        sampleRate: Double = 48_000,
        cancellationCheck: @Sendable () throws -> Void = {}
    ) throws -> Double {
        try cancellationCheck()
        let peaks = try profile.activeChannels.map { channel in
            let settings = profile[channel: channel]
            return try peakMagnitudeDB(
                mode: profile.mode, filters: settings.filters, source: settings.convolution,
                preampDB: settings.preampDB, sampleRate: sampleRate, cancellationCheck: cancellationCheck)
        }
        try cancellationCheck()
        return profile.activePreampDB - max((peaks.max() ?? 0) + 0.5, 0)
    }

    package static func peakMagnitudeDB(
        mode: EQMode,
        filters: [EQFilter],
        source: EQConvolutionSource?,
        preampDB: Double,
        sampleRate: Double,
        cancellationCheck: @Sendable () throws -> Void
    ) throws -> Double {
        if mode == .convolution {
            return try FrequencyResponse.peakMagnitudeDB(
                for: source,
                preampDB: preampDB,
                sampleRate: sampleRate,
                cancellationCheck: cancellationCheck
            )
        }
        return try FrequencyResponse.peakMagnitudeDB(
            for: filters,
            preampDB: preampDB,
            sampleRate: sampleRate,
            cancellationCheck: cancellationCheck
        )
    }
}
