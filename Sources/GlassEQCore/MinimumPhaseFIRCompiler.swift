import Accelerate
import Foundation

public enum MinimumPhaseFIRCompilerError: Error, Equatable, Sendable {
    case invalidSampleRate
    case insufficientPoints
    case invalidPoint
    case duplicateFrequency(Double)
    case transformSetupFailed
    case nonFiniteImpulseResponse
}

public enum MinimumPhaseFIRCompiler {
    public static let synthesisVersion: UInt16 = 1
    public static let tapCount = 16_384
    private static let peakAnalysisOversamplingFactor = 16

    public static func compile(
        points: [EQMagnitudePoint],
        sampleRate: Double,
        maximumUsableFrequency: Double? = nil,
        cancellationCheck: @Sendable () throws -> Void = {}
    ) throws -> [Float] {
        try cancellationCheck()
        guard sampleRate.isFinite, sampleRate > 0 else {
            throw MinimumPhaseFIRCompilerError.invalidSampleRate
        }

        let sortedPoints = try validatedPoints(points)
        let nyquist = sampleRate / 2
        let synthesisPoints = routeAdjustedPoints(
            sortedPoints,
            maximumUsableFrequency: maximumUsableFrequency,
            nyquistFrequency: nyquist
        )
        try cancellationCheck()
        let forward = try fourierTransform(length: tapCount, direction: .forward)
        let inverse = try fourierTransform(length: tapCount, direction: .inverse, previous: forward)
        let halfCount = tapCount / 2
        var logMagnitudeReal = [Double](repeating: 0, count: tapCount)
        let zeroImaginary = [Double](repeating: 0, count: tapCount)

        for bin in 0...halfCount {
            if bin.isMultiple(of: 256) {
                try cancellationCheck()
            }
            let frequency = Double(bin) * nyquist / Double(halfCount)
            let gainDB = interpolatedGainDB(
                frequency: frequency,
                points: synthesisPoints
            )
            let logAmplitude = gainDB * log(10) / 20
            logMagnitudeReal[bin] = logAmplitude
            if bin > 0, bin < halfCount {
                logMagnitudeReal[tapCount - bin] = logAmplitude
            }
        }

        try cancellationCheck()
        var cepstrumReal = inverse.transform(real: logMagnitudeReal, imaginary: zeroImaginary).real
        try cancellationCheck()
        let inverseScale = 1 / Double(tapCount)
        cepstrumReal[0] *= inverseScale
        for index in 1..<halfCount {
            if index.isMultiple(of: 256) {
                try cancellationCheck()
            }
            cepstrumReal[index] *= 2 * inverseScale
        }
        cepstrumReal[halfCount] *= inverseScale
        for index in (halfCount + 1)..<tapCount {
            if index.isMultiple(of: 256) {
                try cancellationCheck()
            }
            cepstrumReal[index] = 0
        }
        try cancellationCheck()
        var spectrum = forward.transform(real: cepstrumReal, imaginary: zeroImaginary)
        try cancellationCheck()

        for index in 0..<tapCount {
            if index.isMultiple(of: 256) {
                try cancellationCheck()
            }
            let amplitude = exp(spectrum.real[index])
            let phase = spectrum.imaginary[index]
            spectrum.real[index] = amplitude * cos(phase)
            spectrum.imaginary[index] = amplitude * sin(phase)
        }

        try cancellationCheck()
        let impulseReal = inverse.transform(real: spectrum.real, imaginary: spectrum.imaginary).real
        try cancellationCheck()

        var impulse = [Float](repeating: 0, count: tapCount)
        for index in 0..<tapCount {
            if index.isMultiple(of: 256) {
                try cancellationCheck()
            }
            let value = impulseReal[index] * inverseScale
            guard value.isFinite else {
                throw MinimumPhaseFIRCompilerError.nonFiniteImpulseResponse
            }
            impulse[index] = Float(value)
        }
        return impulse
    }

    static func routeAdjustedPoints(
        _ points: [EQMagnitudePoint],
        maximumUsableFrequency: Double?,
        nyquistFrequency: Double
    ) -> [EQMagnitudePoint] {
        guard let maximumUsableFrequency,
            maximumUsableFrequency.isFinite,
            nyquistFrequency.isFinite,
            maximumUsableFrequency > 0,
            maximumUsableFrequency < nyquistFrequency
        else {
            return points
        }

        let ceilingGainDB = interpolatedGainDB(
            frequency: maximumUsableFrequency,
            points: points
        )
        var adjusted = points.filter { $0.frequency < maximumUsableFrequency }
        if let ceilingPoint = points.first(where: { $0.frequency == maximumUsableFrequency }) {
            adjusted.append(ceilingPoint)
        } else {
            adjusted.append(
                EQMagnitudePoint(
                    frequency: maximumUsableFrequency,
                    gainDB: ceilingGainDB
                ))
        }
        adjusted.append(
            contentsOf: points.lazy
                .filter {
                    $0.frequency > maximumUsableFrequency
                        && $0.frequency < nyquistFrequency
                }
                .map { EQMagnitudePoint(frequency: $0.frequency, gainDB: 0) })
        adjusted.append(EQMagnitudePoint(frequency: nyquistFrequency, gainDB: 0))
        return adjusted
    }

    static func certifiedPeakMagnitudeDB(
        impulseResponse: [Float],
        cancellationCheck: @Sendable () throws -> Void
    ) throws -> Double {
        try cancellationCheck()
        guard !impulseResponse.isEmpty else {
            return -.infinity
        }

        guard impulseResponse.count <= ImpulseResponseSource.maximumFrameCount else {
            return try coefficientL1UpperBoundDB(
                impulseResponse,
                cancellationCheck: cancellationCheck
            )
        }
        let minimumSampleCount = impulseResponse.count * peakAnalysisOversamplingFactor
        var sampleCount = 1
        while sampleCount < minimumSampleCount {
            sampleCount *= 2
        }
        let transform = try fourierTransform(length: sampleCount, direction: .forward, type: .complexReal)
        guard
            let peak = try sampledImpulsePeak(
                impulseResponse, length: sampleCount, transform: transform, cancellationCheck: cancellationCheck
            )
        else { return .infinity }

        // Bernstein's inequality bounds the unsampled response of this finite
        // trigonometric polynomial from its nearest oversampled FFT bin.
        let l1BoundDB = 20 * log10(max(peak.l1Norm, .leastNonzeroMagnitude))
        let samplingCorrection = cos(Double.pi * Double(impulseResponse.count - 1) / Double(sampleCount))
        guard samplingCorrection.isFinite, samplingCorrection > 0 else {
            return l1BoundDB
        }
        let sampledUpperBoundDB = 20 * log10(max(peak.magnitude / samplingCorrection, .leastNonzeroMagnitude))
        return min(sampledUpperBoundDB, l1BoundDB)
    }

    static func coefficientL1UpperBoundDB(
        _ impulseResponse: [Float],
        cancellationCheck: @Sendable () throws -> Void
    ) throws -> Double {
        var coefficientL1Norm = 0.0
        for (index, sample) in impulseResponse.enumerated() {
            if index.isMultiple(of: 256) {
                try cancellationCheck()
            }
            let sample = Double(sample)
            guard sample.isFinite else {
                return .infinity
            }
            coefficientL1Norm += abs(sample)
        }
        return 20 * log10(max(coefficientL1Norm, .leastNonzeroMagnitude))
    }

    public static func interpolatedGainDB(
        frequency: Double,
        points: [EQMagnitudePoint]
    ) -> Double {
        guard let first = points.first else {
            return 0
        }
        guard frequency > first.frequency else {
            return first.gainDB
        }
        guard let last = points.last, frequency < last.frequency else {
            return points.last?.gainDB ?? first.gainDB
        }

        var lowerIndex = 0
        var upperIndex = points.count - 1
        while lowerIndex + 1 < upperIndex {
            let middle = (lowerIndex + upperIndex) / 2
            if points[middle].frequency <= frequency {
                lowerIndex = middle
            } else {
                upperIndex = middle
            }
        }

        let lower = points[lowerIndex]
        let upper = points[upperIndex]
        let width = upper.frequency - lower.frequency
        let fraction: Double
        if width <= lower.frequency * Double.ulpOfOne.squareRoot() {
            // Subtracting rounded logarithms can erase the spacing between nearby frequencies.
            fraction =
                log1p((frequency - lower.frequency) / lower.frequency)
                / log1p(width / lower.frequency)
        } else {
            let lowerLog = log(lower.frequency)
            fraction = (log(frequency) - lowerLog) / (log(upper.frequency) - lowerLog)
        }
        return lower.gainDB + (upper.gainDB - lower.gainDB) * fraction
    }

    private static func validatedPoints(
        _ points: [EQMagnitudePoint]
    ) throws -> [EQMagnitudePoint] {
        guard points.count >= 2 else {
            throw MinimumPhaseFIRCompilerError.insufficientPoints
        }
        guard
            points.allSatisfy({
                $0.frequency.isFinite
                    && $0.frequency > 0
                    && $0.gainDB.isFinite
            })
        else {
            throw MinimumPhaseFIRCompilerError.invalidPoint
        }

        let sorted = points.sorted { $0.frequency < $1.frequency }
        for index in 1..<sorted.count where sorted[index].frequency == sorted[index - 1].frequency {
            throw MinimumPhaseFIRCompilerError.duplicateFrequency(sorted[index].frequency)
        }
        return sorted
    }
}

private func sampledImpulsePeak(
    _ impulse: [Float], length: Int, transform: vDSP.DiscreteFourierTransform<Double>,
    cancellationCheck: @Sendable () throws -> Void
) rethrows -> (magnitude: Double, l1Norm: Double)? {
    // vDSP's real transform takes alternating time samples in its split input.
    var even = [Double](repeating: 0, count: length / 2)
    var odd = even
    var l1Norm = 0.0
    for index in impulse.indices {
        if index.isMultiple(of: 256) { try cancellationCheck() }
        let sample = Double(impulse[index])
        guard sample.isFinite else { return nil }
        if index.isMultiple(of: 2) {
            even[index / 2] = sample
        } else {
            odd[index / 2] = sample
        }
        l1Norm += abs(sample)
    }
    try cancellationCheck()
    let spectrum = transform.transform(real: even, imaginary: odd)
    try cancellationCheck()

    // The real forward transform returns twice the DFT. Its first split pair
    // holds the separate real DC and Nyquist bins.
    let dc = spectrum.real[0]
    let nyquist = spectrum.imaginary[0]
    var peakPower = max(dc * dc, nyquist * nyquist)
    for index in 1..<spectrum.real.count {
        if index.isMultiple(of: 256) { try cancellationCheck() }
        let real = spectrum.real[index]
        let imaginary = spectrum.imaginary[index]
        peakPower = max(peakPower, real * real + imaginary * imaginary)
    }
    return (peakPower.squareRoot() * 0.5, l1Norm)
}

private func fourierTransform(
    length: Int, direction: vDSP.FourierTransformDirection,
    type: vDSP.DFTTransformType = .complexComplex,
    previous: vDSP.DiscreteFourierTransform<Double>? = nil
) throws -> vDSP.DiscreteFourierTransform<Double> {
    do {
        return try vDSP.DiscreteFourierTransform(
            previousDFT: previous, count: length, direction: direction, transformType: type,
            ofType: Double.self
        )
    } catch {
        throw MinimumPhaseFIRCompilerError.transformSetupFailed
    }
}
