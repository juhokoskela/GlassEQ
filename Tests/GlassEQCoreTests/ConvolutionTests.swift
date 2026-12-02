@testable import GlassEQCore
import Foundation
import Synchronization
import Testing

@Suite
struct ConvolutionTests {
    @Test
    func biquadConfigurationRetainsOneSourceSlotPerChannelWithoutPreparingKernels() {
        let configuration = EQConfiguration(profile: .flatParametric, sampleRate: 48_000, channelCount: 2)
        #expect(configuration.convolutionSources == [nil, nil])
        #expect(EQRenderConfiguration(configuration: configuration).convolutionKernels.isEmpty)
    }

    @Test
    func flatCurveCompilesToIdentityImpulse() throws {
        let impulse = try MinimumPhaseFIRCompiler.compile(
            points: [
                EQMagnitudePoint(frequency: 20, gainDB: 0),
                EQMagnitudePoint(frequency: 20_000, gainDB: 0),
            ],
            sampleRate: 48_000
        )

        #expect(abs(impulse[0] - 1) < 0.000_01)
        #expect(impulse.dropFirst().allSatisfy { abs($0) < 0.000_01 })
    }

    @Test
    func curveCompilerMatchesRequestedMagnitude() throws {
        let points = [
            EQMagnitudePoint(frequency: 20, gainDB: 6),
            EQMagnitudePoint(frequency: 1_000, gainDB: -3),
            EQMagnitudePoint(frequency: 20_000, gainDB: 2),
        ]
        let sampleRate = 48_000.0
        let impulse = try MinimumPhaseFIRCompiler.compile(
            points: points,
            sampleRate: sampleRate
        )

        for frequency in [0.0, 20, 100, 1_000, 8_000, 20_000, 24_000] {
            let expected = MinimumPhaseFIRCompiler.interpolatedGainDB(
                frequency: frequency,
                points: points
            )
            let actual = impulseMagnitudeDB(
                samples: impulse,
                frequency: frequency,
                sampleRate: sampleRate
            )
            #expect(abs(actual - expected) < 0.05)
        }
    }

    @Test(arguments: [46.875, 750.0, 18_000.0])
    func curveCompilerInterpolatesDistinctNearbyFrequencies(_ frequency: Double) throws {
        let points = [
            EQMagnitudePoint(frequency: 1, gainDB: 0),
            EQMagnitudePoint(frequency: frequency, gainDB: -6),
            EQMagnitudePoint(frequency: frequency.nextUp.nextUp, gainDB: 6),
            EQMagnitudePoint(frequency: 24_000, gainDB: 0),
        ]
        let midpointGain = MinimumPhaseFIRCompiler.interpolatedGainDB(frequency: frequency.nextUp, points: points)
        #expect(abs(midpointGain) < 1e-10)

        let impulse = try MinimumPhaseFIRCompiler.compile(points: points, sampleRate: 48_000)
        let measuredGain = impulseMagnitudeDB(samples: impulse, frequency: frequency, sampleRate: 48_000)
        #expect(abs(measuredGain + 6) < 0.001)
    }

    @Test
    func curveCompilerUsesIdentityAboveRouteCeilingRegardlessOfPointOrder() throws {
        let sortedPoints = [
            EQMagnitudePoint(frequency: 20, gainDB: 0),
            EQMagnitudePoint(frequency: 7_200, gainDB: 0),
            EQMagnitudePoint(frequency: 7_300, gainDB: 12),
        ]
        let sortedImpulse = try MinimumPhaseFIRCompiler.compile(
            points: sortedPoints,
            sampleRate: 16_000,
            maximumUsableFrequency: 7_200
        )
        let unsortedImpulse = try MinimumPhaseFIRCompiler.compile(
            points: [sortedPoints[2], sortedPoints[0], sortedPoints[1]],
            sampleRate: 16_000,
            maximumUsableFrequency: 7_200
        )

        #expect(sortedImpulse == unsortedImpulse)
        #expect(abs(sortedImpulse[0] - 1) < 0.000_01)
        #expect(sortedImpulse.dropFirst().allSatisfy { abs($0) < 0.000_01 })
    }

    @Test(arguments: [
        ("point at ceiling", 7_000.0, [EQMagnitudePoint(frequency: 7_125, gainDB: 12)], 7_125.0),
        ("last point below ceiling", 7_200.0, [], 8_000.0),
    ])
    func compiledImpulseKeepsCeilingGainAndReachesUnityAboveIt(
        _ scenario: String, ceiling: Double, extraPoints: [EQMagnitudePoint], unityFrequency: Double
    ) throws {
        let rate = 16_000.0
        let points =
            [
                EQMagnitudePoint(frequency: 20, gainDB: 0),
                EQMagnitudePoint(frequency: 7_000, gainDB: 6),
            ] + extraPoints
        let impulse = try MinimumPhaseFIRCompiler.compile(
            points: points, sampleRate: rate, maximumUsableFrequency: ceiling)
        #expect(abs(impulseMagnitudeDB(samples: impulse, frequency: ceiling, sampleRate: rate) - 6) < 0.05)
        #expect(abs(impulseMagnitudeDB(samples: impulse, frequency: unityFrequency, sampleRate: rate)) < 0.05)
    }

    @Test
    func routeAdjustmentPreservesInterpolatedCeilingAndZerosLaterPoints() {
        let points = [
            EQMagnitudePoint(frequency: 20, gainDB: 0),
            EQMagnitudePoint(frequency: 7_000, gainDB: 6),
            EQMagnitudePoint(frequency: 7_300, gainDB: 12),
            EQMagnitudePoint(frequency: 8_000, gainDB: 9),
            EQMagnitudePoint(frequency: 9_000, gainDB: -3),
        ]
        let expectedCeilingGain = MinimumPhaseFIRCompiler.interpolatedGainDB(
            frequency: 7_200,
            points: points
        )

        let adjusted = MinimumPhaseFIRCompiler.routeAdjustedPoints(
            points,
            maximumUsableFrequency: 7_200,
            nyquistFrequency: 8_000
        )

        #expect(adjusted.map(\.frequency) == [20, 7_000, 7_200, 7_300, 8_000])
        #expect(abs(adjusted[2].gainDB - expectedCeilingGain) < 0.000_000_001)
        #expect(adjusted[3].gainDB == 0)
        #expect(adjusted[4].gainDB == 0)
    }

    @Test
    func curveEndpointsClampToFirstAndLastGain() {
        let points = [
            EQMagnitudePoint(frequency: 20, gainDB: 6),
            EQMagnitudePoint(frequency: 1_000, gainDB: -3),
            EQMagnitudePoint(frequency: 20_000, gainDB: 2),
        ]

        #expect(MinimumPhaseFIRCompiler.interpolatedGainDB(frequency: 0, points: points) == 6)
        #expect(MinimumPhaseFIRCompiler.interpolatedGainDB(frequency: 24_000, points: points) == 2)
    }

    @Test
    func duplicateCurveFrequencyIsRejected() {
        #expect(throws: MinimumPhaseFIRCompilerError.duplicateFrequency(1_000)) {
            _ = try MinimumPhaseFIRCompiler.compile(
                points: [
                    EQMagnitudePoint(frequency: 1_000, gainDB: 1),
                    EQMagnitudePoint(frequency: 1_000, gainDB: 2),
                ],
                sampleRate: 48_000
            )
        }
    }

    @Test
    func curveCompilationChecksCancellationWithinSynthesisLoop() {
        expectCancelled(after: 10) { check in
            _ = try MinimumPhaseFIRCompiler.compile(
                points: [EQMagnitudePoint(frequency: 20, gainDB: 0), EQMagnitudePoint(frequency: 20_000, gainDB: 6)],
                sampleRate: 48_000, maximumUsableFrequency: 20_000, cancellationCheck: check)
        }
    }

    @Test
    func certifiedPeakAnalysisChecksCancellationWithinInputLoop() {
        expectCancelled(after: 10) { check in
            _ = try MinimumPhaseFIRCompiler.certifiedPeakMagnitudeDB(
                impulseResponse: [Float](
                    repeating: 1 / Float(MinimumPhaseFIRCompiler.tapCount), count: MinimumPhaseFIRCompiler.tapCount),
                cancellationCheck: check)
        }
    }

    @Test
    func packedRealPeakIncludesDCAndNyquist() throws {
        let samples: [Float] = (0..<257).map { $0.isMultiple(of: 7) ? -0.5 : 1 }
        let shifted = samples.enumerated().map { $0.offset.isMultiple(of: 2) ? $0.element : -$0.element }
        let dc = try MinimumPhaseFIRCompiler.certifiedPeakMagnitudeDB(impulseResponse: samples, cancellationCheck: {})
        let nyquist = try MinimumPhaseFIRCompiler.certifiedPeakMagnitudeDB(
            impulseResponse: shifted, cancellationCheck: {})

        let endpointGain = 20 * log10(Double(samples.reduce(0, +)))
        #expect(dc >= endpointGain)
        #expect(dc < endpointGain + 0.2)
        #expect(abs(dc - nyquist) < 1e-10)
    }

    private func expectCancelled(
        after limit: Int,
        sourceLocation: SourceLocation = #_sourceLocation,
        _ operation: (@Sendable () throws -> Void) throws -> Void
    ) {
        let checkCount = Mutex(0)
        #expect(throws: FIRAnalysisCancellation.requested, sourceLocation: sourceLocation) {
            try operation {
                let count = checkCount.withLock {
                    $0 += 1
                    return $0
                }
                if count == limit { throw FIRAnalysisCancellation.requested }
            }
        }
        #expect(checkCount.withLock { $0 } == limit, sourceLocation: sourceLocation)
    }

    @Test
    func hybridConvolverPreservesHeadTailSeams() throws {
        let seamTaps = [510, 511, 512, 513, 514, 767, 768, 769, 1_023, 1_024]
        var impulse = [Float](repeating: 0, count: 1_025)
        for (offset, tap) in seamTaps.enumerated() {
            impulse[tap] = Float(offset + 1) / 10
        }

        let output = try render(
            input: [1] + [Float](repeating: 0, count: 1_536),
            impulse: impulse,
            chunkSizes: [1, 31, 480, 7, 64, 13, 256]
        )

        for index in output.indices {
            let expected = index < impulse.count ? impulse[index] : 0
            #expect(abs(output[index] - expected) < 0.000_02)
        }
    }

    @Test
    func hybridConvolverMatchesDirectConvolutionAcrossPathologicalChunks() throws {
        var generator = DeterministicGenerator(state: 0xC0FFEE)
        let impulse = (0..<1_281).map { index in
            generator.nextFloat() * exp(-Float(index) / 220) * 0.03
        }
        let input = (0..<4_321).map { _ in generator.nextFloat() * 0.5 }
        let expected = directConvolution(input: input, impulse: impulse)
        let actual = try render(
            input: input,
            impulse: impulse,
            chunkSizes: [1, 31, 480, 7, 64, 13, 256]
        )

        #expect(actual.count == expected.count)
        for index in actual.indices {
            #expect(abs(actual[index] - expected[index]) < 0.000_05)
        }
    }

    @Test
    func importedImpulseResponseRendersSuppliedSamplesWithoutPhaseReconstruction() throws {
        let impulse: [Float] = [0, 0.25, -0.5, 0.125]
        let profile = impulseProfile("Imported IR", sampleRate: 48_000, samples: impulse)
        var processor = EQProcessor(
            renderConfiguration: try EQRenderConfiguration.prepare(
                profile: profile,
                sampleRate: 48_000,
                channelCount: 1
            ))
        var samples: [Float] = [1] + [Float](repeating: 0, count: 7)

        processor.processInterleaved(&samples, channelCount: 1)

        for index in samples.indices {
            #expect(abs(samples[index] - (index < impulse.count ? impulse[index] : 0)) < 0.000_01)
        }
    }

    @Test(arguments: [
        (0, 1, 0), (1, 1, 0), (511, 511, 0), (512, 512, 0),
        (513, 512, 1), (768, 512, 1), (769, 512, 2), (3_000, 512, 10), (16_384, 512, 62),
    ])
    func preparedKernelOmitsOnlyTrailingZeros(taps: Int, directCount: Int, tailPartitions: Int) throws {
        var impulse = [Float](repeating: 0, count: PreparedConvolutionKernel.tapCount)
        if taps > 0 { impulse[taps - 1] = .leastNormalMagnitude }
        let kernel = try PreparedConvolutionKernel(impulseResponse: impulse)
        #expect(kernel.directCoefficientsReversed.count == directCount)
        #expect(kernel.tailPartitionCount == tailPartitions)
        #expect(kernel.tailSpectrumReal.count == tailPartitions * PreparedConvolutionKernel.packedBinCount)
        #expect(kernel.tailSpectrumImaginary.count == kernel.tailSpectrumReal.count)
    }

    @Test
    func directOnlyKernelRepairsInvalidInputWithoutSchedulingTailWork() throws {
        let kernel = try PreparedConvolutionKernel(impulseResponse: [0, 0.5])
        var convolver = RealtimeHybridConvolver(kernel: kernel)
        var samples = [Float](repeating: 0, count: 1_025)
        samples[510] = .nan
        samples[511] = 0.5
        let diagnostics = samples.withUnsafeMutableBufferPointer {
            convolver.processInterleavedChannel(
                $0, frameCount: $0.count, channel: 0, channelCount: 1, preampLinearGain: 1)
        }
        #expect(diagnostics.nonFiniteSamples == 1)
        #expect(diagnostics.workTiming.tailCompletionObservations == 0)
        #expect(diagnostics.workTiming.tailScheduledWorkHostTicks == 0)
        #expect(samples[512] == 0.25)
        #expect(samples.enumerated().allSatisfy { $0 == 512 || $1 == 0 })
    }

    @Test
    func importedImpulseResponseRejectsMismatchedRenderRate() {
        let profile = impulseProfile("48 kHz IR", sampleRate: 48_000, samples: [1])

        #expect(
            throws: HybridConvolverError.sampleRateMismatch(
                source: 48_000,
                destination: 96_000
            )
        ) {
            _ = try EQRenderConfiguration.prepare(
                profile: profile,
                sampleRate: 96_000,
                channelCount: 1
            )
        }
    }

    @Test
    func sharedPreparedKernelKeepsChannelAndProcessorHistoryIndependent() throws {
        var impulse = [Float](repeating: 0, count: PreparedConvolutionKernel.tapCount)
        for tap in [0, 511, 512, 767, 768, impulse.count - 1] {
            impulse[tap] = 0.125
        }
        let profile = impulseProfile("Shared kernel", sampleRate: 48_000, samples: impulse)
        let prepared = try EQRenderConfiguration.prepare(profile: profile, sampleRate: 48_000, channelCount: 2)
        var active = EQProcessor(renderConfiguration: prepared)
        var independent = EQProcessor(renderConfiguration: prepared)
        var activeOutput = [Float](repeating: 0, count: (impulse.count + 513) * 2)
        activeOutput[0] = 1
        var independentOutput = [Float](repeating: 0, count: activeOutput.count)
        let chunks = [1, 7, 63, 256, 257, 480]
        var frame = 0
        var chunkIndex = 0
        while frame < activeOutput.count / 2 {
            let count = min(chunks[chunkIndex % chunks.count], activeOutput.count / 2 - frame)
            activeOutput.withUnsafeMutableBufferPointer {
                _ = active.processInterleavedWithDiagnostics(
                    UnsafeMutableBufferPointer(rebasing: $0[(frame * 2)..<((frame + count) * 2)]),
                    frameCount: count, channelCount: 2
                )
            }
            independentOutput.withUnsafeMutableBufferPointer {
                _ = independent.processInterleavedWithDiagnostics(
                    UnsafeMutableBufferPointer(rebasing: $0[(frame * 2)..<((frame + count) * 2)]),
                    frameCount: count, channelCount: 2
                )
            }
            frame += count
            chunkIndex += 1
        }
        let maximumError = (0..<(activeOutput.count / 2)).map { frame in
            abs(activeOutput[frame * 2] - (frame < impulse.count ? impulse[frame] : 0))
        }.max()!
        #expect(maximumError < 0.000_01)
        #expect(stride(from: 1, to: activeOutput.count, by: 2).allSatisfy { activeOutput[$0] == 0 })
        #expect(independentOutput.allSatisfy { $0 == 0 })

        active.applyPreparedConfiguration(prepared)
        var silence = [Float](repeating: 0, count: activeOutput.count)
        active.processInterleaved(&silence, channelCount: 2)
        #expect(silence.allSatisfy { $0 == 0 })
    }

    @Test
    func resetClearsAllScratchAndScheduledTailState() throws {
        var impulse = [Float](repeating: 0, count: PreparedConvolutionKernel.tapCount)
        for tap in [0, 511, 512, 767, 768, impulse.count - 1] {
            impulse[tap] = 0.125
        }
        let kernel = try PreparedConvolutionKernel(impulseResponse: impulse)
        var convolver = RealtimeHybridConvolver(kernel: kernel)
        for frame in 0..<(impulse.count * 2 + 123) {
            _ = convolver.processSample(Float(sin(Double(frame) * 0.1)) * 0.25)
        }
        convolver.reset()
        var maximumError: Float = 0
        for frame in 0..<(impulse.count + 513) {
            let output = convolver.processSample(frame == 0 ? 1 : 0)
            maximumError = max(maximumError, abs(output.sample - (frame < impulse.count ? impulse[frame] : 0)))
        }
        #expect(maximumError < 0.000_01)
    }

    private func render(
        input: [Float],
        impulse: [Float],
        chunkSizes: [Int]
    ) throws -> [Float] {
        let kernel = try PreparedConvolutionKernel(impulseResponse: impulse)
        var convolver = RealtimeHybridConvolver(kernel: kernel)
        var output = input
        var timing = EQRenderWorkTiming()
        var frame = 0
        var chunkIndex = 0
        while frame < input.count {
            let chunk = min(chunkSizes[chunkIndex % chunkSizes.count], input.count - frame)
            output.withUnsafeMutableBufferPointer { storage in
                let samples = UnsafeMutableBufferPointer(
                    start: storage.baseAddress! + frame,
                    count: chunk
                )
                let diagnostics = convolver.processInterleavedChannel(
                    samples,
                    frameCount: chunk,
                    channel: 0,
                    channelCount: 1,
                    preampLinearGain: 1
                )
                timing.merge(diagnostics.workTiming)
            }
            frame += chunk
            chunkIndex += 1
        }
        #expect(timing.tailDeadlineMisses == 0)
        return output
    }

    private func directConvolution(
        input: [Float],
        impulse: [Float]
    ) -> [Float] {
        var output = [Float](repeating: 0, count: input.count)
        for frame in input.indices {
            var value: Float = 0
            let lastTap = min(frame, impulse.count - 1)
            for tap in 0...lastTap {
                value += impulse[tap] * input[frame - tap]
            }
            output[frame] = value
        }
        return output
    }

    @Test
    func bypassedConvolutionProfilePreparesWithoutBuildingConvolvers() throws {
        var profile = EQProfile.flatConvolution
        profile.isBypassed = true

        let configuration = try EQRenderConfiguration.prepare(
            profile: profile,
            sampleRate: 48_000,
            channelCount: 2
        )

        #expect(configuration.isNumericallySafe)
        #expect(configuration.convolutionKernels.isEmpty)
    }

}

private enum FIRAnalysisCancellation: Error {
    case requested
}

private struct DeterministicGenerator {
    var state: UInt64

    mutating func nextFloat() -> Float {
        state = state &* 6_364_136_223_846_793_005 &+ 1
        let normalized = Float((state >> 40) & 0xFFFFFF) / Float(0xFFFFFF)
        return normalized * 2 - 1
    }
}

func impulseProfile(_ name: String, sampleRate: Double, samples: [Float]) -> EQProfile {
    EQProfile(
        name: name, mode: .convolution, filters: [],
        convolution: .impulseResponse(ImpulseResponseSource(sampleRate: sampleRate, samples: samples))
    )
}

func impulseMagnitudeDB(
    samples: [Float],
    frequency: Double,
    sampleRate: Double
) -> Double {
    let omega = 2 * Double.pi * frequency / sampleRate
    var real = 0.0
    var imaginary = 0.0
    for (index, sample) in samples.enumerated() {
        let phase = -omega * Double(index)
        real += Double(sample) * cos(phase)
        imaginary += Double(sample) * sin(phase)
    }
    return 20 * log10(max(hypot(real, imaginary), .leastNonzeroMagnitude))
}
