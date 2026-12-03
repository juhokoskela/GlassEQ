@testable import GlassEQCore
import Foundation
import Testing

@Suite
struct EQCoreTests {
    @Test
    func peakFilterBoostsNearCenterFrequency() {
        let filter = EQFilter(kind: .peak, frequency: 1_000, gainDB: 6, q: 1)
        let coefficients = BiquadCoefficients.make(filter: filter, sampleRate: 48_000)

        let magnitude = FrequencyResponse.magnitudeDB(
            for: coefficients,
            frequency: 1_000,
            sampleRate: 48_000
        )

        #expect(magnitude > 5.8)
        #expect(magnitude < 6.2)
    }

    @Test
    func frequencyResponsePointsMatchCoefficientMagnitudeSum() {
        let filters = [
            EQFilter(kind: .peak, frequency: 1_000, gainDB: 6, q: 1),
            EQFilter(kind: .highShelf, frequency: 8_000, gainDB: -3, q: 0.7),
        ]
        let points = FrequencyResponse.points(for: filters, preampDB: -2, sampleRate: 48_000, count: 5)
        let coefficients = filters.map { BiquadCoefficients.make(filter: $0, sampleRate: 48_000) }

        for point in points {
            let expected = coefficients.reduce(-2.0) { magnitude, coefficients in
                magnitude
                    + FrequencyResponse.magnitudeDB(
                        for: coefficients,
                        frequency: point.frequency,
                        sampleRate: 48_000
                    )
            }
            #expect(abs(point.magnitudeDB - expected) < 0.000_000_001)
        }
    }

    @Test
    func disabledFiltersDoNotAffectFrequencyResponse() {
        let disabled = EQFilter(
            kind: .peak,
            frequency: 1_000,
            gainDB: 18,
            q: 1,
            isEnabled: false
        )

        let points = FrequencyResponse.points(for: [disabled], preampDB: -3, sampleRate: 48_000, count: 8)

        #expect(points.allSatisfy { abs($0.magnitudeDB + 3) < 0.000_000_001 })
        #expect(
            abs(FrequencyResponse.peakMagnitudeDB(for: [disabled], preampDB: -3, sampleRate: 48_000) + 3)
                < 0.000_000_001)
    }

    @Test
    func frequencyResponseNonThrowingOverloadsCompileAndPreserveFailureSentinel() {
        let filter = EQFilter(kind: .peak, frequency: 1_000, gainDB: 6, q: 1)
        let filterPeak = FrequencyResponse.peakMagnitudeDB(for: [filter], preampDB: -1, sampleRate: 48_000)
        #expect(filterPeak > 4.9 && filterPeak < 5.1)

        let validCurve = EQConvolutionSource.magnitudeCurve(
            MagnitudeCurveSource(points: [
                EQMagnitudePoint(frequency: 20, gainDB: 0),
                EQMagnitudePoint(frequency: 20_000, gainDB: 3),
            ]))
        let curvePoints = FrequencyResponse.points(for: validCurve, preampDB: 0, sampleRate: 48_000, count: 4)
        #expect(curvePoints.count == 4)
        let curvePeak = FrequencyResponse.peakMagnitudeDB(for: validCurve, preampDB: 0, sampleRate: 48_000)
        #expect(curvePeak.isFinite && curvePeak > 2.9)

        let invalidCurve = EQConvolutionSource.magnitudeCurve(
            MagnitudeCurveSource(points: [
                EQMagnitudePoint(frequency: 20, gainDB: 0)
            ]))
        #expect(FrequencyResponse.peakMagnitudeDB(for: invalidCurve, preampDB: 0, sampleRate: 48_000).isInfinite)
    }

    @Test
    func routeFrequencyPolicyKeepsFiltersInsideNyquistGuardBand() {
        #expect(EQRouteFrequencyPolicy.maximumUsableFrequency(sampleRate: 48_000) == 20_000)
        #expect(EQRouteFrequencyPolicy.maximumUsableFrequency(sampleRate: 44_100) == 19_845)
        #expect(EQRouteFrequencyPolicy.maximumUsableFrequency(sampleRate: 16_000) == 7_200)
    }

    @Test
    func outOfBandFilterRendersAsIdentityWithoutChangingProfileFrequency() {
        let filter = EQFilter(kind: .peak, frequency: 20_000, gainDB: 12, q: 8)

        let lowRateCoefficients = BiquadCoefficients.make(filter: filter, sampleRate: 44_100)
        let fullRateCoefficients = BiquadCoefficients.make(filter: filter, sampleRate: 48_000)

        #expect(lowRateCoefficients == .identity)
        #expect(fullRateCoefficients != .identity)
        #expect(filter.frequency == 20_000)
    }

    @Test
    func outputRouteCeilingDisablesFilterWithoutChangingDSPRateOrFilterCount() {
        let profile = EQProfile(
            name: "Low-rate route",
            mode: .parametric,
            filters: [EQFilter(kind: .highShelf, frequency: 8_000, gainDB: 12, q: 0.7)]
        )
        let fullRate = EQRenderConfiguration(
            profile: profile,
            sampleRate: 48_000,
            channelCount: 2
        )
        let lowRateRoute = EQRenderConfiguration(
            profile: profile,
            sampleRate: 48_000,
            channelCount: 2,
            maximumUsableFrequency: 7_200
        )

        #expect(fullRate.configuration.coefficients[0] != .identity)
        #expect(lowRateRoute.configuration.sampleRate == 48_000)
        #expect(lowRateRoute.configuration.maximumUsableFrequency == 7_200)
        #expect(lowRateRoute.configuration.coefficients == [.identity])
        #expect(lowRateRoute.configuration.coefficients.count == fullRate.configuration.coefficients.count)
    }

    @Test
    func frequencyResponseStopsAtRouteCeilingAndIgnoresOutOfBandFilters() {
        let filter = EQFilter(kind: .highShelf, frequency: 8_000, gainDB: 12, q: 0.7)

        let points = FrequencyResponse.points(
            for: [filter],
            preampDB: -3,
            sampleRate: 16_000,
            count: 8
        )

        #expect(abs((points.last?.frequency ?? 0) - 7_200) < 0.000_000_001)
        #expect(points.allSatisfy { abs($0.magnitudeDB + 3) < 0.000_000_001 })
    }

    @Test
    func inactiveFilterCountUsesCurrentChannelModeAndIgnoresDisabledFilters() {
        let linkedProfile = EQProfile(
            name: "Linked",
            mode: .parametric,
            filters: [
                EQFilter(kind: .peak, frequency: 6_000, gainDB: 3),
                EQFilter(kind: .peak, frequency: 8_000, gainDB: 3),
                EQFilter(kind: .peak, frequency: 20_000, gainDB: 3, isEnabled: false),
            ]
        )
        let stereoProfile = EQProfile(
            name: "Stereo",
            mode: .parametric,
            channelMode: .stereo,
            filters: [],
            leftFilters: [EQFilter(kind: .peak, frequency: 8_000, gainDB: 3)],
            rightFilters: [EQFilter(kind: .peak, frequency: 20_000, gainDB: 3)]
        )

        #expect(
            EQRouteFrequencyPolicy.inactiveEnabledFilterCount(
                profile: linkedProfile,
                sampleRate: 16_000
            ) == 1)
        #expect(
            EQRouteFrequencyPolicy.inactiveEnabledFilterCount(
                profile: stereoProfile,
                sampleRate: 16_000
            ) == 2)
    }

    @Test
    func recommendedPreampUsesLouderStereoChannel() throws {
        let profile = EQProfile(
            name: "Stereo Headroom",
            mode: .parametric,
            channelMode: .stereo,
            preampDB: 0,
            filters: [],
            leftFilters: [EQFilter(kind: .peak, frequency: 1_000, gainDB: 12, q: 1)],
            rightFilters: [EQFilter(kind: .peak, frequency: 1_000, gainDB: -6, q: 1)]
        )

        let recommended = try testRecommendedPreampDB(profile: profile, sampleRate: 48_000)

        #expect(recommended < -11.5)
        #expect(recommended > -13.0)
    }

    @Test
    func recommendedPreampPreservesSafeStereoBalance() throws {
        let profile = EQProfile(
            name: "Stereo Cut",
            mode: .parametric,
            channelMode: .stereo,
            preampDB: 0,
            filters: [],
            leftPreampDB: -3,
            leftFilters: [EQFilter(kind: .peak, frequency: 1_000, gainDB: -6, q: 1)],
            rightPreampDB: -9,
            rightFilters: [EQFilter(kind: .peak, frequency: 1_000, gainDB: -3, q: 1)]
        )

        let recommended = try testRecommendedPreampDB(profile: profile, sampleRate: 48_000)

        #expect(recommended == -3)
    }

    @Test
    func recommendedPreampUsesUniformStereoAttenuation() throws {
        let profile = EQProfile(
            name: "Stereo balance",
            mode: .parametric,
            channelMode: .stereo,
            preampDB: 0,
            filters: [],
            leftPreampDB: 0,
            leftFilters: [],
            rightPreampDB: -20,
            rightFilters: [EQFilter(kind: .peak, frequency: 1_000, gainDB: 30, q: 1)]
        )

        let recommended = try testRecommendedPreampDB(
            profile: profile,
            sampleRate: 48_000
        )

        #expect(recommended < -10.49)
        #expect(recommended > -10.6)
    }

    @Test
    func recommendedPreampIsAnAbsoluteTargetAtNonzeroPreamp() throws {
        let profile = EQProfile(
            name: "Absolute headroom",
            mode: .parametric,
            preampDB: -6,
            filters: [EQFilter(kind: .peak, frequency: 1_000, gainDB: 12, q: 1)]
        )

        let recommended = try testRecommendedPreampDB(
            profile: profile,
            sampleRate: 48_000
        )

        #expect(recommended < -12.49)
        #expect(recommended > -12.6)
    }

    @Test(arguments: [
        (FilterKind.peak, 10.0, 100.0),
        (.peak, 19_641.5878, 100),
        (.highShelf, 18_000, 0.707),
    ])
    func recommendedPreampBoundsNarrowPeaksAndHighShelfAboveGraphCeiling(kind: FilterKind, frequency: Double, q: Double)
        throws
    {
        let filter = EQFilter(kind: kind, frequency: frequency, gainDB: 12, q: q)
        let peak = FrequencyResponse.peakMagnitudeDB(for: [filter], preampDB: 0, sampleRate: 48_000)
        let profile = EQProfile(name: "Headroom", mode: .parametric, filters: [filter])
        let recommended = try testRecommendedPreampDB(profile: profile, sampleRate: 48_000)

        #expect(peak > 11.9)
        #expect(peak < 12.1)
        #expect(peak + recommended <= -0.49)
    }

    @Test
    func separatedBoostsDoNotProduceSummedHeadroomRecommendation() {
        let filters = [80.0, 180, 400, 900, 2_000, 4_500, 10_000, 18_000].map {
            EQFilter(kind: .peak, frequency: $0, gainDB: 6, q: 20)
        }

        let peak = FrequencyResponse.peakMagnitudeDB(
            for: filters,
            preampDB: 0,
            sampleRate: 48_000
        )

        #expect(peak > 5.9)
        #expect(peak < 8)
    }

    @Test
    func renderConfigurationRejectsAUnitCirclePole() {
        let filter = EQFilter(kind: .peak, frequency: 1, gainDB: -12, q: .greatestFiniteMagnitude)
        let profile = EQProfile(name: "Marginal pole", mode: .parametric, filters: [filter])

        #expect(FrequencyResponse.peakMagnitudeDB(for: [filter], preampDB: 0, sampleRate: 48_000).isInfinite)
        #expect(throws: EQRenderConfigurationError.numericallyUnsafe) {
            _ = try EQRenderConfiguration.prepare(profile: profile, sampleRate: 48_000, channelCount: 1)
        }
    }

    @Test(arguments: [(96_000.0, 20.0, 10.0), (384_000.0, 32.0, 5.0)])
    func stereoBassFiltersRenderTheRequestedGain(sampleRate: Double, frequency: Double, q: Double) throws {
        let boost = EQFilter(kind: .peak, frequency: frequency, gainDB: 9, q: q)
        let cut = EQFilter(kind: .peak, frequency: frequency, gainDB: -9, q: q)
        let profile = EQProfile(
            name: "Stereo bass", mode: .parametric, channelMode: .stereo, filters: [],
            leftFilters: [boost], rightFilters: [cut])
        let configuration = try EQRenderConfiguration.prepare(profile: profile, sampleRate: sampleRate, channelCount: 2)
        var processor = EQProcessor(renderConfiguration: configuration)

        // Let the resonant impulse decay for twelve time constants before measuring its response.
        let frames = Int(sampleRate * 12 * q * pow(10, boost.gainDB / 40) / (.pi * frequency))
        var impulse = [Float](repeating: 0, count: 2 * frames)
        impulse[0] = 0.125
        impulse[1] = -0.25
        processor.processInterleaved(&impulse, channelCount: 2)

        for (channel, amplitude, requested) in [(0, 0.125, boost.gainDB), (1, -0.25, cut.gainDB)] {
            var real = 0.0
            var imaginary = 0.0
            for frame in 0..<frames {
                let phase = 2 * .pi * frequency * Double(frame) / sampleRate
                let sample = Double(impulse[2 * frame + channel]) / amplitude
                real += sample * cos(phase)
                imaginary -= sample * sin(phase)
            }
            #expect(abs(20 * log10(hypot(real, imaginary)) - requested) < 0.001)
        }
        let peak = FrequencyResponse.peakMagnitudeDB(for: [boost], preampDB: 0, sampleRate: sampleRate)
        #expect(abs(peak - boost.gainDB) < 0.01)
    }

    @Test
    func responseCurveAnalysisUsesCurvePeakAndLogFrequencyInterpolation() throws {
        var profile = EQProfile.flatConvolution
        profile.preampDB = -2
        profile.convolution = .magnitudeCurve(
            MagnitudeCurveSource(points: [
                EQMagnitudePoint(frequency: 20, gainDB: 0),
                EQMagnitudePoint(frequency: 200, gainDB: 8),
                EQMagnitudePoint(frequency: 20_000, gainDB: -3),
            ]))

        let recommended = try testRecommendedPreampDB(
            profile: profile,
            sampleRate: 48_000
        )
        let response = FrequencyResponse.points(
            for: profile.convolution,
            preampDB: profile.preampDB,
            sampleRate: 48_000,
            count: 3
        )

        #expect(recommended < -8.5)
        #expect(recommended > -8.8)
        #expect(abs(response[0].magnitudeDB + 2) < 0.000_001)
        #expect(response.count == 3)
    }

    @Test(arguments: [(ImpulseResponseSource.maximumFrameCount, 4_041), (1_000, 37)])
    func impulseResponseRecommendationBoundsNarrowInterProbePeak(frameCount: Int, frequencyBin: Int) throws {
        let sampleRate = 48_000.0
        let frequency = sampleRate * Double(frequencyBin) / Double(frameCount)
        let targetMagnitude = pow(10, 12.0 / 20)
        let coefficientScale = 2 * targetMagnitude / Double(frameCount)
        let samples = (0..<frameCount).map { index in
            Float(
                coefficientScale
                    * cos(
                        2 * Double.pi * Double(frequencyBin * index) / Double(frameCount)
                    ))
        }
        let profile = impulseProfile("Narrow peak", sampleRate: sampleRate, samples: samples)

        let renderedPeak = impulseMagnitudeDB(
            samples: samples,
            frequency: frequency,
            sampleRate: sampleRate
        )
        let recommended = try testRecommendedPreampDB(
            profile: profile,
            sampleRate: sampleRate
        )

        #expect(samples.count == frameCount)
        #expect(abs(renderedPeak - 12) < 0.001)
        #expect(renderedPeak + recommended <= -0.49)
        #expect(recommended > -12.8)
        #expect(recommended < -12.5)
    }

    @Test(arguments: [(48_000.0, 16_384), (192_000.0, 16_373)])
    func impulseResponseGraphMatchesDirectMagnitudeWithDelayedTaps(sampleRate: Double, frameCount: Int) {
        var samples = [Float](repeating: 0, count: frameCount)
        samples[0] = 1
        samples[1] = 0.2
        samples[frameCount - 1] = -0.75
        let response = FrequencyResponse.points(
            for: .impulseResponse(
                ImpulseResponseSource(
                    sampleRate: sampleRate,
                    samples: samples
                )),
            preampDB: -3,
            sampleRate: sampleRate,
            count: 17
        )

        #expect(response.count == 17)
        for point in response {
            let expected =
                -3
                + impulseMagnitudeDB(
                    samples: samples,
                    frequency: point.frequency,
                    sampleRate: sampleRate
                )
            #expect(abs(point.magnitudeDB - expected) < 0.000_001)
        }
    }

    @Test
    func impulseResponseGraphPreservesNullsBetweenFFTGridPoints() {
        var samples = [Float](repeating: 0, count: 12_001)
        samples[0] = 1
        samples[12_000] = -1
        let response = FrequencyResponse.points(
            for: .impulseResponse(ImpulseResponseSource(sampleRate: 48_000, samples: samples)),
            preampDB: 0, sampleRate: 48_000, count: 2)

        // A 250 ms delay cancels both plot endpoints, 20 Hz and 20 kHz.
        for point in response {
            #expect(pow(10, point.magnitudeDB / 20) < 1e-10)
        }
    }

    @Test
    func responseCurveRecommendationBoundsCompiledUnsortedCurve() throws {
        let sampleRate = 16_000.0
        let routeCeiling = EQRouteFrequencyPolicy.maximumUsableFrequency(sampleRate: sampleRate)
        let frameCount = MinimumPhaseFIRCompiler.tapCount
        let frequencyBin = Int(routeCeiling * Double(frameCount) / sampleRate)
        let frequency = sampleRate * Double(frequencyBin) / Double(frameCount)
        var curve = MagnitudeCurveSource(points: [
            EQMagnitudePoint(frequency: 20, gainDB: 0),
            EQMagnitudePoint(frequency: 1_000, gainDB: 0),
            EQMagnitudePoint(frequency: 10_000, gainDB: 12),
        ])
        curve.points.swapAt(1, 2)
        let profile = EQProfile(
            name: "Unsorted curve",
            mode: .convolution,
            filters: [],
            convolution: .magnitudeCurve(curve)
        )
        let compiledPeak = try compiledGainDB(curve, at: frequency, sampleRate: sampleRate)
        let recommended = try testRecommendedPreampDB(
            profile: profile,
            sampleRate: sampleRate
        )
        let response = FrequencyResponse.points(
            for: profile.convolution,
            preampDB: profile.preampDB,
            sampleRate: sampleRate,
            count: 8
        )
        let displayedPeak = response.last?.magnitudeDB ?? -.infinity

        #expect(compiledPeak > 10.2)
        #expect(compiledPeak < 10.4)
        #expect(displayedPeak > 10.2)
        #expect(displayedPeak < 10.4)
        #expect(compiledPeak + recommended <= -0.49)
    }

    @Test
    func responseCurveRecommendationBoundsRouteCeilingTransition() throws {
        let sampleRate = 16_000.0
        let curve = MagnitudeCurveSource(points: [
            EQMagnitudePoint(frequency: 20, gainDB: 0),
            EQMagnitudePoint(frequency: 7_000, gainDB: 12),
            EQMagnitudePoint(frequency: 7_200, gainDB: 12),
            EQMagnitudePoint(frequency: 7_300, gainDB: 0),
        ])
        let profile = EQProfile(
            name: "Route boundary",
            mode: .convolution,
            filters: [],
            convolution: .magnitudeCurve(curve)
        )
        let compiledPeak = try compiledGainDB(curve, at: 7_197.8, sampleRate: sampleRate)
        let recommended = try testRecommendedPreampDB(
            profile: profile,
            sampleRate: sampleRate
        )

        #expect(compiledPeak > 11.9)
        #expect(compiledPeak < 12.1)
        #expect(compiledPeak + recommended <= -0.49)
    }

    @Test
    func convolutionRuntimeUsesIdentityAboveRouteCeiling() throws {
        let sampleRate = 16_000.0
        let profile = EQProfile(
            name: "Route-limited curve",
            mode: .convolution,
            filters: [],
            convolution: .magnitudeCurve(
                MagnitudeCurveSource(points: [
                    EQMagnitudePoint(frequency: 20, gainDB: 0),
                    EQMagnitudePoint(frequency: 7_200, gainDB: 0),
                    EQMagnitudePoint(frequency: 7_300, gainDB: 12),
                ]))
        )
        let renderConfiguration = try EQRenderConfiguration.prepare(
            profile: profile,
            sampleRate: sampleRate,
            channelCount: 1
        )
        var processor = EQProcessor(renderConfiguration: renderConfiguration)
        var impulse = [Float](repeating: 0, count: MinimumPhaseFIRCompiler.tapCount)
        impulse[0] = 1

        processor.processInterleaved(&impulse, channelCount: 1)

        #expect(renderConfiguration.configuration.maximumUsableFrequency == 7_200)
        #expect(
            abs(
                impulseMagnitudeDB(
                    samples: impulse,
                    frequency: 7_300,
                    sampleRate: sampleRate
                )) < 0.05)
    }

    @Test
    func routeCeilingDoesNotAlterImportedImpulseResponse() throws {
        let samples: [Float] = [0.5, -0.25, 0.125, -0.0625]
        let profile = impulseProfile("Imported impulse", sampleRate: 16_000, samples: samples)
        let renderConfiguration = try EQRenderConfiguration.prepare(
            profile: profile,
            sampleRate: 16_000,
            channelCount: 1,
            maximumUsableFrequency: 4_000
        )
        var processor = EQProcessor(renderConfiguration: renderConfiguration)
        var impulse = [Float](repeating: 0, count: 16)
        impulse[0] = 1

        processor.processInterleaved(&impulse, channelCount: 1)

        #expect(Array(impulse.prefix(samples.count)) == samples)
    }

    @Test
    func bypassLeavesSamplesUntouched() {
        var profile = EQProfile(
            name: "Bypass",
            mode: .parametric,
            filters: [EQFilter(kind: .peak, frequency: 1_000, gainDB: 12, q: 1)]
        )
        profile.isBypassed = true

        var processor = EQProcessor(
            configuration: EQConfiguration(profile: profile, sampleRate: 48_000, channelCount: 2))
        var samples: [Float] = [0.1, -0.2, 0.3, -0.4]

        processor.processInterleaved(&samples, channelCount: 2)

        #expect(samples == [0.1, -0.2, 0.3, -0.4])
    }

    @Test
    func processorPassesThroughOutOfRangeChannel() {
        let profile = EQProfile(
            name: "Gain",
            mode: .parametric,
            preampDB: 6,
            filters: []
        )
        var processor = EQProcessor(
            configuration: EQConfiguration(profile: profile, sampleRate: 48_000, channelCount: 2))

        let outOfRange = processor.processSampleWithDiagnostics(0.25, channel: 4)

        #expect(outOfRange.sample == 0.25)
        #expect(!outOfRange.saturated)
    }

    @Test
    func biquadStateFlushesDenormalsAndNonFiniteValues() {
        var denormalState = BiquadState()
        denormalState.z1 = 1.0e-30
        denormalState.z2 = -1.0e-30

        let denormalOutput = denormalState.process(0, coefficients: .identity)

        #expect(denormalOutput == 0)
        #expect(denormalState.z1 == 0)
        #expect(denormalState.z2 == 0)

        var nonFiniteState = BiquadState()
        nonFiniteState.z1 = .nan
        nonFiniteState.z2 = .infinity

        let nonFiniteOutput = nonFiniteState.process(0.25, coefficients: .identity)

        #expect(nonFiniteOutput == 0)
        #expect(nonFiniteState.z1 == 0)
        #expect(nonFiniteState.z2 == 0)
    }

    @Test
    func renderBiquadClearsSubthresholdAndNonFiniteFeedback() {
        let coefficients = BiquadCoefficients(b0: 1, b1: 0.5, b2: -0.5, a1: 0, a2: 0)
        let threshold: Float = 1e-20
        for input in [threshold / 2, .nan, .infinity] {
            var state = RenderBiquadState()
            let first = state.processWithDiagnostics(input, coefficients: coefficients)
            #expect(first.sample == 0)
            #expect(first.encounteredNonFinite == !input.isFinite)
            #expect(state.process(threshold, coefficients: coefficients) == threshold)
            #expect(state.process(threshold, coefficients: coefficients) == threshold)
        }
    }

    @Test
    func neutralBandsPreserveTheInputFlushAndLeavePassFiltersActive() throws {
        let neutral = [FilterKind.peak, .lowShelf, .highShelf].map {
            EQFilter(kind: $0, frequency: 1, gainDB: 0, q: 100)
        }
        let profile = EQProfile(name: "Neutral", mode: .parametric, filters: neutral)
        let prepared = try EQRenderConfiguration.prepare(profile: profile, sampleRate: 48_000, channelCount: 1)
        #expect(prepared.configuration.coefficients == Array(repeating: .identity, count: neutral.count))
        for kind in [FilterKind.lowPass, .highPass] {
            #expect(
                BiquadCoefficients.make(filter: EQFilter(kind: kind, frequency: 1_000), sampleRate: 48_000) != .identity
            )
        }

        let threshold: Float = 1e-20
        let input: [Float] = [
            0, threshold.nextDown, -threshold.nextDown, threshold, -threshold, 0.25,
            .greatestFiniteMagnitude, -.greatestFiniteMagnitude, .infinity, -.infinity, .nan,
        ]
        var processor = EQProcessor(renderConfiguration: prepared)
        var samples = input
        let diagnostics = samples.withUnsafeMutableBufferPointer {
            processor.processInterleavedLinearlyWithDiagnostics($0, frameCount: $0.count, channelCount: 1)
        }
        #expect(
            samples == [
                0, 0, 0, threshold, -threshold, 0.25, .greatestFiniteMagnitude, -.greatestFiniteMagnitude, 0, 0, 0,
            ])
        #expect(diagnostics.nonFiniteSamples == 3)
    }

    @Test
    func biquadRecoversOnTheNextFrameAfterAnOutputOverflowsFloat() {
        let boost = EQFilter(kind: .peak, frequency: 100, gainDB: 12, q: 5)
        let profile = EQProfile(name: "Gain", mode: .parametric, filters: [boost])
        let input: [Float] = [.greatestFiniteMagnitude, 0, 0, 0, 0, 0.125, -0.25, 0]
        var expected = input
        expected[0] = 0
        var reference = monoProcessor(profile, sampleRate: 48_000)
        reference.processInterleaved(&expected, channelCount: 1)

        var samples = input
        var linear = monoProcessor(profile, sampleRate: 48_000)
        let result = samples.withUnsafeMutableBufferPointer {
            linear.processInterleavedLinearlyWithDiagnostics($0, frameCount: $0.count, channelCount: 1)
        }
        #expect(result.nonFiniteSamples == 1)
        #expect(samples == expected)

        samples = input
        var protected = monoProcessor(profile, sampleRate: 48_000)
        protected.processInterleaved(&samples, channelCount: 1)
        #expect(samples == expected)
    }

    @Test
    func enablingAndDisablingANeutralBandKeepsOtherFilterHistory() throws {
        let lowPass = EQFilter(kind: .lowPass, frequency: 1_000)
        let band = EQFilter(kind: .peak, frequency: 3_000, gainDB: 6)
        var profile = EQProfile(name: "Edited", mode: .parametric, filters: [lowPass, band])
        profile.filters[1].gainDB = 0
        var processor = monoProcessor(profile, sampleRate: 48_000)
        var reference = monoProcessor(
            EQProfile(name: "Low pass", mode: .parametric, filters: [lowPass]), sampleRate: 48_000)
        var newBand = monoProcessor(EQProfile(name: "Band", mode: .parametric, filters: [band]), sampleRate: 48_000)

        #expect(processor.processSample(0.5, channel: 0) == reference.processSample(0.5, channel: 0))
        for gain in [band.gainDB, 0] {
            profile.filters[1].gainDB = gain
            processor.applyPreparedConfiguration(
                try EQRenderConfiguration.prepare(profile: profile, sampleRate: 48_000, channelCount: 1))
            for _ in 0..<8 {
                let tail = reference.processSample(0, channel: 0)
                let expected = gain == 0 ? tail : newBand.processSample(tail, channel: 0)
                #expect(processor.processSample(0, channel: 0) == expected)
            }
        }
    }

    @Test
    func graphicProfilesHaveExpectedBandCounts() {
        #expect(EQProfile.flatGraphic10.filters.count == 10)
        #expect(EQProfile.flatGraphic31.filters.count == 31)
        #expect(EQProfile.flatGraphic31.leftFilters.count == 31)
        #expect(EQProfile.flatGraphic31.rightFilters.count == 31)
    }

    @Test
    func stereoProfileProcessesLeftAndRightIndependently() {
        let leftFilter = EQFilter(kind: .peak, frequency: 1_000, gainDB: 12, q: 1)
        let rightFilter = EQFilter(kind: .peak, frequency: 1_000, gainDB: -12, q: 1)
        let profile = EQProfile(
            name: "Stereo",
            mode: .parametric,
            channelMode: .stereo,
            preampDB: 0,
            filters: [],
            leftFilters: [leftFilter],
            rightFilters: [rightFilter]
        )

        var processor = EQProcessor(
            configuration: EQConfiguration(profile: profile, sampleRate: 48_000, channelCount: 2))
        var samples = Array(repeating: Float(0), count: 2 * 256)
        for index in stride(from: 0, to: samples.count, by: 2) {
            samples[index] = 0.2
            samples[index + 1] = 0.2
        }

        processor.processInterleaved(&samples, channelCount: 2)

        let leftPeak = stride(from: 0, to: samples.count, by: 2).map { samples[$0] }.max() ?? 0
        let rightPeak = stride(from: 1, to: samples.count, by: 2).map { samples[$0] }.max() ?? 0
        #expect(leftPeak > rightPeak)
    }

    @Test
    func renderBankMatchesScalarReferenceForComplexStereoBlock() {
        let profile = EQProfile(
            name: "Complex Stereo",
            mode: .parametric,
            channelMode: .stereo,
            preampDB: -3,
            filters: [],
            leftPreampDB: -3,
            leftFilters: [
                EQFilter(kind: .peak, frequency: 55, gainDB: 4.5, q: 4),
                EQFilter(kind: .lowShelf, frequency: 110, gainDB: 2.5, q: 0.8),
                EQFilter(kind: .highShelf, frequency: 9_000, gainDB: -3.5, q: 0.7),
                EQFilter(kind: .highPass, frequency: 24, gainDB: 0, q: 0.707),
            ],
            rightPreampDB: -4,
            rightFilters: [
                EQFilter(kind: .peak, frequency: 1_250, gainDB: -5, q: 7),
                EQFilter(kind: .lowPass, frequency: 18_000, gainDB: 0, q: 0.707),
                EQFilter(kind: .highShelf, frequency: 12_000, gainDB: 2, q: 0.9),
                EQFilter(kind: .peak, frequency: 72, gainDB: 3, q: 5),
            ]
        )
        expectRuntimeMatchesLegacy(
            profile: profile, samples: makeStereoTestBlock(frameCount: 1_024, sampleRate: 48_000),
            sampleRate: 48_000, tolerance: 0.000_5)
    }

    @Test
    func renderBankMatchesScalarReferenceForImpulse() {
        let profile = EQProfile(
            name: "Graphic", mode: .graphic31, preampDB: -6,
            filters: EQProfile.flatGraphic31.filters.enumerated().map { index, filter in
                var filter = filter
                filter.gainDB = Double((index % 7) - 3)
                return filter
            })
        var samples = [Float](repeating: 0, count: 2 * 512)
        samples[0] = 0.8
        samples[1] = -0.4
        expectRuntimeMatchesLegacy(profile: profile, samples: samples, sampleRate: 48_000, tolerance: 0.000_05)
    }

    private func expectRuntimeMatchesLegacy(
        profile: EQProfile, samples: [Float], sampleRate: Double, tolerance: Float,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        var runtimeSamples = samples
        var legacySamples = samples
        var processor = EQProcessor(
            configuration: EQConfiguration(profile: profile, sampleRate: sampleRate, channelCount: 2))
        processor.processInterleaved(&runtimeSamples, channelCount: 2)
        legacyProcessInterleaved(&legacySamples, profile: profile, sampleRate: sampleRate, channelCount: 2)
        let maxDelta = zip(runtimeSamples, legacySamples).map { abs($0 - $1) }.max() ?? 0
        #expect(maxDelta < tolerance, sourceLocation: sourceLocation)
    }

    @Test
    func interleavedDiagnosticsReportSaturation() {
        let profile = EQProfile(name: "Hot", mode: .parametric, preampDB: 24, filters: [])
        var processor = EQProcessor(
            configuration: EQConfiguration(profile: profile, sampleRate: 48_000, channelCount: 2))
        var samples: [Float] = [0.5, -0.5, 0.25, -0.25]

        let saturated = samples.withUnsafeMutableBufferPointer {
            processor.processInterleavedWithDiagnostics($0, frameCount: 2, channelCount: 2)
        }

        #expect(saturated == 4)
        #expect(samples.allSatisfy { $0.isFinite })
        #expect(samples.allSatisfy { abs($0) <= 1 })
    }

    @Test(arguments: [false, true])
    func biquadChunksMatchSingleFramesDuringPlaybackAndEdits(editing: Bool) {
        let profile = EQProfile(
            name: "Stereo", mode: .parametric, channelMode: .stereo, filters: [],
            leftFilters: [.init(kind: .peak, frequency: 800, gainDB: 4), .init(kind: .lowPass, frequency: 5_000)],
            rightFilters: [.init(kind: .highPass, frequency: 300)])
        let prepared = EQRenderConfiguration(profile: profile, sampleRate: 48_000, channelCount: 3)
        var input = (0..<21).map { Float($0 - 8) / 4 }
        input[5] = .infinity
        input[12] = .nan
        input += [0, 0, 0, 0, 0, 0, -7]

        func render(_ chunks: [Int]) -> (samples: [Float], saturated: UInt64) {
            var renderer = RealtimeEQTransition(
                activeProcessor: EQProcessor(renderConfiguration: prepared), maximumFrameCount: 7,
                channelCount: 3, sampleRate: 48_000)
            if editing {
                var incoming: EQProcessor? = EQProcessor(renderConfiguration: prepared)
                let accepted = renderer.beginTransition(to: &incoming)
                #expect(accepted)
            }
            var samples = input
            var saturated: UInt64 = 0
            samples.withUnsafeMutableBufferPointer { buffer in
                var offset = 0
                for frames in chunks {
                    let remaining = UnsafeMutableBufferPointer(rebasing: buffer[offset...])
                    saturated +=
                        renderer.processInterleavedWithDiagnostics(
                            remaining, frameCount: frames, channelCount: 3
                        ).saturatedSamples
                    offset += frames * 3
                }
            }
            return (samples, saturated)
        }

        let batched = render([7, 2])
        let single = render(Array(repeating: 1, count: 9))
        #expect(batched.samples.map(\.bitPattern) == single.samples.map(\.bitPattern))
        #expect(batched.saturated == single.saturated && batched.saturated > 0)
        #expect(batched.samples[21..<27].contains { $0 != 0 })
        #expect(batched.samples.last == -7)
    }

    @Test
    func preparedRenderConfigurationMatchesConfigurationInitializer() {
        let profile = EQProfile(
            name: "Prepared",
            mode: .parametric,
            preampDB: -3,
            filters: [
                EQFilter(kind: .peak, frequency: 1_000, gainDB: 4, q: 1.2),
                EQFilter(kind: .highShelf, frequency: 8_000, gainDB: -2, q: 0.7),
            ]
        )
        let configuration = EQConfiguration(profile: profile, sampleRate: 48_000, channelCount: 2)
        var directProcessor = EQProcessor(configuration: configuration)
        var preparedProcessor = EQProcessor(renderConfiguration: EQRenderConfiguration(configuration: configuration))
        var directSamples = makeStereoTestBlock(frameCount: 128, sampleRate: 48_000)
        var preparedSamples = directSamples

        directProcessor.processInterleaved(&directSamples, channelCount: 2)
        preparedProcessor.processInterleaved(&preparedSamples, channelCount: 2)

        for index in directSamples.indices {
            #expect(abs(directSamples[index] - preparedSamples[index]) < 0.000_001)
        }
    }

    @Test
    func preparedRenderConfigurationCanBeAppliedWithoutChangingTopology() {
        let initial = EQProfile(
            name: "Initial",
            mode: .parametric,
            filters: [EQFilter(kind: .peak, frequency: 500, gainDB: 2, q: 1)]
        )
        let updated = EQProfile(
            name: "Updated",
            mode: .parametric,
            filters: [EQFilter(kind: .peak, frequency: 500, gainDB: -2, q: 1)]
        )
        var processor = EQProcessor(
            configuration: EQConfiguration(profile: initial, sampleRate: 48_000, channelCount: 2))
        processor.applyPreparedConfiguration(
            EQRenderConfiguration(profile: updated, sampleRate: 48_000, channelCount: 2))
        var samples = makeStereoTestBlock(frameCount: 64, sampleRate: 48_000)

        processor.processInterleaved(&samples, channelCount: 2)

        #expect(samples.allSatisfy { $0.isFinite })
    }

    @Test
    func coefficientChangeResetsMatchingTopologyState() {
        let initial = EQProfile(
            name: "Initial",
            mode: .parametric,
            filters: [EQFilter(kind: .peak, frequency: 500, gainDB: 8, q: 1)]
        )
        let updated = EQProfile(
            name: "Updated",
            mode: .parametric,
            filters: [EQFilter(kind: .peak, frequency: 2_000, gainDB: -8, q: 1)]
        )
        var warmed = EQProcessor(configuration: EQConfiguration(profile: initial, sampleRate: 48_000, channelCount: 2))
        var warmup = makeStereoTestBlock(frameCount: 512, sampleRate: 48_000)
        warmed.processInterleaved(&warmup, channelCount: 2)
        warmed.applyPreparedConfiguration(EQRenderConfiguration(profile: updated, sampleRate: 48_000, channelCount: 2))

        var fresh = EQProcessor(configuration: EQConfiguration(profile: updated, sampleRate: 48_000, channelCount: 2))
        var warmedNext = makeStereoTestBlock(frameCount: 128, sampleRate: 48_000)
        var freshNext = warmedNext
        warmed.processInterleaved(&warmedNext, channelCount: 2)
        fresh.processInterleaved(&freshNext, channelCount: 2)

        let maxDelta = zip(warmedNext, freshNext).map { abs($0 - $1) }.max() ?? 0
        #expect(maxDelta < 0.000_001)
    }

    @Test
    func processorsPreparedFromOneConfigurationKeepIndependentMutableState() {
        let profile = EQProfile(
            name: "Stateful",
            mode: .parametric,
            filters: [
                EQFilter(kind: .lowPass, frequency: 1_200, gainDB: 0, q: 0.707),
                EQFilter(kind: .peak, frequency: 220, gainDB: 6, q: 2),
            ]
        )
        let prepared = EQRenderConfiguration(profile: profile, sampleRate: 48_000, channelCount: 2)
        var original = EQProcessor(renderConfiguration: prepared)
        var independent = EQProcessor(renderConfiguration: prepared)
        var warmed = makeStereoTestBlock(frameCount: 256, sampleRate: 48_000)
        original.processInterleaved(&warmed, channelCount: 2)

        var originalNext = makeStereoTestBlock(frameCount: 64, sampleRate: 48_000)
        var independentNext = originalNext
        var freshNext = originalNext
        var fresh = EQProcessor(configuration: EQConfiguration(profile: profile, sampleRate: 48_000, channelCount: 2))

        original.processInterleaved(&originalNext, channelCount: 2)
        independent.processInterleaved(&independentNext, channelCount: 2)
        fresh.processInterleaved(&freshNext, channelCount: 2)

        let independentFreshDelta = zip(independentNext, freshNext).map { abs($0 - $1) }.max() ?? 0
        let independentOriginalDelta = zip(independentNext, originalNext).map { abs($0 - $1) }.max() ?? 0
        #expect(independentFreshDelta < 0.000_001)
        #expect(independentOriginalDelta > 0.000_001)
    }

    @Test
    func transitionTransfersCandidatesOnlyWhenAccepted() {
        let prepared = EQRenderConfiguration(profile: .flatParametric, sampleRate: 48_000, channelCount: 2)
        let mismatched = EQRenderConfiguration(profile: .flatParametric, sampleRate: 96_000, channelCount: 2)
        var transition = RealtimeEQTransition(
            activeProcessor: EQProcessor(renderConfiguration: prepared),
            maximumFrameCount: 4, channelCount: 2, sampleRate: 48_000,
            warmupSeconds: 0, blendSeconds: 4.0 / 48_000
        )
        var wrongRate: EQProcessor? = EQProcessor(renderConfiguration: mismatched)
        let acceptedMismatch = transition.beginProgrammeComparison(equalizedProcessor: &wrongRate)
        #expect(!acceptedMismatch)
        let acceptedWrongRate = transition.beginTransition(to: &wrongRate)
        #expect(!acceptedWrongRate)
        let keptWrongRate = wrongRate != nil
        #expect(keptWrongRate)

        var equalized: EQProcessor? = EQProcessor(renderConfiguration: prepared)
        let accepted = transition.beginProgrammeComparison(equalizedProcessor: &equalized)
        #expect(accepted)
        let transferredDraft = equalized == nil
        #expect(transferredDraft)
        var next: EQProcessor? = EQProcessor(renderConfiguration: prepared)
        let acceptedWhileBusy = transition.beginTransition(to: &next)
        #expect(!acceptedWhileBusy)
        let keptBusyCandidate = next != nil
        #expect(keptBusyCandidate)

        var samples = [Float](repeating: 0.25, count: 8)
        var result = transition.render(&samples, channels: 2)
        #expect(result.completedTransition == true)
        var retired = result.retiredProcessor.take()
        let transferredRetiredProcessor = retired != nil && result.retiredProcessor == nil
        #expect(transferredRetiredProcessor)
        var retiredSamples = [Float](repeating: 0.25, count: 8)
        retired?.processInterleaved(&retiredSamples, channelCount: 2)
        #expect(retiredSamples == samples)
    }

    @Test
    func wholeBankTransitionUsesSampleAccurateSmoothstepBlend() {
        let active = EQProfile.flatParametric
        let incoming = doubleGainProfile
        var transition = monoTransition(
            active, sampleRate: 1_000, maximumFrames: 4,
            warmupSeconds: 0, blendSeconds: 0.004)
        var candidate: EQProcessor? = monoProcessor(incoming, sampleRate: 1_000)
        let didBegin = transition.beginTransition(to: &candidate)
        #expect(didBegin)
        var samples = [Float](repeating: 0.25, count: 4)

        let result = transition.render(&samples, channels: 1)

        #expect(abs(samples[0] - 0.25) < 0.000_001)
        #expect(abs(samples[1] - 0.314_814_8) < 0.000_001)
        #expect(abs(samples[2] - 0.435_185_2) < 0.000_001)
        #expect(abs(samples[3] - 0.5) < 0.000_001)
        #expect(result.completedTransition == true)
        let resultRetiredProcessorReturned = result.retiredProcessor != nil
        #expect(resultRetiredProcessorReturned)
        #expect(transition.isTransitioning == false)
    }

    @Test
    func wholeBankTransitionWarmsIncomingBankBeforeBlending() {
        let active = EQProfile.flatParametric
        let incoming = doubleGainProfile
        var transition = monoTransition(
            active, sampleRate: 1_000, maximumFrames: 4,
            warmupSeconds: 0.004, blendSeconds: 0.004)
        var candidate: EQProcessor? = monoProcessor(incoming, sampleRate: 1_000)
        let didBegin = transition.beginTransition(to: &candidate)
        #expect(didBegin)
        var warmup = [Float](repeating: 0.25, count: 4)

        let warmupResult = transition.render(&warmup, channels: 1)

        #expect(warmup == [0.25, 0.25, 0.25, 0.25])
        #expect(warmupResult.completedTransition == false)
        #expect(transition.isTransitioning == true)
    }

    @Test(arguments: [1, 4], [false, true])
    func bypassTransitionKeepsAudioAndSystemSoundWeightsAlignedAcrossBothBoundaries(
        blendFrames: Int, startsDry: Bool
    ) {
        let rate = 48_000.0
        let wet = doubleGainProfile
        var dry = wet
        dry.isBypassed = true
        let input: [Float] = [1, -1, 1, .nan, .infinity, 0.25, 0.25, -0.25, 1.25, -1.5, .nan, -.infinity]

        func render(_ chunks: [Int]) -> (samples: [Float], weights: [Float], saturated: UInt64) {
            var transition = monoTransition(
                startsDry ? dry : wet, sampleRate: rate, maximumFrames: input.count,
                warmupSeconds: 4 / rate, blendSeconds: Double(blendFrames) / rate)
            var candidate: EQProcessor? = monoProcessor(startsDry ? wet : dry, sampleRate: rate)
            let began = transition.beginTransition(to: &candidate)
            #expect(began)
            var samples = input
            var weights: [Float] = []
            var saturated: UInt64 = 0
            var start = 0
            for frames in chunks {
                let wasTransitioning = transition.isTransitioning
                samples.withUnsafeMutableBufferPointer { storage in
                    let result = transition.processInterleavedWithDiagnostics(
                        UnsafeMutableBufferPointer(rebasing: storage[start..<(start + frames)]),
                        frameCount: frames, channelCount: 1)
                    for frame in 0..<frames {
                        weights.append(wasTransitioning ? result.incomingBlendWeight(frameOffset: frame) : 1)
                    }
                    saturated += result.saturatedSamples
                    let endsFade = wasTransitioning && start + frames >= 4 + blendFrames
                    let returnedOwner = result.retiredProcessor != nil
                    #expect(result.completedTransition == endsFade)
                    #expect(returnedOwner == endsFade)
                }
                start += frames
            }
            return (samples, weights, saturated)
        }

        let aligned = render([4, blendFrames, 8 - blendFrames])
        let expectedWeights: [Float] =
            blendFrames == 1
            ? [0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1]
            : [0, 0, 0, 0, 0, 7.0 / 27, 20.0 / 27, 1, 1, 1, 1, 1]
        let chunks = [[12], [2, 10], [2, 3, 7]]
        for layout in chunks {
            let crossing = render(layout)
            #expect(zip(crossing.weights, expectedWeights).allSatisfy { abs($0 - $1) < 0.000_001 })
            #expect(crossing.weights == aligned.weights)
            #expect(crossing.samples.map(\.bitPattern) == aligned.samples.map(\.bitPattern))
            #expect(crossing.samples[3] == 0 && crossing.samples[4] == 0)
            #expect(crossing.saturated == aligned.saturated)
            if !startsDry {
                #expect(crossing.samples[8...].map(\.bitPattern) == input[8...].map(\.bitPattern))
            }
        }
    }

    @Test
    func convolutionTransitionWarmsEntireImpulseHistoryBeforeBlending() throws {
        let active = EQProfile.flatParametric
        var impulse = [Float](repeating: 0, count: PreparedConvolutionKernel.tapCount)
        impulse[0] = 1
        impulse[impulse.count - 1] = 1
        let incoming = impulseProfile("Full-length IR", sampleRate: 48_000, samples: impulse)
        let incomingConfiguration = try EQRenderConfiguration.prepare(
            profile: incoming,
            sampleRate: 48_000,
            channelCount: 1
        )
        var transition = monoTransition(
            active, sampleRate: 48_000, maximumFrames: 480,
            warmupSeconds: 0, blendSeconds: 4.0 / 48_000)
        var candidate: EQProcessor? = EQProcessor(
            renderConfiguration: incomingConfiguration
        )
        let didBegin = transition.beginTransition(to: &candidate)
        #expect(didBegin)

        var renderedFrames = 0
        var observedTailCompletion = false
        let warmupFrames = PreparedConvolutionKernel.tapCount - 1
        while renderedFrames + 480 <= warmupFrames {
            var samples = [Float](repeating: 0.25, count: 480)
            let result = transition.render(&samples, channels: 1)
            #expect(samples.allSatisfy { abs($0 - 0.25) < 0.000_001 })
            #expect(result.completedTransition == false)
            #expect(result.workTiming.directHeadHostTicks > 0)
            #expect(result.workTiming.tailDeadlineMisses == 0)
            observedTailCompletion =
                observedTailCompletion
                || result.workTiming.tailCompletionObservations > 0
            renderedFrames += samples.count
        }
        #expect(observedTailCompletion)

        let warmupInLastBlock = warmupFrames - renderedFrames
        var blend = [Float](repeating: 0.25, count: 480)
        let blendResult = transition.render(&blend, channels: 1)
        #expect(blend[...warmupInLastBlock].allSatisfy { abs($0 - 0.25) < 0.000_01 })
        #expect(blend[(warmupInLastBlock + 3)...].allSatisfy { abs($0 - 0.5) < 0.000_01 })
        #expect(blendResult.completedTransition == true)
    }

    @Test
    func wholeBankTransitionAllowsFilterTopologyChanges() {
        let active = EQProfile.flatParametric
        let incoming = EQProfile(
            name: "Incoming",
            mode: .parametric,
            filters: [
                EQFilter(kind: .lowShelf, frequency: 120, gainDB: 3, q: 0.7),
                EQFilter(kind: .peak, frequency: 1_500, gainDB: -4, q: 2),
            ]
        )
        var transition = monoTransition(
            active, sampleRate: 1_000, maximumFrames: 4,
            warmupSeconds: 0, blendSeconds: 0.004)

        var candidate: EQProcessor? = monoProcessor(incoming, sampleRate: 1_000)
        let didBegin = transition.beginTransition(to: &candidate)
        #expect(didBegin)

        var samples = [Float](repeating: 0.1, count: 4)
        let result = transition.render(&samples, channels: 1)

        #expect(result.completedTransition == true)
        #expect(transition.isTransitioning == false)
    }

    @Test
    func wholeBankTransitionCanBlendToBypass() {
        let active = doubleGainProfile
        var bypassed = active
        bypassed.isBypassed = true
        var transition = monoTransition(
            active, sampleRate: 1_000, maximumFrames: 4,
            warmupSeconds: 0, blendSeconds: 0.004)
        var candidate: EQProcessor? = monoProcessor(bypassed, sampleRate: 1_000)
        let didBegin = transition.beginTransition(to: &candidate)
        #expect(didBegin)
        var samples = [Float](repeating: 0.25, count: 4)

        let result = transition.render(&samples, channels: 1)

        #expect(abs(samples[0] - 0.5) < 0.000_001)
        #expect(abs(samples[3] - 0.25) < 0.000_001)
        #expect(result.completedTransition == true)

        var steadyState = [Float](repeating: 0.25, count: 4)
        let steadyStateResult = transition.render(&steadyState, channels: 1)
        #expect(steadyState == [0.25, 0.25, 0.25, 0.25])
        #expect(steadyStateResult.completedTransition == false)
    }

    @Test(arguments: [false, true], [4, 5])
    func fullScaleBypassFadeMatchesBothSteadyEndpoints(convolution: Bool, finalBlockFrames: Int) throws {
        let rate = 48_000.0
        var wet = EQProfile(name: "Wet", mode: .parametric, preampDB: -0.05, filters: [])
        if convolution {
            wet.mode = .convolution
            wet.convolution = .impulseResponse(ImpulseResponseSource(sampleRate: rate, samples: [1]))
        }
        var dry = wet
        dry.isBypassed = true
        let wetConfig = try EQRenderConfiguration.prepare(profile: wet, sampleRate: rate, channelCount: 2)
        let dryConfig = try EQRenderConfiguration.prepare(profile: dry, sampleRate: rate, channelCount: 2)
        var steady = EQProcessor(renderConfiguration: wetConfig)
        let dryFrame: [Float] = [1, -1]
        var wetFrame = dryFrame
        steady.processInterleaved(&wetFrame, channelCount: 2)
        #expect(wetFrame[0] < 1)

        for startsDry in [false, true] {
            var transition = RealtimeEQTransition(
                activeProcessor: EQProcessor(renderConfiguration: startsDry ? dryConfig : wetConfig),
                maximumFrameCount: 257, channelCount: 2, sampleRate: rate,
                warmupSeconds: 1 / rate, blendSeconds: 6 / rate
            )
            var candidate: EQProcessor? = EQProcessor(renderConfiguration: startsDry ? wetConfig : dryConfig)
            var warmup = max(1, candidate?.requiredWarmupFrames ?? 0)
            let began = transition.beginTransition(to: &candidate)
            #expect(began)
            func render(_ frames: Int) -> [Float] {
                var samples = (0..<(frames * 2)).map { dryFrame[$0 % 2] }
                _ = transition.render(&samples, channels: 2)
                return samples
            }
            let oldFrame = startsDry ? dryFrame : wetFrame
            let newFrame = startsDry ? wetFrame : dryFrame
            while warmup > 0 {
                let count = min(warmup, 257)
                let block = render(count)
                #expect(Array(block.prefix(2)) == oldFrame)
                warmup -= count
            }
            let start = render(2)
            #expect(Array(start.prefix(2)) == oldFrame)
            let end = render(finalBlockFrames)
            #expect((6..<end.count).allSatisfy { end[$0] == newFrame[$0 % 2] })
            #expect(render(1) == newFrame)
        }
    }

    @Test
    func bypassFadeRepairsNonFiniteInputWhileWetBankIsPresent() {
        var dry = EQProfile.flatParametric
        dry.isBypassed = true
        let rate = 48_000.0
        var transition = monoTransition(
            dry, sampleRate: rate, maximumFrames: 4,
            warmupSeconds: 0, blendSeconds: 4 / rate)
        var candidate: EQProcessor? = monoProcessor(.flatParametric, sampleRate: rate)
        let began = transition.beginTransition(to: &candidate)
        #expect(began)
        var samples: [Float] = [1, .nan, .infinity, -1]
        samples.withUnsafeMutableBufferPointer {
            let result = transition.processInterleavedWithDiagnostics($0, frameCount: 4, channelCount: 1)
            #expect(result.saturatedSamples >= 2)
        }
        #expect(samples[0] == 1)
        #expect(samples[1] == 0)
        #expect(samples[2] == 0)
        #expect(samples[3].isFinite)
    }

    @Test
    func bypassedConvolutionLeavesNearFullScaleSamplesUntouched() {
        var profile = EQProfile.flatConvolution
        profile.isBypassed = true
        var transition = RealtimeEQTransition(
            activeProcessor: monoProcessor(profile, sampleRate: 48_000),
            maximumFrameCount: 4,
            channelCount: 1,
            sampleRate: 48_000
        )
        var samples: [Float] = [1, -1, 0.99, -0.99]
        let result = transition.render(&samples, channels: 1)

        #expect(samples == [1, -1, 0.99, -0.99])
        #expect(result.saturatedSamples == 0)
    }

    @Test
    func programmeLoudnessMatcherAttenuatesOnlyTheLouderBranch() {
        let sampleRate = 48_000.0
        let frameCount = Int(sampleRate * 4)
        var equalized = [Float](repeating: 0, count: frameCount * 2)
        var reference = [Float](repeating: 0, count: frameCount * 2)
        for frame in 0..<frameCount {
            let sample = Float(sin(2 * Double.pi * 1_000 * Double(frame) / sampleRate))
            equalized[frame * 2] = sample * 0.2
            equalized[frame * 2 + 1] = sample * 0.2
            reference[frame * 2] = sample * 0.1
            reference[frame * 2 + 1] = sample * 0.1
        }
        var matcher = RealtimeProgrammeLoudnessMatcher(
            sampleRate: sampleRate,
            channelCount: 2
        )

        equalized.withUnsafeBufferPointer { equalizedSamples in
            reference.withUnsafeBufferPointer { referenceSamples in
                for frame in 0..<frameCount {
                    _ = matcher.observeFrame(
                        equalized: equalizedSamples,
                        reference: referenceSamples,
                        sampleOffset: frame * 2,
                        channelCount: 2
                    )
                }
            }
        }

        #expect(matcher.isReady)
        #expect(abs(matcher.gains.equalized - 0.5) < 0.001)
        #expect(abs(matcher.gains.reference - 1) < 0.000_001)
    }

    @Test(arguments: [-12.0, 12.0, 0.2])
    func programmeComparisonReadinessTracksTheAppliedGains(differenceDB: Double) {
        let rate = 16_000.0
        let tone = (0..<1_600).map { Float(0.1 * sin(2 * Double.pi * 1_000 * Double($0) / rate)) }
        let silence = [Float](repeating: 0, count: tone.count)
        let level = Float(pow(10, differenceDB / 20))
        let shaped = tone.map { $0 * level }
        var matcher = RealtimeProgrammeLoudnessMatcher(sampleRate: rate, channelCount: 1)

        func observe(_ wet: [Float], _ dry: [Float]) {
            wet.withUnsafeBufferPointer { equalized in
                dry.withUnsafeBufferPointer { reference in
                    for frame in tone.indices {
                        _ = matcher.observeFrame(
                            equalized: equalized, reference: reference, sampleOffset: frame, channelCount: 1)
                    }
                }
            }
        }

        for _ in 0..<5 { observe(shaped, tone) }
        #expect(!matcher.isReady)
        for _ in 0..<2 { observe(shaped, tone) }
        #expect(matcher.isReady == (abs(differenceDB) <= 0.5))
        var largestMatchedDifference = 0.0
        for _ in 0..<40 {
            observe(shaped, tone)
            if matcher.isReady {
                let gainRatio = Double(matcher.gains.equalized) / Double(matcher.gains.reference)
                largestMatchedDifference = max(largestMatchedDifference, abs(differenceDB + 20 * log10(gainRatio)))
            }
        }
        #expect(matcher.isReady)
        #expect(largestMatchedDifference <= 0.5)

        if abs(differenceDB) > 0.5 {
            var neededRematch = false
            for _ in 0..<40 {
                observe(tone, shaped)
                if !matcher.isReady { neededRematch = true }
            }
            #expect(neededRematch)
            for _ in 0..<10 { observe(tone, shaped) }
            #expect(matcher.isReady)
        }
        for _ in 0..<40 { observe(silence, silence) }
        #expect(!matcher.isReady)
    }

    @Test(arguments: [8_000, 44_100])
    func matchedProgrammeHoldsBriefExcursionsAndClearsAfterSustainedMismatch(sampleRate: Int) {
        let tone = (0..<(sampleRate / 10)).map {
            Float(0.1 * sin(2 * Double.pi * 1_000 * Double($0) / Double(sampleRate)))
        }
        let boosted = tone.map { $0 * 4 }
        var matcher = RealtimeProgrammeLoudnessMatcher(sampleRate: Double(sampleRate), channelCount: 1)

        func observe(_ equalized: [Float], segments: Int) -> [Bool] {
            var readiness: [Bool] = []
            equalized.withUnsafeBufferPointer { wet in
                tone.withUnsafeBufferPointer { dry in
                    for _ in 0..<segments {
                        for frame in tone.indices {
                            _ = matcher.observeFrame(
                                equalized: wet, reference: dry, sampleOffset: frame, channelCount: 1)
                        }
                        readiness.append(matcher.isReady)
                    }
                }
            }
            return readiness
        }

        _ = observe(tone, segments: 30)
        #expect(matcher.isReady)
        let brief = observe(boosted, segments: 1) + observe(tone, segments: 80)
        #expect(brief.allSatisfy { $0 })

        let sustained = observe(boosted, segments: 50)
        #expect(sustained.prefix(24).allSatisfy { $0 })
        #expect(!sustained[24])
        #expect(matcher.isReady)
        matcher.reset()
        #expect(!matcher.isReady)
    }

    @Test(arguments: [8_000, 44_100])
    func sharedLevelSpikeKeepsASettledVolumeMatch(sampleRate: Int) {
        let quiet = (0..<(sampleRate / 10)).map {
            Float(0.008 * sin(2 * Double.pi * 1_000 * Double($0) / Double(sampleRate)))
        }
        let spike = quiet.map { $0 * 50 }
        var matcher = RealtimeProgrammeLoudnessMatcher(sampleRate: Double(sampleRate), channelCount: 1)

        func observe(_ samples: [Float]) -> Bool {
            samples.withUnsafeBufferPointer { buffer in
                for frame in buffer.indices {
                    _ = matcher.observeFrame(equalized: buffer, reference: buffer, sampleOffset: frame, channelCount: 1)
                }
            }
            return matcher.isReady
        }

        for _ in 0..<40 { _ = observe(quiet) }
        #expect(matcher.isReady)
        let readiness = [observe(spike)] + (0..<35).map { _ in observe(quiet) }
        #expect(readiness.allSatisfy { $0 })
        #expect(matcher.gains == ProgrammeLoudnessGains())
    }

    @Test
    func kWeightingCoefficientsMatchBS1770At48KHz() {
        let shelf = KWeightingCoefficients.kWeightingShelf(sampleRate: 48_000)
        #expect(abs(shelf.b0 - 1.535_124_9) < 0.000_001)
        #expect(abs(shelf.b1 + 2.691_696_2) < 0.000_001)
        #expect(abs(shelf.b2 - 1.198_392_9) < 0.000_001)
        #expect(abs(shelf.a1 + 1.690_659_3) < 0.000_001)
        #expect(abs(shelf.a2 - 0.732_480_76) < 0.000_001)

        let highPass = KWeightingCoefficients.kWeightingHighPass(sampleRate: 48_000)
        #expect(highPass.b0 == 1)
        #expect(highPass.b1 == -2)
        #expect(highPass.b2 == 1)
        #expect(abs(highPass.a1 + 1.990_047_5) < 0.000_001)
        #expect(abs(highPass.a2 - 0.990_072_25) < 0.000_001)
    }

    @Test
    func programmeComparisonTransitionsIntoBothBranchesAndBackOut() {
        let active = EQProfile.flatParametric
        let equalized = doubleGainProfile
        var transition = monoTransition(
            active, sampleRate: 48_000, maximumFrames: 12,
            warmupSeconds: 3.0 / 48_000, blendSeconds: 4.0 / 48_000)

        var equalizedCandidate: EQProcessor? = monoProcessor(equalized, sampleRate: 48_000)
        let didBeginComparison = transition.beginProgrammeComparison(
            equalizedProcessor: &equalizedCandidate
        )
        #expect(didBeginComparison)
        var entry = [Float](repeating: 0.25, count: 8)
        let entryResult = transition.render(&entry, channels: 1)
        #expect(entryResult.completedTransition == true)
        #expect(entryResult.programmeComparison.isActive)
        #expect(entry[...3].allSatisfy { abs($0 - 0.25) < 0.000_001 })
        #expect(entry[6...].allSatisfy { abs($0 - 0.5) < 0.000_001 })

        transition.setProgrammeComparisonSelection(.reference)
        var comparison = [Float](repeating: 0.25, count: 4)
        let comparisonResult = transition.render(&comparison, channels: 1)
        #expect(comparisonResult.programmeComparison.isActive)
        #expect(abs(comparison[0] - 0.5) < 0.000_001)
        #expect(abs(comparison[3] - 0.5) < 0.000_001)

        var candidate: EQProcessor? = monoProcessor(active, sampleRate: 48_000)
        let didBeginExit = transition.beginTransition(to: &candidate)
        #expect(didBeginExit)
        var exitProfile = [Float](repeating: 0.25, count: 12)
        let exitResult = transition.render(&exitProfile, channels: 1)
        #expect(exitResult.completedTransition == true)
        let exitResultRetiredProcessorReturned = exitResult.retiredProcessor != nil
        #expect(exitResultRetiredProcessorReturned)
        #expect(!exitResult.programmeComparison.isActive)
        #expect(exitProfile[...3].allSatisfy { abs($0 - 0.5) < 0.000_001 })
        #expect(exitProfile[6...].allSatisfy { abs($0 - 0.25) < 0.000_001 })
    }

    @Test(arguments: [-12.0, 12.0])
    func endingAMatchedComparisonKeepsItsLevelWhileTheDestinationWarmsUp(draftGainDB: Double) throws {
        let rate = 16_000.0
        let draft = EQProfile(
            name: "Peak", mode: .parametric, filters: [.init(kind: .peak, frequency: 1_000, gainDB: draftGainDB, q: 1)])
        let flatIR = EQProfile(
            name: "Flat impulse", mode: .convolution, filters: [],
            convolution: .impulseResponse(.init(sampleRate: rate, samples: [1])))
        let cycle = (0..<16).map { Float(0.1 * sin(2 * Double.pi * Double($0) / 16)) }
        let chunks = [17, 255, 1, 257, 480]
        for selected in [EQProgrammeComparisonSelection.reference, .equalized] {
            for destination in [EQProfile.flatParametric, flatIR, draft] {
                var transition = RealtimeEQTransition(
                    activeProcessor: monoProcessor(.flatParametric, sampleRate: rate), maximumFrameCount: 480,
                    channelCount: 1, sampleRate: rate)
                var candidate: EQProcessor? = monoProcessor(draft, sampleRate: rate)
                let comparing = transition.beginProgrammeComparison(equalizedProcessor: &candidate)
                try #require(comparing)
                transition.setProgrammeComparisonSelection(selected)
                var frame = 0
                func input(_ count: Int) -> [Float] {
                    defer { frame += count }
                    return (0..<count).map { cycle[(frame + $0) % cycle.count] }
                }
                for block in 0..<400 {
                    var samples = input(chunks[block % chunks.count])
                    _ = transition.render(&samples, channels: 1)
                }
                try #require(transition.programmeComparisonSnapshot.isReady)
                var incoming: EQProcessor? = EQProcessor(
                    renderConfiguration: try .prepare(profile: destination, sampleRate: rate, channelCount: 1))
                let warmup = destination.mode == .convolution ? PreparedConvolutionKernel.tapCount - 1 : 320
                let returning = transition.beginTransition(to: &incoming)
                try #require(returning)
                let draftGain = Float(pow(10, draftGainDB / 20))
                let matchedGain = min(1, draftGain)
                let appliedGain: Float = destination == draft ? draftGain : 1
                var largestError: Float = 0
                var offset = 0
                var block = 0
                while offset < warmup + 320 {
                    var samples = input(chunks[block % chunks.count])
                    let original = samples
                    _ = transition.render(&samples, channels: 1)
                    for i in samples.indices {
                        let weight = EQTransitionRenderResult.blendWeight(frame: offset + i - warmup, count: 160)
                        let expected = original[i] * (matchedGain + (appliedGain - matchedGain) * weight)
                        largestError = max(largestError, abs(samples[i] - expected))
                    }
                    offset += samples.count
                    block += 1
                }
                #expect(largestError < 0.0002)
                #expect(!transition.isProgrammeComparisonActive && !transition.isTransitioning)
            }
        }
    }

    @Test(arguments: [EQProgrammeComparisonSelection.reference, .equalized])
    func leavingDuringASelectionFadeKeepsTheLastAudibleMix(selected: EQProgrammeComparisonSelection) throws {
        let rate = 16_000.0
        let fade = 16
        let warmup = 48
        var transition = monoTransition(
            .flatParametric, sampleRate: rate, maximumFrames: 128,
            warmupSeconds: Double(warmup) / rate, blendSeconds: Double(fade) / rate)
        let draft = EQProfile(
            name: "High pass", mode: .parametric, filters: [.init(kind: .highPass, frequency: 1_000)])
        var candidate: EQProcessor? = monoProcessor(draft, sampleRate: rate)
        let comparing = transition.beginProgrammeComparison(equalizedProcessor: &candidate)
        try #require(comparing)
        func render(_ count: Int) -> [Float] {
            var samples = Array(repeating: Float(0.25), count: count)
            _ = transition.render(&samples, channels: 1)
            return samples
        }
        transition.setProgrammeComparisonSelection(selected == .reference ? .equalized : .reference)
        _ = render(128)
        transition.setProgrammeComparisonSelection(selected)
        let last = try #require(render(fade / 2).last)
        #expect(last > 0.05 && last < 0.20)
        var saved: EQProcessor? = monoProcessor(.flatParametric, sampleRate: rate)
        let returning = transition.beginTransition(to: &saved)
        try #require(returning)
        let samples = render(128)
        for i in samples.indices {
            let weight = EQTransitionRenderResult.blendWeight(frame: i - warmup, count: fade)
            #expect(abs(samples[i] - (last + (0.25 - last) * weight)) < 0.000_001)
        }
    }

    @Test
    func reversingAnEntryKeepsTheIncumbentComparisonFrozenAcrossTheCallbackTail() throws {
        let rate = 16_000.0
        let warmup = 48
        let fade = 16
        var transition = monoTransition(
            .flatParametric, sampleRate: rate, maximumFrames: 128,
            warmupSeconds: Double(warmup) / rate, blendSeconds: Double(fade) / rate)
        func render(_ count: Int) -> [Float] {
            var samples = Array(repeating: Float(0.25), count: count)
            _ = transition.render(&samples, channels: 1)
            return samples
        }
        let highPass = EQProfile(
            name: "High pass", mode: .parametric, filters: [.init(kind: .highPass, frequency: 1_000)])
        var first: EQProcessor? = monoProcessor(highPass, sampleRate: rate)
        let began = transition.beginProgrammeComparison(equalizedProcessor: &first)
        try #require(began)
        _ = render(128)
        transition.setProgrammeComparisonSelection(.reference)
        let held = try #require(render(fade / 2).last)
        try #require(held > 0.05 && held < 0.20)
        var second: EQProcessor? = monoProcessor(.flatParametric, sampleRate: rate)
        let restarted = transition.beginProgrammeComparison(equalizedProcessor: &second)
        try #require(restarted)
        _ = render(warmup + fade / 2)
        transition.reverseComparisonEntry()
        let crossing = render(128)
        #expect(crossing.dropFirst(fade / 2).allSatisfy { abs($0 - held) < 0.000_001 })
        #expect(render(16).allSatisfy { abs($0 - held) < 0.000_001 })
    }

    @Test(arguments: [1, 480])
    func aFrozenFiltersOffComparisonStopsRunningItsConvolution(chunk: Int) throws {
        let rate = 48_000.0
        let warmup = 48
        let fade = 16
        var transition = monoTransition(
            .flatParametric, sampleRate: rate, maximumFrames: 480,
            warmupSeconds: Double(warmup) / rate, blendSeconds: Double(fade) / rate)
        var taps = Array(repeating: Float.zero, count: 16_384)
        taps[16_383] = 1
        let impulse = EQProfile(
            name: "Delay IR", mode: .convolution, filters: [],
            convolution: .impulseResponse(.init(sampleRate: rate, samples: taps)))
        var first: EQProcessor? = monoProcessor(impulse, sampleRate: rate)
        let began = transition.beginProgrammeComparison(equalizedProcessor: &first)
        try #require(began)
        transition.setProgrammeComparisonSelection(.reference)
        var frame = 0
        func render(_ count: Int) -> (work: EQRenderWorkTiming, error: Float) {
            var samples = (0..<count).map { Float((frame + $0) % 127 - 63) / 512 }
            let input = samples
            frame += count
            let result = transition.render(&samples, channels: 1)
            return (result.workTiming, zip(input, samples).map { abs($0 - $1) }.max() ?? 0)
        }
        for _ in 0..<35 { _ = render(480) }
        let live = render(480)
        #expect(live.work.directHeadHostTicks > 0)
        #expect(live.error == 0)
        var next: EQProcessor? = monoProcessor(.flatParametric, sampleRate: rate)
        let startedNext = transition.beginProgrammeComparison(equalizedProcessor: &next)
        try #require(startedNext)
        _ = render(warmup + fade / 2)
        transition.reverseComparisonEntry()
        var frozenWork = EQRenderWorkTiming()
        var frozenError: Float = 0
        for _ in 0..<(480 / chunk) {
            let result = render(chunk)
            frozenWork.merge(result.work)
            frozenError = max(frozenError, result.error)
        }
        #expect(frozenError == 0)
        #expect(frozenWork == EQRenderWorkTiming())
    }

    @Test
    func comparisonReturnFollowsSampleTimeAcrossCallbackBoundaries() {
        let rate = 16_000.0
        let warmup = 30
        let fade = 29
        let wet = EQProfile(
            name: "Peak", mode: .parametric,
            filters: [EQFilter(kind: .peak, frequency: 1_000, gainDB: 8, q: 1)])
        func run(entry: [Int], exit: [Int]) -> (samples: [Float], weights: [Float]) {
            var transition = monoTransition(
                .flatParametric, sampleRate: rate, maximumFrames: 191,
                warmupSeconds: Double(warmup) / rate, blendSeconds: Double(fade) / rate)
            var draft: EQProcessor? = monoProcessor(wet, sampleRate: rate)
            let began = transition.beginProgrammeComparison(equalizedProcessor: &draft)
            #expect(began)
            var frame = 0
            let tone = (0..<16).map { Float(0.13 * sin(2 * .pi * Double($0 + 1) / 16)) }
            func input(_ count: Int) -> [Float] {
                defer { frame += count }
                return (0..<count).map { tone[(frame + $0) % tone.count] }
            }
            transition.setProgrammeComparisonSelection(.reference)
            var samples: [Float] = []
            for count in entry {
                var chunk = input(count)
                _ = transition.render(&chunk, channels: 1)
                samples += chunk
            }
            #expect(transition.programmeComparisonSnapshot.selection == .reference)
            let maximumMatchFrames = Int(4 * rate)
            while !transition.programmeComparisonSnapshot.isReady && frame < maximumMatchFrames {
                var chunk = input(min(191, maximumMatchFrames - frame))
                _ = transition.render(&chunk, channels: 1)
            }
            #expect(transition.programmeComparisonSnapshot.isReady)
            var saved: EQProcessor? = monoProcessor(.flatParametric, sampleRate: rate)
            let ending = transition.beginTransition(to: &saved)
            #expect(ending)
            var weights: [Float] = []
            var retired = 0
            for count in exit {
                let pending = transition.isTransitioning
                var chunk = input(count)
                let result = transition.render(&chunk, channels: 1)
                if result.retiredProcessor != nil { retired += 1 }
                samples += chunk
                weights += (0..<count).map { pending ? result.incomingBlendWeight(frameOffset: $0) : 1 }
            }
            #expect(retired == 1)
            #expect(!transition.isTransitioning && !transition.isProgrammeComparisonActive)
            return (samples, weights)
        }

        let aligned = run(entry: [warmup + fade, 132], exit: [warmup, fade, 132])
        let crossing = run(entry: [191], exit: [191])
        #expect(crossing.samples == aligned.samples)
        #expect(crossing.weights == aligned.weights)
        let blendStart = warmup
        #expect(crossing.weights[...blendStart].allSatisfy { $0 == 0 })
        #expect(crossing.weights[blendStart + 1] > 0)
        #expect(crossing.weights[(blendStart + fade - 1)...].allSatisfy { $0 == 1 })
    }

    @Test(arguments: [false, true], [0, 161, 166])
    func enteringComparisonFadesIntoTheSelectedBranch(replacesComparison: Bool, selectionFrame: Int) throws {
        let rate = 16_000.0
        let warmup = 160
        let fade = 16
        let highPass = EQProfile(
            name: "High pass", mode: .parametric, filters: [.init(kind: .highPass, frequency: 1_000)])
        var transition = monoTransition(
            .flatParametric, sampleRate: rate, maximumFrames: 256,
            warmupSeconds: Double(warmup) / rate, blendSeconds: Double(fade) / rate)
        func render(_ count: Int) -> [Float] {
            var samples = Array(repeating: Float(0.25), count: count)
            _ = transition.render(&samples, channels: 1)
            return samples
        }
        func beginComparison() throws {
            var candidate: EQProcessor? = monoProcessor(highPass, sampleRate: rate)
            let began = transition.beginProgrammeComparison(equalizedProcessor: &candidate)
            try #require(began)
        }
        if replacesComparison {
            try beginComparison()
            transition.setProgrammeComparisonSelection(.reference)
            _ = render(256)
        }
        try beginComparison()
        let prefix = render(selectionFrame)
        transition.setProgrammeComparisonSelection(.reference)
        let samples = prefix + render(256 - selectionFrame)
        for (frame, sample) in samples.enumerated() {
            let bankWeight = EQTransitionRenderResult.blendWeight(frame: frame - warmup, count: fade)
            let referenceWeight: Float =
                selectionFrame <= warmup + 1
                ? 1 : EQTransitionRenderResult.blendWeight(frame: frame - selectionFrame, count: fade)
            #expect(abs(sample - 0.25 * (1 - bankWeight + bankWeight * referenceWeight)) < 0.000_001)
        }
    }

    @Test
    func filtersOffKeepsTheReferenceWhenTheEqualizedBranchIsLouder() throws {
        let rate = 48_000.0
        let draft = EQProfile(
            name: "Treble", mode: .parametric,
            filters: (0..<3).map { _ in EQFilter(kind: .highShelf, frequency: 1_000, gainDB: 60) })
        try ProfilePersistence.validate(ProfileStore(profiles: [draft]))
        let config = try EQRenderConfiguration.prepare(profile: draft, sampleRate: rate, channelCount: 1)
        var transition = monoTransition(
            .flatParametric, sampleRate: rate, maximumFrames: 128,
            warmupSeconds: 0, blendSeconds: 4 / rate)
        var candidate: EQProcessor? = EQProcessor(renderConfiguration: config)
        let began = transition.beginProgrammeComparison(equalizedProcessor: &candidate)
        #expect(began)
        transition.setProgrammeComparisonSelection(.reference)

        let cycle: [Float] = [0.25, 0.375, 0.25, 0, -0.25, -0.375, -0.25, -0.0]
        let input = (0..<128).map { cycle[$0 % cycle.count] }
        var output = input
        let result = transition.render(&output, channels: 1)
        #expect(result.programmeComparison.selection == .reference)
        #expect(!result.programmeComparison.isReady)
        #expect(output.map(\.bitPattern) == input.map(\.bitPattern))
    }

    @Test
    func filtersOffPassesThroughChannelsBeyondThePreparedBank() {
        let rate = 48_000.0
        var profile = EQProfile.flatParametric
        profile.preampDB = -6.020_599_913
        let mono = EQConfiguration(profile: profile, sampleRate: rate, channelCount: 1)
        var transition = RealtimeEQTransition(
            activeProcessor: EQProcessor(configuration: mono), maximumFrameCount: 1, channelCount: 2,
            sampleRate: rate, warmupSeconds: 0, blendSeconds: 1 / rate
        )
        var candidate: EQProcessor? = EQProcessor(configuration: mono)
        let began = transition.beginProgrammeComparison(equalizedProcessor: &candidate)
        #expect(began)
        var samples: [Float] = [0, 0]
        _ = transition.render(&samples, channels: 2)
        transition.setProgrammeComparisonSelection(.reference)
        samples = [0.25, 0.375]
        _ = transition.render(&samples, channels: 2)
        #expect(samples == [0.125, 0.375])
    }

    @Test(arguments: [false, true])
    func filtersOffKeepsStereoPreampsWhileTheDraftFIRAdvances(selectDuringWarmup: Bool) throws {
        let rate = 48_000.0
        var impulse = [Float](repeating: 0, count: 257)
        impulse[0] = 0.5
        impulse[256] = 0.25
        let source = EQConvolutionSource.impulseResponse(ImpulseResponseSource(sampleRate: rate, samples: impulse))
        let draft = EQProfile(
            name: "Stereo FIR", mode: .convolution, channelMode: .stereo, filters: [],
            leftPreampDB: -6.020_599_913, rightPreampDB: -12.041_199_826,
            leftConvolution: source, rightConvolution: source
        )
        let config = try EQRenderConfiguration.prepare(profile: draft, sampleRate: rate, channelCount: 2)
        var transition = RealtimeEQTransition(
            activeProcessor: EQProcessor(
                configuration: EQConfiguration(
                    profile: .flatParametric, sampleRate: rate, channelCount: 2
                )), maximumFrameCount: 257, channelCount: 2, sampleRate: rate,
            warmupSeconds: 0, blendSeconds: 4 / rate
        )
        var candidate: EQProcessor? = EQProcessor(renderConfiguration: config)
        let began = transition.beginProgrammeComparison(equalizedProcessor: &candidate)
        #expect(began)
        func render(_ frameCount: Int, input: Float = 0) -> [Float] {
            var samples = [Float](repeating: input, count: frameCount * 2)
            _ = transition.render(&samples, channels: 2)
            return samples
        }
        var warmup = PreparedConvolutionKernel.tapCount - 1
        while warmup > 0 {
            let frames = min(warmup, 257)
            _ = render(frames)
            warmup -= frames
        }
        if selectDuringWarmup {
            transition.setProgrammeComparisonSelection(.reference)
            _ = render(3)
        } else {
            _ = render(4)
            transition.setProgrammeComparisonSelection(.reference)
            let ramp = render(4, input: 0.25)
            let weights: [Float] = [0, 7.0 / 27, 20.0 / 27, 1]
            for (frame, weight) in weights.enumerated() {
                #expect(abs(ramp[2 * frame] - (1 + weight) * 0.0625) < 0.000_001)
                #expect(abs(ramp[2 * frame + 1] - (1 + weight) * 0.03125) < 0.000_001)
            }
        }
        #expect(render(1, input: 0.25) == [0.125, 0.0625])
        _ = render(251)
        transition.setProgrammeComparisonSelection(.equalized)
        _ = render(4)
        let tail = render(1)
        #expect(abs(tail[0] - 0.03125) < 0.000_001)
        #expect(abs(tail[1] - 0.015625) < 0.000_001)
    }

    @Test
    func programmeComparisonPublishesReadinessDuringSteadyStateRendering() {
        let sampleRate = 48_000.0
        let blockFrames = 4_800
        let active = EQProfile.flatParametric
        let equalized = EQProfile(
            name: "Equalized",
            mode: .parametric,
            filters: [EQFilter(kind: .peak, frequency: 1_000, gainDB: 6, q: 1)]
        )
        var transition = monoTransition(
            active, sampleRate: sampleRate, maximumFrames: blockFrames,
            warmupSeconds: 0, blendSeconds: Double(blockFrames) / sampleRate)
        var equalizedCandidate: EQProcessor? = monoProcessor(equalized, sampleRate: sampleRate)
        let didBegin = transition.beginProgrammeComparison(
            equalizedProcessor: &equalizedCandidate
        )
        #expect(didBegin)

        var lastResult = EQTransitionRenderResult()
        var lastOutputPeak: Float = 0
        for block in 0..<40 {
            var samples = (0..<blockFrames).map { frame in
                Float(
                    sin(
                        2 * Double.pi * 1_000
                            * Double(block * blockFrames + frame)
                            / sampleRate
                    )) * 0.1
            }
            lastResult = transition.render(&samples, channels: 1)
            lastOutputPeak = samples.map(abs).max() ?? 0
        }

        #expect(lastResult.programmeComparison.isActive)
        #expect(lastResult.programmeComparison.isReady)
        #expect(lastOutputPeak > 0.099)
        #expect(lastOutputPeak < 0.101)
    }

    @Test
    func renderConfigurationRejectsNonFinitePreamp() {
        let profile = EQProfile(
            name: "Invalid",
            mode: .parametric,
            preampDB: .nan,
            filters: []
        )

        let configuration = EQRenderConfiguration(
            profile: profile,
            sampleRate: 48_000,
            channelCount: 2
        )

        #expect(!configuration.isNumericallySafe)
    }

    @Test
    func profileDecoderDefaultsMissingStereoFieldsToLinked() throws {
        let json = """
            {
              "id": "00000000-0000-0000-0000-000000000001",
              "name": "Legacy",
              "mode": "parametric",
              "preampDB": 0,
              "filters": [],
              "isBypassed": false
            }
            """

        let profile = try ProfilePersistence.decoder.decode(EQProfile.self, from: Data(json.utf8))
        #expect(profile.channelMode == EQChannelMode.linked)
        #expect(profile.leftFilters == profile.filters)
        #expect(profile.rightFilters == profile.filters)
    }

    @Test
    func profileMappingUsesOutputUID() {
        let profile = EQProfile(name: "USB DAC", mode: .graphic31, filters: EQProfile.flatGraphic31.filters)
        let store = ProfileStore(
            profiles: [.flatParametric, profile],
            outputMappings: [OutputDeviceProfileMapping(outputDeviceUID: "dac-uid", profileID: profile.id)],
            fallbackProfileID: EQProfile.flatParametric.id
        )

        #expect(store.profile(forOutputUID: "dac-uid").id == profile.id)
        #expect(store.profile(forOutputUID: "other").name == "Flat")
    }

    @Test
    func profileStoreRepairRestoresDefaultsAndFallbackWhenProfilesAreEmpty() {
        var store = ProfileStore(profiles: [], fallbackProfileID: UUID())

        let summary = store.repairReferences()

        #expect(summary.restoredDefaultProfiles)
        #expect(summary.repairedFallbackProfileID)
        #expect(summary.didRepair)
        #expect(store.profiles == ProfileStore.defaultProfiles)
        #expect(store.fallbackProfileID == ProfileStore.defaultProfiles[0].id)
    }

    @Test
    func profileStoreRepairRemovesInvalidMappingsAndKeepsLastOutputUIDMapping() {
        let first = EQProfile(name: "First", mode: .parametric, filters: [])
        let second = EQProfile(name: "Second", mode: .parametric, filters: [])
        let missingProfileID = UUID()
        var store = ProfileStore(
            profiles: [first, second],
            outputMappings: [
                OutputDeviceProfileMapping(outputDeviceUID: "", profileID: first.id),
                OutputDeviceProfileMapping(outputDeviceUID: "dac", profileID: missingProfileID),
                OutputDeviceProfileMapping(outputDeviceUID: "dac", profileID: first.id),
                OutputDeviceProfileMapping(outputDeviceUID: "speaker", profileID: second.id),
                OutputDeviceProfileMapping(outputDeviceUID: "dac", profileID: second.id),
            ],
            fallbackProfileID: missingProfileID
        )

        let summary = store.repairReferences()

        #expect(summary.repairedFallbackProfileID)
        #expect(summary.removedOutputMappings == 2)
        #expect(summary.deduplicatedOutputMappings == 1)
        #expect(store.fallbackProfileID == first.id)
        #expect(
            store.outputMappings == [
                OutputDeviceProfileMapping(outputDeviceUID: "speaker", profileID: second.id),
                OutputDeviceProfileMapping(outputDeviceUID: "dac", profileID: second.id),
            ])
    }

    @Test
    func profileLookupFallsBackToFirstProfileThenFlatProfile() {
        let first = EQProfile(name: "First", mode: .parametric, filters: [])
        let storeWithBrokenFallback = ProfileStore(profiles: [first], fallbackProfileID: UUID())
        let emptyStore = ProfileStore(profiles: [], fallbackProfileID: UUID())

        #expect(storeWithBrokenFallback.profile(forOutputUID: nil).id == first.id)
        #expect(emptyStore.profile(forOutputUID: nil).id == EQProfile.flatParametric.id)
    }

    @Test
    func profileStoreRoundTripsThroughJSON() throws {
        let store = ProfileStore()
        let data = try ProfilePersistence.encode(store)
        let decoded = try ProfilePersistence.decode(data)

        #expect(decoded.profiles.count == store.profiles.count)
        #expect(decoded.outputMappings == store.outputMappings)
    }

    private var doubleGainProfile: EQProfile {
        EQProfile(name: "Double gain", mode: .parametric, preampDB: 6.020_599_913, filters: [])
    }

    private func monoProcessor(_ profile: EQProfile, sampleRate: Double) -> EQProcessor {
        EQProcessor(configuration: EQConfiguration(profile: profile, sampleRate: sampleRate, channelCount: 1))
    }

    private func monoTransition(
        _ profile: EQProfile, sampleRate: Double, maximumFrames: Int, warmupSeconds: Double, blendSeconds: Double
    ) -> RealtimeEQTransition {
        RealtimeEQTransition(
            activeProcessor: monoProcessor(profile, sampleRate: sampleRate),
            maximumFrameCount: maximumFrames, channelCount: 1, sampleRate: sampleRate,
            warmupSeconds: warmupSeconds, blendSeconds: blendSeconds
        )
    }

    private func compiledGainDB(_ curve: MagnitudeCurveSource, at frequency: Double, sampleRate: Double) throws
        -> Double
    {
        let impulse = try MinimumPhaseFIRCompiler.compile(
            points: curve.points, sampleRate: sampleRate,
            maximumUsableFrequency: EQRouteFrequencyPolicy.maximumUsableFrequency(sampleRate: sampleRate)
        )
        return impulseMagnitudeDB(samples: impulse, frequency: frequency, sampleRate: sampleRate)
    }

    private func testRecommendedPreampDB(
        profile: EQProfile,
        sampleRate: Double
    ) throws -> Double {
        try EQProfileAnalysis.recommendedPreampDB(
            profile: profile,
            sampleRate: sampleRate,
            cancellationCheck: {}
        )
    }

    private func makeStereoTestBlock(frameCount: Int, sampleRate: Double) -> [Float] {
        var samples = [Float](repeating: 0, count: frameCount * 2)
        for frame in 0..<frameCount {
            let time = Double(frame) / sampleRate
            samples[frame * 2] = Float(0.18 * sin(2 * Double.pi * 73 * time) + 0.07 * sin(2 * Double.pi * 1_007 * time))
            samples[frame * 2 + 1] = Float(
                0.16 * sin(2 * Double.pi * 211 * time) - 0.05 * sin(2 * Double.pi * 6_300 * time))
        }
        return samples
    }

    private func legacyProcessInterleaved(
        _ samples: inout [Float],
        profile: EQProfile,
        sampleRate: Double,
        channelCount: Int
    ) {
        let configuration = EQConfiguration(profile: profile, sampleRate: sampleRate, channelCount: channelCount)
        guard !configuration.isBypassed else {
            return
        }

        var states = configuration.channelConfigurations.map {
            Array(repeating: BiquadState(), count: $0.coefficients.count)
        }
        let channelCount = max(channelCount, 1)
        var sampleIndex = 0
        while sampleIndex < samples.count {
            for channel in 0..<min(channelCount, states.count) where sampleIndex + channel < samples.count {
                let channelConfiguration = configuration.channelConfigurations[channel]
                var value = samples[sampleIndex + channel] * channelConfiguration.preampLinearGain
                for filterIndex in channelConfiguration.coefficients.indices {
                    value = states[channel][filterIndex].process(
                        value, coefficients: channelConfiguration.coefficients[filterIndex])
                }
                samples[sampleIndex + channel] = legacySaturate(value)
            }
            sampleIndex += channelCount
        }
    }

    private func legacySaturate(_ value: Float) -> Float {
        guard value.isFinite else {
            return 0
        }

        let threshold: Float = 0.98
        if value > threshold {
            return threshold + (1 - threshold) * tanh((value - threshold) / (1 - threshold))
        }
        if value < -threshold {
            return -threshold + (1 - threshold) * tanh((value + threshold) / (1 - threshold))
        }
        return value
    }
}

private extension RealtimeEQTransition {
    mutating func render(_ samples: inout [Float], channels: Int) -> EQTransitionRenderResult {
        let frames = samples.count / channels
        var result = EQTransitionRenderResult()
        samples.withUnsafeMutableBufferPointer {
            result = processInterleavedWithDiagnostics($0, frameCount: frames, channelCount: channels)
        }
        return result
    }
}
