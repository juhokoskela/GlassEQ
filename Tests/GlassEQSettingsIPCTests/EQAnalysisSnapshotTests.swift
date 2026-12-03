import Foundation
import GlassEQCore
import Synchronization
import Testing
@testable import GlassEQSettingsUI

@Suite
struct EQAnalysisSnapshotTests {
    @Test(arguments: [16_000.0, 44_100, 48_000])
    func stereoGraphIncludesBothFilterCentersWithinTheRouteBounds(sampleRate: Double) async throws {
        let left = EQFilter(kind: .peak, frequency: 8_000, gainDB: -9, q: 8)
        let right = EQFilter(kind: .peak, frequency: 6_300, gainDB: 6, q: 5)
        let disabled = EQFilter(kind: .peak, frequency: right.frequency, gainDB: 12, q: 4, isEnabled: false)
        let profile = EQProfile(
            name: "Stereo correction", mode: .parametric, channelMode: .stereo, filters: [],
            leftFilters: [left], rightPreampDB: -2, rightFilters: [right, disabled])
        let analysis = try await EQAnalysisSnapshot.response(profile: profile, sampleRate: sampleRate)
        let frequencies = analysis.leftPoints.map(\.frequency)
        let ceiling = EQRouteFrequencyPolicy.maximumUsableFrequency(sampleRate: sampleRate)

        #expect(frequencies.first == 20)
        #expect(frequencies.last == ceiling)
        #expect(frequencies == Array(Set(frequencies)).sorted())
        #expect(frequencies == analysis.rightPoints.map(\.frequency))
        #expect(analysis.readout(at: 20) != nil)
        #expect(analysis.readout(at: ceiling) != nil)
        #expect(analysis.readout(at: ceiling.nextUp) == nil)
        for frequency in [left.frequency, right.frequency] {
            #expect(frequencies.contains(frequency) == (frequency <= ceiling))
            guard frequency <= ceiling else { continue }
            for (filter, preamp, points) in [(left, 0.0, analysis.leftPoints), (right, -2.0, analysis.rightPoints)] {
                let expected = FrequencyResponse.magnitudeDB(
                    for: [filter], preampDB: preamp, frequency: frequency, sampleRate: sampleRate)
                let plotted = try #require(EQAnalysisSnapshot.plottedGain(at: frequency, in: points))
                #expect(abs(plotted - expected) < 0.001)
            }
        }
    }

    @Test
    func bassReadoutTracksRenderedSamplesAtHighRates() async throws {
        let rate = 384_000.0
        let filter = EQFilter(kind: .peak, frequency: 32, gainDB: 9, q: 5)
        let profile = EQProfile(name: "Bass boost", mode: .parametric, filters: [filter])
        let analysis = try await EQAnalysisSnapshot.response(profile: profile, sampleRate: rate)
        let response = FrequencyResponse.points(for: profile.filters, preampDB: profile.preampDB, sampleRate: rate)
        #expect(analysis.linkedPoints.filter { $0.frequency != filter.frequency } == response)
        let plotted = try #require(EQAnalysisSnapshot.plottedGain(at: filter.frequency, in: analysis.linkedPoints))
        var processor = EQProcessor(
            renderConfiguration: try EQRenderConfiguration.prepare(profile: profile, sampleRate: rate, channelCount: 1))
        let period = (0..<Int(rate / filter.frequency)).map {
            Float(0.01 * sin(2 * .pi * filter.frequency * Double($0) / rate))
        }
        for _ in 0..<24 {
            for sample in period { _ = processor.processSample(sample, channel: 0) }
        }
        let inputEnergy = period.reduce(0.0) { $0 + Double($1) * Double($1) }
        let outputEnergy = period.reduce(0.0) { sum, input in
            let output = Double(processor.processSample(input, channel: 0))
            return sum + output * output
        }
        #expect(abs(plotted - 10 * log10(outputEnergy / inputEnergy)) < 0.15)
    }

    @Test
    func responseIsAvailableBeforeHeadroomAndPreampUpdatesKeepItPending() async throws {
        let profile = impulseResponseProfile(samples: [1, 0.5, -0.25])
        let response = try await EQAnalysisSnapshot.response(profile: profile, sampleRate: 48_000)
        #expect(!response.linkedPoints.isEmpty)
        #expect(response.recommendedPreampDB == nil)
        var quieter = profile
        quieter.preampDB = -6
        #expect(response.updatingPreamp(profile: quieter, sampleRate: 48_000)?.recommendedPreampDB == nil)
        let complete = try await response.analyzingHeadroom(profile: profile)
        #expect(complete.linkedPoints == response.linkedPoints)
        #expect(complete.recommendedPreampDB != nil)
        #expect(complete == (try await EQAnalysisSnapshot.analyze(profile: profile, sampleRate: 48_000)))
    }

    @Test
    func asynchronousAnalysisMatchesCoreReference() async throws {
        let sampleRate = 48_000.0
        let leftSource = EQConvolutionSource.impulseResponse(
            ImpulseResponseSource(
                sampleRate: sampleRate,
                samples: (0..<1_024).map { index in
                    Float(0.25 * sin(2 * Double.pi * Double(index) / 31))
                }
            ))
        let rightSource = EQConvolutionSource.impulseResponse(
            ImpulseResponseSource(
                sampleRate: sampleRate,
                samples: (0..<1_024).map { index in
                    Float(0.125 * cos(2 * Double.pi * Double(index) / 47))
                }
            ))
        let profile = EQProfile(
            name: "Stereo analysis",
            mode: .convolution,
            channelMode: .stereo,
            filters: [],
            leftPreampDB: -2,
            leftFilters: [],
            rightPreampDB: -4,
            rightFilters: [],
            leftConvolution: leftSource,
            rightConvolution: rightSource
        )

        let analysis = try await EQAnalysisSnapshot.analyze(
            profile: profile,
            sampleRate: sampleRate
        )

        #expect(
            analysis.signature
                == EQAnalysisSignature(
                    profile: profile,
                    sampleRate: sampleRate
                ))
        #expect(analysis.channelMode == .stereo)
        #expect(
            analysis.recommendedPreampDB
                == (try EQProfileAnalysis.recommendedPreampDB(
                    profile: profile,
                    sampleRate: sampleRate,
                    cancellationCheck: {}
                )))
        #expect(
            analysis.maximumUsableFrequency
                == EQRouteFrequencyPolicy.maximumUsableFrequency(
                    sampleRate: sampleRate
                ))
        #expect(
            analysis.inactiveEnabledFilterCount
                == EQRouteFrequencyPolicy.inactiveEnabledFilterCount(
                    profile: profile,
                    sampleRate: sampleRate
                ))
        #expect(analysis.linkedPoints.isEmpty)
        #expect(
            analysis.leftPoints
                == FrequencyResponse.points(
                    for: leftSource,
                    preampDB: profile.leftPreampDB,
                    sampleRate: sampleRate,
                    cancellationCheck: {}
                ))
        #expect(
            analysis.rightPoints
                == FrequencyResponse.points(
                    for: rightSource,
                    preampDB: profile.rightPreampDB,
                    sampleRate: sampleRate,
                    cancellationCheck: {}
                ))
    }

    @Test
    func preCancelledAnalysisStopsBeforeInspectingImpulseResponse() async {
        let checkCount = Mutex(0)
        let start = AnalysisPause()
        let profile = impulseResponseProfile(samples: [1])
        let task = Task {
            start.wait()
            return try await EQAnalysisSnapshot.analyze(
                profile: profile,
                sampleRate: 48_000,
                cancellationCheck: {
                    checkCount.withLock { $0 += 1 }
                    try Task.checkCancellation()
                }
            )
        }

        await start.waitUntilReached()
        task.cancel()
        start.resume()

        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(checkCount.withLock { $0 } == 1)
    }

    @Test
    func cancellationStopsImpulseResponseDFTWithinOneChunk() async {
        let checkCount = Mutex(0)
        let pause = AnalysisPause()
        let samples = (0..<4_096).map { index in
            Float(sin(2 * Double.pi * Double(index) / 29))
        }
        let profile = impulseResponseProfile(samples: samples)
        let task = Task {
            try await EQAnalysisSnapshot.analyze(
                profile: profile,
                sampleRate: 48_000,
                cancellationCheck: {
                    let count = checkCount.withLock { count in
                        count += 1
                        return count
                    }
                    if count == 10 {
                        pause.wait()
                    }
                    try Task.checkCancellation()
                }
            )
        }

        await pause.waitUntilReached()
        task.cancel()
        pause.resume()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(checkCount.withLock { $0 } == 10)
    }

    @Test
    func preampOnlyUpdateReusesPreparedImpulseResponseAnalysis() async throws {
        let profile = impulseResponseProfile(
            samples: (0..<1_024).map { index in
                Float(0.2 * sin(2 * Double.pi * Double(index) / 37))
            })
        let analysis = try await EQAnalysisSnapshot.analyze(
            profile: profile,
            sampleRate: 48_000
        )
        var updatedProfile = profile
        updatedProfile.preampDB = -7.25

        let updated = try #require(
            analysis.updatingPreamp(
                profile: updatedProfile,
                sampleRate: 48_000
            ))
        let reference = try await EQAnalysisSnapshot.analyze(
            profile: updatedProfile,
            sampleRate: 48_000
        )

        #expect(updated == reference)
    }

    @Test
    func preampUpdateRejectsChangedResponseContent() async throws {
        let profile = impulseResponseProfile(samples: [1, 0.5])
        let analysis = try await EQAnalysisSnapshot.analyze(
            profile: profile,
            sampleRate: 48_000
        )
        var changedProfile = profile
        changedProfile.convolution = .impulseResponse(
            ImpulseResponseSource(
                sampleRate: 48_000,
                samples: [1, 0.25]
            ))

        #expect(
            analysis.updatingPreamp(
                profile: changedProfile,
                sampleRate: 48_000
            ) == nil)
    }

}

func impulseResponseProfile(_ name: String = "Impulse response analysis", samples: [Float]) -> EQProfile {
    EQProfile(
        name: name, mode: .convolution, filters: [],
        convolution: .impulseResponse(.init(sampleRate: 48_000, samples: samples))
    )
}

private final class AnalysisPause: Sendable {
    private struct State {
        var isWaiting = false
        var continuation: CheckedContinuation<Void, Never>?
    }

    private let state = Mutex(State())
    private let release = DispatchSemaphore(value: 0)

    func wait() {
        let continuation = state.withLock { state in
            state.isWaiting = true
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume()
        release.wait()
    }

    func waitUntilReached() async {
        await withCheckedContinuation { continuation in
            let shouldResume = state.withLock { state in
                guard !state.isWaiting else {
                    return true
                }
                state.continuation = continuation
                return false
            }
            if shouldResume {
                continuation.resume()
            }
        }
    }

    func resume() {
        release.signal()
    }
}
