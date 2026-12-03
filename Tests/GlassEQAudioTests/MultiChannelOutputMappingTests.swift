import CoreAudio
@testable import GlassEQAudio
import GlassEQCore
import Testing

@Suite
struct MultiChannelOutputMappingTests {
    @Test
    func playbackStereoPairNormalizesPreferredChannels() {
        #expect(SystemTapAudioEngine.playbackStereoPair(preferredChannels: nil, outputChannelCount: 6) == (0, 1))
        #expect(SystemTapAudioEngine.playbackStereoPair(preferredChannels: (1, 2), outputChannelCount: 6) == (0, 1))
        #expect(SystemTapAudioEngine.playbackStereoPair(preferredChannels: (3, 4), outputChannelCount: 6) == (2, 3))
        #expect(SystemTapAudioEngine.playbackStereoPair(preferredChannels: (0, 0), outputChannelCount: 6) == (0, 1))
        #expect(SystemTapAudioEngine.playbackStereoPair(preferredChannels: (7, 8), outputChannelCount: 6) == (0, 1))
        #expect(SystemTapAudioEngine.playbackStereoPair(preferredChannels: (3, 3), outputChannelCount: 6) == (0, 1))
        #expect(SystemTapAudioEngine.playbackStereoPair(preferredChannels: (2, 1), outputChannelCount: 2) == (1, 0))
        #expect(SystemTapAudioEngine.playbackStereoPair(preferredChannels: (3, 4), outputChannelCount: 1) == (0, 0))
        #expect(SystemTapAudioEngine.playbackStereoPair(preferredChannels: nil, outputChannelCount: 1) == (0, 0))
    }

    @Test(arguments: [
        ([2], (0, 1), 0),
        ([2, 2, 2], (2, 3), 1),
        ([2, 2, 1], (4, 4), 2),
    ])
    func deviceTapUsesStreamContainingBothPlaybackChannels(streams: [Int], channels: (Int, Int), index: Int) {
        #expect(
            SystemTapAudioEngine.tapOutputStreamIndex(streamChannelCounts: streams, playbackChannels: channels) == index
        )
    }

    @Test(arguments: [
        ([2, 2, 2], (1, 2)),
        ([2, 0, 2], (0, 1)),
        ([], (0, 1)),
        ([6], (2, 3)),
    ])
    func deviceTapRejectsPlaybackChannelsThatCannotShareAStream(streams: [Int], channels: (Int, Int)) {
        #expect(
            SystemTapAudioEngine.tapOutputStreamIndex(streamChannelCounts: streams, playbackChannels: channels) == nil)
    }

    @Test(arguments: [
        ((0, 1), (0, 1)),
        ((2, 3), (2, 3)),
        ((255, 255), (255, 255)),
        ((-5, 999), (0, 255)),
    ])
    func playbackChannelPairEncodingRoundTripsAndClamps(input: (Int, Int), expected: (Int, Int)) {
        let encoded = SystemTapAudioEngine.encodedPlaybackChannelPair(left: input.0, right: input.1)
        #expect(SystemTapAudioEngine.decodedPlaybackChannelPair(encoded) == expected)
    }

    @Test(
        arguments: [
            ([1, 2, 3, 4], 2, [6], 3, 1, 2, (0, 1), [[-1, -1, -1, -1, -1, -1, 1, 2, 0, 0, 0, 0, 3, 4, 0, 0, 0, 0]]),
            ([1, 2, 3, 4], 2, [6], 2, 0, 2, (2, 3), [[0, 0, 1, 2, 0, 0, 0, 0, 3, 4, 0, 0]]),
            ([1, 2, 3, 4], 2, [2, 2, 2], 2, 0, 2, (2, 3), [[0, 0, 0, 0], [1, 2, 3, 4], [0, 0, 0, 0]]),
            ([1, 2, 3, 4], 2, [2, 2, 2], 2, 0, 2, (1, 2), [[0, 1, 0, 3], [2, 0, 4, 0], [0, 0, 0, 0]]),
            ([5, 6], 1, [6], 2, 0, 2, (2, 3), [[0, 0, 5, 5, 0, 0, 0, 0, 6, 6, 0, 0]]),
            ([1, 2, 3, 4], 2, [2, 2], 2, 0, 2, (4, 5), [[0, 0, 0, 0], [0, 0, 0, 0]]),
            ([1, 2, 3, 4], 2, [2], 2, 0, 2, (1, 0), [[2, 1, 4, 3]]),
            ([1, 2, 3, 4], 2, [2], 2, 0, 2, (0, 1), [[1, 2, 3, 4]]),
        ] as [([Float], Int, [Int], Int, Int, Int, (Int, Int), [[Float]])])
    func mappedCopyRoutesStereoAndMonoSourcesAcrossLayouts(
        source: [Float], sourceChannels: Int, layout: [Int], frames: Int,
        offset: Int, frameCount: Int, pair: (Int, Int), expected: [[Float]]
    ) {
        let written = mappedCopy(
            source: source, sourceChannelCount: sourceChannels, channelLayout: layout,
            frames: frames, destinationFrameOffset: offset, frameCount: frameCount, pair: pair
        )
        #expect(written == expected)
    }

    @Test
    func chunkedMappedWritesTileWithoutOverwritingEachOther() {
        let written = withMappedBuffers(channelLayout: [6], frames: 4) { buffers in
            for (offset, chunk) in [(0, [Float]([1, 2, 3, 4])), (2, [5, 6, 7, 8])] {
                chunk.withUnsafeBufferPointer { source in
                    SystemTapAudioEngine.copyInterleavedSamples(
                        source, sourceFrameOffset: 0, destinationFrameOffset: offset,
                        frameCount: 2, sourceChannelCount: 2,
                        destinationLeftChannel: 0, destinationRightChannel: 1, to: buffers
                    )
                }
            }
        }

        #expect(
            written == [
                [
                    1, 2, 0, 0, 0, 0,
                    3, 4, 0, 0, 0, 0,
                    5, 6, 0, 0, 0, 0,
                    7, 8, 0, 0, 0, 0,
                ]
            ])
    }

    @Test
    func tapInputOffsetsAccountForBothProcessTaps() throws {
        let duplexOffsets = try #require(
            SystemTapAudioEngine.tapInputChannelOffsets(
                physicalInputChannelCount: 2,
                aggregateInputChannelCount: 6,
                mainTapChannelCount: 2,
                systemSoundTapChannelCount: 2
            ))
        let outputOnlyOffsets = try #require(
            SystemTapAudioEngine.tapInputChannelOffsets(
                physicalInputChannelCount: 0,
                aggregateInputChannelCount: 4,
                mainTapChannelCount: 2,
                systemSoundTapChannelCount: 2
            ))
        let reorderedOffsets = try #require(
            SystemTapAudioEngine.tapInputChannelOffsets(
                physicalInputChannelCount: 2,
                aggregateInputChannelCount: 6,
                mainTapChannelCount: 2,
                systemSoundTapChannelCount: 2,
                mainTapIndex: 1,
                systemSoundTapIndex: 0
            ))

        #expect(duplexOffsets.main == 2)
        #expect(duplexOffsets.systemSounds == 4)
        #expect(outputOnlyOffsets.main == 0)
        #expect(outputOnlyOffsets.systemSounds == 2)
        #expect(reorderedOffsets.main == 4)
        #expect(reorderedOffsets.systemSounds == 2)
        #expect(
            SystemTapAudioEngine.tapInputChannelOffsets(
                physicalInputChannelCount: 2,
                aggregateInputChannelCount: 5,
                mainTapChannelCount: 2,
                systemSoundTapChannelCount: 1
            ) == nil)
        #expect(
            SystemTapAudioEngine.tapInputChannelOffsets(
                physicalInputChannelCount: 2,
                aggregateInputChannelCount: 6,
                mainTapChannelCount: 2,
                systemSoundTapChannelCount: 2,
                mainTapIndex: 0,
                systemSoundTapIndex: 0
            ) == nil)
    }

    @Test(arguments: [
        ([2, 2], 2, 2, [UInt32(0), 1]),
        ([2], 0, 2, [1]),
        ([2, 2, 2], 2, 4, [0, 1, 1]),
    ])
    func inputStreamUsageEnablesOnlyTapStreams(streams: [Int], offset: Int, channels: Int, usage: [UInt32]) {
        #expect(
            SystemTapAudioEngine.inputStreamUsage(
                streamChannelCounts: streams, tapChannelOffset: offset, tapChannelCount: channels) == usage)
    }

    @Test(arguments: [
        ([4], 2, 2),
        ([2, 2], 2, 1),
        ([2, 0, 2], 2, 2),
    ])
    func inputStreamUsageRejectsLayoutsThatCannotIsolateTheTap(streams: [Int], offset: Int, channels: Int) {
        #expect(
            SystemTapAudioEngine.inputStreamUsage(
                streamChannelCounts: streams, tapChannelOffset: offset, tapChannelCount: channels) == nil)
    }

    @Test
    func physicalFirstTapLayoutWaitRetriesUntilDelayedTapStreamsPublish() throws {
        var snapshots: [[Int]] = [[], [], [2], [2, 2]]
        let probe = TapLayoutProbe()

        let usage = try probe.wait(physicalChannels: 0, timeout: .milliseconds(100)) {
            snapshots.removeFirst()
        }

        #expect(usage == [1, 1])
        #expect(probe.sleepCount == 3)
        #expect(snapshots.isEmpty)
    }

    @Test
    func physicalFirstTapLayoutWaitHandlesDuplexAndTransientReadErrors() throws {
        var sequence: [Result<[Int], CoreAudioError>] = [
            .success([2]),
            .failure(CoreAudioError(operation: "stream configuration", status: kAudioHardwareBadObjectError)),
            .success([2, 2]),
            .success([2, 2, 2]),
        ]
        let probe = TapLayoutProbe()

        let usage = try probe.wait(physicalChannels: 2, timeout: .milliseconds(100)) {
            try sequence.removeFirst().get()
        }

        #expect(usage == [0, 1, 1])
        #expect(sequence.isEmpty)
    }

    @Test
    func physicalFirstTapLayoutWaitThrowsLayoutMismatchWhenStreamsNeverMatch() {
        var attempts = 0
        let probe = TapLayoutProbe()
        let error = #expect(throws: (any Error).self) {
            _ = try probe.wait(physicalChannels: 0, timeout: .milliseconds(3)) {
                attempts += 1
                if attempts == 1 {
                    throw CoreAudioError(operation: "transient", status: kAudioHardwareNotRunningError)
                }
                return []
            }
        }
        #expect(
            error?.localizedDescription
                == "The live aggregate tap layout does not match the prepared audio runtime.")
        #expect(attempts == 4)
    }

    @Test
    func physicalFirstTapLayoutWaitRethrowsPersistentReadErrorOnTimeout() {
        let probe = TapLayoutProbe()
        let expectedError = CoreAudioError(
            operation: "AudioObjectGetPropertyData(stream configuration)",
            status: kAudioHardwareBadObjectError
        )
        let error = #expect(throws: CoreAudioError.self) {
            _ = try probe.wait(physicalChannels: 0, timeout: .milliseconds(2)) {
                throw expectedError
            }
        }
        #expect(error?.status == expectedError.status)
        #expect(error?.operation == expectedError.operation)
    }

    @Test
    func physicalFirstTapLayoutWaitStopsImmediatelyOnCancellation() async {
        let readCount = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            var reads = 0
            #expect(throws: CancellationError.self) {
                _ = try TapLayoutProbe().wait(physicalChannels: 0, timeout: .seconds(1)) {
                    reads += 1
                    return []
                }
            }
            return reads
        }.value
        #expect(readCount == 0)
    }

    @Test
    func aggregateInputCopySkipsPhysicalInputChannels() {
        let interleaved = copiedInput(
            input: [
                10, 11, 1, 2,
                12, 13, 3, 4,
            ],
            inputChannelLayout: [4],
            frameCount: 2,
            channelCount: 2,
            sourceChannelOffset: 2
        )
        let split = copiedInput(
            input: [
                10, 11, 12, 13,
                1, 2, 3, 4,
            ],
            inputChannelLayout: [2, 2],
            frameCount: 2,
            channelCount: 2,
            sourceChannelOffset: 2
        )

        #expect(interleaved == [1, 2, 3, 4])
        #expect(split == [1, 2, 3, 4])
    }

    @Test
    func systemSoundInputIsMixedWithPerChannelPreamp() {
        let result = mixedInput(
            input: [
                10, 11, 12, 13,
                20, 21, 22, 23,
                0.4, -0.4, 0.2, -0.2,
            ],
            inputChannelLayout: [2, 2, 2],
            samples: [0.1, -0.2, 0.3, -0.4],
            frameCount: 2,
            channelCount: 2,
            sourceChannelOffset: 4,
            preampGains: (left: 0.5, right: 0.25)
        )

        #expect(abs(result.samples[0] - 0.3) < 0.000_001)
        #expect(abs(result.samples[1] + 0.3) < 0.000_001)
        #expect(abs(result.samples[2] - 0.4) < 0.000_001)
        #expect(abs(result.samples[3] + 0.45) < 0.000_001)
        #expect(result.saturated == 0)
    }

    @Test(arguments: [false, true])
    func systemSoundOnsetUsesOnlyPresentAlertChannels(planar: Bool) {
        // The alert tap is between the physical stream and programme tap in this layout.
        let layout = planar ? [2, 1, 1, 2] : [2, 2, 2]
        _ = withMappedBuffers(channelLayout: layout, frames: 3, prefill: 1) { buffers in
            let left = buffers[1]
            let rightIndex = planar ? 2 : 1
            let right = buffers[rightIndex]
            let dry: [Float] = [1, -1, -0.0, 0, -0.5, 0.5]
            func mix() -> ([UInt32], UInt64) {
                var samples = dry
                let saturated = samples.withUnsafeMutableBufferPointer {
                    SystemTapAudioEngine.mixInputSamples(
                        from: buffers, into: $0, frameCount: 3, channelCount: 2,
                        sourceChannelOffset: 2, preampGains: (left: 0.5, right: 0.25)
                    )
                }
                return (samples.map(\.bitPattern), saturated)
            }

            buffers[1].mData = nil
            buffers[rightIndex].mData = nil
            #expect(mix() == (dry.map(\.bitPattern), 0))

            if planar {
                buffers[rightIndex] = right
                // HAL can supply one side, with fewer frames than the programme.
                buffers[rightIndex].mDataByteSize = UInt32(2 * MemoryLayout<Float>.stride)
                let expected: [Float] = [1, -0.75, -0.0, 0.25, -0.5, 0.5]
                #expect(mix() == (expected.map(\.bitPattern), 0))
                buffers[rightIndex] = right
            }
            buffers[1] = left
            let audible = mix()
            #expect(audible.1 == 1)
            #expect(audible.0 == [Float(1), -0.75, 0.5, 0.25, 0, 0.75].map(\.bitPattern))

            for index in 1...rightIndex {
                buffers[index].mData?.initializeMemory(
                    as: Float.self, repeating: 0, count: Int(buffers[index].mDataByteSize) / MemoryLayout<Float>.stride
                )
            }
            #expect(mix() == (dry.map(\.bitPattern), 0))
        }
    }

    @Test
    func shortAlertBuffersLeaveRemainingProgrammeFramesAudible() throws {
        let frames = 256
        let runtime = SystemTapAudioEngine.AudioRuntime(
            renderConfiguration: try .prepare(profile: .flatParametric, sampleRate: 48_000, channelCount: 2),
            inputChannelOffset: 0, systemSoundInputChannelOffset: 2,
            expectedCallbackFrames: frames, maxCallbackFrames: frames
        )
        runtime.setOutputMuted(false)
        _ = withMappedBuffers(channelLayout: [2, 1, 1], frames: frames, prefill: 0.25) { input in
            let output = withMappedBuffers(channelLayout: [2], frames: frames) { buffers in
                func render() {
                    runtime.render(
                        inputData: UnsafePointer(input.unsafeMutablePointer), inputTime: AudioTimeStamp(),
                        outputData: buffers.unsafeMutablePointer, outputTime: AudioTimeStamp()
                    )
                }
                render()  // Finish the activation fade.
                input[1].mDataByteSize = UInt32(2 * MemoryLayout<Float>.stride)
                input[2].mDataByteSize = UInt32(3 * MemoryLayout<Float>.stride)
                render()
            }
            var expected = Array(repeating: Float(0.25), count: 2 * frames)
            expected.replaceSubrange(0..<6, with: [0.5, 0.5, 0.5, 0.5, 0.25, 0.5])
            #expect(output == [expected])
        }
        let metrics = runtime.snapshotMetrics()
        #expect(metrics.playedFrames == UInt64(2 * frames))
        #expect(metrics.capturedFrames == metrics.playedFrames)
        #expect(metrics.playbackUnderrunFrames == 0)
    }

    @Test
    func systemSoundMixSmoothlyLimitsOverload() {
        let result = mixedInput(
            input: [1, -1],
            inputChannelLayout: [2],
            samples: [0.5, -0.5],
            frameCount: 1,
            channelCount: 2,
            sourceChannelOffset: 0,
            preampGains: (left: 1, right: 1)
        )

        #expect(result.samples[0] > 0.98 && result.samples[0] <= 1)
        #expect(result.samples[1] < -0.98 && result.samples[1] >= -1)
        #expect(result.saturated == 2)
    }

    @Test
    func systemSoundPreampFollowsWholeBankTransitionRamp() {
        let result = mixedInput(
            input: [
                0.1, 0.1,
                0.1, 0.1,
                0.1, 0.1,
                0.1, 0.1,
            ],
            inputChannelLayout: [2],
            samples: [Float](repeating: 0, count: 8),
            frameCount: 4,
            channelCount: 2,
            sourceChannelOffset: 0,
            preampGains: (left: 1, right: 1),
            incomingPreampGains: (left: 2, right: 3),
            transition: EQTransitionRenderResult(
                blendStartFrame: 0,
                blendFrameCount: 4
            )
        )

        #expect(abs(result.samples[0] - 0.1) < 0.000_001)
        #expect(abs(result.samples[1] - 0.1) < 0.000_001)
        #expect(result.samples[2] > result.samples[0])
        #expect(result.samples[4] > result.samples[2])
        #expect(abs(result.samples[6] - 0.2) < 0.000_001)
        #expect(abs(result.samples[7] - 0.3) < 0.000_001)
        #expect(result.saturated == 0)
    }

    @Test(arguments: [12.0, 60.0, 120.0])
    func systemSoundFadeReachesTheSettledGainOnBothChannels(decibels: Double) {
        let high = Float(pow(10, decibels / 20))
        let low = Float(pow(10, -decibels / 20))
        let input: Float = 0.5 / high
        let target = (left: low, right: high)
        let settled = mixedInput(
            input: [input, input], inputChannelLayout: [2], samples: [0, 0],
            frameCount: 1, channelCount: 2, sourceChannelOffset: 0, preampGains: target
        )
        let crossing = mixedInput(
            input: Array(repeating: input, count: 10), inputChannelLayout: [2],
            samples: Array(repeating: 0, count: 10), frameCount: 5, channelCount: 2, sourceChannelOffset: 0,
            preampGains: (left: high, right: low), incomingPreampGains: target,
            transition: EQTransitionRenderResult(blendStartFrame: -1, blendFrameCount: 3)
        )
        #expect(Array(crossing.samples[..<4]) == [input * high, input * low, input * high, input * low])
        let midpoint = Float((Double(high) + Double(low)) * 0.5) * input
        #expect(abs(crossing.samples[4] - midpoint) <= midpoint.ulp)
        #expect(abs(crossing.samples[5] - midpoint) <= midpoint.ulp)
        #expect(Array(crossing.samples[6...]) == settled.samples + settled.samples)
        #expect(crossing.saturated == 0)
    }

    @Test(arguments: [nil, 0, 1] as [Int?])
    func comparisonRendersTheLatestDraftAndBranch(framesIntoSavedReturn: Int?) throws {
        let rate = 16_000.0
        let saved = try EQRenderConfiguration.prepare(profile: .flatParametric, sampleRate: rate, channelCount: 2)
        let runtime = SystemTapAudioEngine.AudioRuntime(
            renderConfiguration: saved, inputChannelOffset: 0, systemSoundInputChannelOffset: 2,
            expectedCallbackFrames: 1_024, maxCallbackFrames: 1_024)
        runtime.setOutputMuted(false)

        func comparison(_ gain: Double) throws -> EQRenderConfiguration {
            try .prepare(
                profile: EQProfile(
                    name: "Filters off", mode: .parametric, preampDB: gain,
                    filters: [.init(kind: .highPass, frequency: 1_000)]), sampleRate: rate, channelCount: 2)
        }
        func render(_ frames: Int) -> [Float] {
            var lastFrame: [Float] = []
            _ = withMappedBuffers(channelLayout: [2, 2], frames: frames, prefill: 0.25) { input in
                let output = withMappedBuffers(channelLayout: [2], frames: frames) { buffers in
                    runtime.render(
                        inputData: UnsafePointer(input.unsafeMutablePointer), inputTime: AudioTimeStamp(),
                        outputData: buffers.unsafeMutablePointer, outputTime: AudioTimeStamp())
                }
                lastFrame = Array(output[0].suffix(2))
            }
            return lastFrame
        }

        var adoptedReturn: DSPTransitionProgress.Target?
        if let framesIntoSavedReturn {
            let first = runtime.publishPendingDSPConfig(try comparison(-12), for: .compare)
            _ = render(1_024)
            #expect(runtime.dspTransitionProgress().hasCompleted(first))
            runtime.setProgrammeComparisonSelection(.reference)
            _ = render(160)
            let savedTarget = runtime.publishPendingDSPConfig(saved, for: .restore)
            if framesIntoSavedReturn > 0 {
                _ = render(framesIntoSavedReturn)
                adoptedReturn = savedTarget
            }
        }

        let newest = runtime.publishPendingDSPConfig(try comparison(-6), for: .compare)
        runtime.setProgrammeComparisonSelection(.reference)
        var settled = render(1_024)
        if let adoptedReturn {
            let progress = runtime.dspTransitionProgress()
            #expect(progress.hasCompleted(adoptedReturn))
            #expect(!progress.hasCompleted(newest))
            settled = render(1_024)
        }
        #expect(runtime.dspTransitionProgress().hasCompleted(newest))
        #expect(runtime.snapshotProgrammeComparison().isActive)
        let referenceAndAlert = Float(pow(10, -6.0 / 20)) * 0.5
        #expect(settled == [referenceAndAlert, referenceAndAlert])
    }

    @Test(arguments: [0, 1, 2_560, 16_383, 16_384])
    func closingAnUnheardImpulseAuditionKeepsProgrammeAndAlertsOnTheSavedProfile(framesBeforeClose: Int) throws {
        let rate = 48_000.0
        let saved = try EQRenderConfiguration.prepare(profile: .flatParametric, sampleRate: rate, channelCount: 2)
        let draft = EQProfile(
            name: "Boosted IR", mode: .convolution, preampDB: 6.020_599_913, filters: [],
            convolution: .impulseResponse(.init(sampleRate: rate, samples: [2])))
        let prepared = try EQRenderConfiguration.prepare(profile: draft, sampleRate: rate, channelCount: 2)
        let runtime = SystemTapAudioEngine.AudioRuntime(
            renderConfiguration: saved, inputChannelOffset: 0, systemSoundInputChannelOffset: 2,
            expectedCallbackFrames: 128, maxCallbackFrames: 480)
        runtime.setOutputMuted(false)

        func render(_ count: Int) -> [Float] { renderProgrammeAndAlerts(count, runtime: runtime) }
        try #require(render(1_024).last == 0.25)
        let unheard = runtime.publishPendingDSPConfig(prepared, for: .compare)
        #expect(render(framesBeforeClose).allSatisfy { $0 == 0.25 })
        #expect(!runtime.dspTransitionProgress().hasCompleted(unheard))
        let restore = runtime.publishPendingDSPConfig(saved, for: .restore)
        #expect(render(1_440).allSatisfy { $0 == 0.25 })
        #expect(runtime.dspTransitionProgress().hasCompleted(restore))
        #expect(!runtime.snapshotProgrammeComparison().isActive)
        runtime.drainDSPConfigBoxes()
        #expect(render(16).allSatisfy { $0 == 0.25 })
    }

    @Test
    func aNewComparisonWaitsForItsOwnLoudnessMatchWhileTheSavedBankWarms() throws {
        let rate = 16_000.0
        let flat = try EQRenderConfiguration.prepare(profile: .flatParametric, sampleRate: rate, channelCount: 2)
        let saved = try EQRenderConfiguration.prepare(
            profile: EQProfile(
                name: "Saved IR", mode: .convolution, filters: [],
                convolution: .impulseResponse(.init(sampleRate: rate, samples: [1]))),
            sampleRate: rate, channelCount: 2)
        let runtime = SystemTapAudioEngine.AudioRuntime(
            renderConfiguration: saved, inputChannelOffset: 0, systemSoundInputChannelOffset: 2,
            expectedCallbackFrames: 128, maxCallbackFrames: 128)
        runtime.setOutputMuted(false)
        func renderTone(blocks: Int) {
            for _ in 0..<blocks {
                _ = withMappedBuffers(channelLayout: [2, 2], frames: 128, prefill: 0) { input in
                    let programme = input[0].mData!.assumingMemoryBound(to: Float.self)
                    for frame in 0..<128 {
                        let sample = Float(0.125 * sin(Double(frame) * .pi / 8))
                        programme[frame * 2] = sample
                        programme[frame * 2 + 1] = sample
                    }
                    _ = withMappedBuffers(channelLayout: [2], frames: 128) { output in
                        runtime.render(
                            inputData: UnsafePointer(input.unsafeMutablePointer), inputTime: AudioTimeStamp(),
                            outputData: output.unsafeMutablePointer, outputTime: AudioTimeStamp())
                    }
                }
            }
        }
        let first = runtime.publishPendingDSPConfig(flat, for: .compare)
        renderTone(blocks: 512)
        try #require(runtime.dspTransitionProgress().hasCompleted(first))
        try #require(runtime.snapshotProgrammeComparison().isReady)
        let restore = runtime.publishPendingDSPConfig(saved, for: .restore)
        #expect(!runtime.snapshotProgrammeComparison().isReady)
        renderTone(blocks: 1)
        let next = runtime.publishPendingDSPConfig(flat, for: .compare)
        runtime.setProgrammeComparisonSelection(.reference)
        renderTone(blocks: 13)
        #expect(runtime.dspTransitionProgress().hasCompleted(first))
        #expect(!runtime.dspTransitionProgress().hasCompleted(restore))
        #expect(!runtime.snapshotProgrammeComparison().isReady)
        #expect(runtime.snapshotProgrammeComparison().selection == .reference)
        renderTone(blocks: 640)
        #expect(runtime.dspTransitionProgress().hasCompleted(next))
        #expect(runtime.snapshotProgrammeComparison().isReady)
        #expect(runtime.snapshotProgrammeComparison().selection == .reference)
    }

    enum FiltersOffExit: CaseIterable { case done, doneAfterEarlierApply, applySaved, applyDraft }

    @Test(
        arguments: FiltersOffExit.allCases,
        [2_560, 16_383 + 240, 16_383 + 479].flatMap { frames in
            [[16], [17, 255, 1, 257, 480]].map { (frames, $0) }
        })
    func leavingFiltersOffDuringEntryUsesTheRequestedBank(
        exit: FiltersOffExit, schedule: (Int, [Int])
    ) throws {
        let (entryFrames, chunks) = schedule
        let rate = 48_000.0
        let draft = try EQRenderConfiguration.prepare(
            profile: EQProfile(
                name: "Gain IR", mode: .convolution, filters: [],
                convolution: .impulseResponse(.init(sampleRate: rate, samples: [0.25]))),
            sampleRate: rate, channelCount: 2)
        let flat = try EQRenderConfiguration.prepare(profile: .flatParametric, sampleRate: rate, channelCount: 2)
        let restoring = exit == .done || exit == .doneAfterEarlierApply
        let saved = exit == .applyDraft ? flat : draft
        let runtime = SystemTapAudioEngine.AudioRuntime(
            renderConfiguration: saved, inputChannelOffset: 0, systemSoundInputChannelOffset: 2,
            expectedCallbackFrames: 128, maxCallbackFrames: 480)
        runtime.setOutputMuted(false)
        func render(_ count: Int) -> [Float] { renderProgrammeAndAlerts(count, runtime: runtime, chunks: chunks) }
        let equalized: Float = 0.125 * 0.25 + 0.125
        let filtersOff: Float = 0.25
        let savedLevel = exit == .applyDraft ? filtersOff : equalized
        try #require(render(1_024).last == savedLevel)
        if exit == .doneAfterEarlierApply {
            runtime.publishPendingDSPConfig(draft, for: .compare)
            _ = render(1)
            runtime.publishPendingDSPConfig(draft)
        }
        runtime.publishPendingDSPConfig(draft, for: .compare)
        runtime.setProgrammeComparisonSelection(.reference)
        _ = render(entryFrames)
        let target = runtime.publishPendingDSPConfig(draft, for: restoring ? .restore : .activate)

        let warmup = 16_383
        let fade = 480
        let fadeStart = entryFrames - warmup
        let heard = fadeStart > 1
        let framesToApply = max(-fadeStart, 0) + fade
        let rendered = render(framesToApply)
        var maximumError: Float = 0
        for frame in 0..<framesToApply {
            let bankWeight: Float
            let branchWeight: Float
            if restoring {
                bankWeight = heard ? EQTransitionRenderResult.blendWeight(frame: fadeStart - 1 - frame, count: fade) : 0
                branchWeight = 1
            } else {
                bankWeight = EQTransitionRenderResult.blendWeight(frame: fadeStart + frame, count: fade)
                branchWeight = heard ? 1 - EQTransitionRenderResult.blendWeight(frame: frame, count: fade) : 0
            }
            let incoming = equalized + (filtersOff - equalized) * branchWeight
            let expected = savedLevel + (incoming - savedLevel) * bankWeight
            for sample in rendered[frame * 2..<frame * 2 + 2] {
                maximumError = max(maximumError, abs(sample - expected))
            }
        }
        #expect(maximumError < 0.000_001)
        if !restoring { #expect(runtime.dspTransitionProgress().hasCompleted(target)) }
        // Cover the whole former second warm-up, during which a cancelled Filters off could play.
        #expect(render(warmup + 2 * fade).allSatisfy { $0 == equalized })
        #expect(runtime.dspTransitionProgress().hasCompleted(target))
        #expect(!runtime.snapshotProgrammeComparison().isActive)
    }

    @Test(arguments: [8_000.0, 48_000.0], [false, true])
    func applyingOnTheLastRewindFrameCompletesTheReferenceFadeAtZero(
        rate: Double, savedMatchesDraft: Bool
    ) throws {
        let draft = try EQRenderConfiguration.prepare(
            profile: EQProfile(
                name: "Gain IR", mode: .convolution, filters: [],
                convolution: .impulseResponse(.init(sampleRate: rate, samples: [0.25]))),
            sampleRate: rate, channelCount: 2)
        let flat = try EQRenderConfiguration.prepare(profile: .flatParametric, sampleRate: rate, channelCount: 2)
        let saved = savedMatchesDraft ? draft : flat
        let runtime = SystemTapAudioEngine.AudioRuntime(
            renderConfiguration: saved, inputChannelOffset: 0, systemSoundInputChannelOffset: 2,
            expectedCallbackFrames: 128, maxCallbackFrames: 480)
        runtime.setOutputMuted(false)
        func render(_ count: Int) -> [Float] { renderProgrammeAndAlerts(count, runtime: runtime) }
        let equalized: Float = 0.125 * 0.25 + 0.125
        let reference: Float = 0.25
        let incumbent = savedMatchesDraft ? equalized : reference
        try #require(render(1_024).last == incumbent)
        runtime.publishPendingDSPConfig(draft, for: .compare)
        runtime.setProgrammeComparisonSelection(.reference)
        _ = render(16_383 + 8)
        runtime.publishPendingDSPConfig(saved, for: .restore)
        let last = try #require(render(7).last)
        let fade = Int(rate / 100)
        let lastWeight = EQTransitionRenderResult.blendWeight(frame: 1, count: fade)
        try #require(abs(last - (incumbent + (reference - incumbent) * lastWeight)) < 0.000_001)
        let applied = runtime.publishPendingDSPConfig(draft)
        let samples = render(fade)
        var maximumError: Float = 0
        for frame in 0..<fade {
            let weight = EQTransitionRenderResult.blendWeight(frame: frame, count: fade)
            let expected = incumbent + (equalized - incumbent) * weight
            maximumError = max(maximumError, abs(samples[2 * frame] - expected))
        }
        #expect(maximumError < 0.000_001)
        #expect(runtime.dspTransitionProgress().hasCompleted(applied))
    }

    enum AuditionReplacement: CaseIterable {
        case saved, differentProfile, apply, applyThroughQueuedComparison, restoreAfterQueuedComparison
        case applyAfterDone, applyAfterQueuedComparison
    }

    @Test(arguments: AuditionReplacement.allCases)
    func replacingAPartlyAudibleAuditionKeepsBothSignalsOnTheRequestedFade(
        replacement: AuditionReplacement
    ) throws {
        let rate = 48_000.0
        let saved = try EQRenderConfiguration.prepare(profile: .flatParametric, sampleRate: rate, channelCount: 2)
        func impulse(gain: Double, tap: Float) throws -> EQRenderConfiguration {
            let profile = EQProfile(
                name: "IR", mode: .convolution, preampDB: gain, filters: [],
                convolution: .impulseResponse(.init(sampleRate: rate, samples: [tap])))
            return try .prepare(profile: profile, sampleRate: rate, channelCount: 2)
        }
        let audition = try impulse(gain: 6.020_599_913, tap: 2)
        let other = try impulse(gain: -6.020_599_913, tap: 0.5)
        let runtime = SystemTapAudioEngine.AudioRuntime(
            renderConfiguration: saved, inputChannelOffset: 0, systemSoundInputChannelOffset: 2,
            expectedCallbackFrames: 128, maxCallbackFrames: 480)
        runtime.setOutputMuted(false)

        func render(_ count: Int) -> [Float] { renderProgrammeAndAlerts(count, runtime: runtime) }
        func audible(_ frame: Int) -> Float {
            0.25 + 0.5 * EQTransitionRenderResult.blendWeight(frame: frame, count: 480)
        }
        try #require(render(1_024).last == 0.25)
        let entering = runtime.publishPendingDSPConfig(audition, for: .compare)
        let before = try #require(render(16_383 + 240).last)
        try #require(abs(before - audible(239)) < 0.000_001)
        let appliesForward =
            replacement == .apply || replacement == .applyThroughQueuedComparison
            || replacement == .restoreAfterQueuedComparison
        func queueDiscardedComparison() {
            _ = runtime.publishPendingDSPConfig(other, for: .compare)
            runtime.setProgrammeComparisonSelection(.reference)
            runtime.drainDSPConfigBoxes()
        }
        let applied = try impulse(gain: 6.020_599_913, tap: 2)
        let destination =
            switch replacement {
            case .apply, .applyThroughQueuedComparison, .restoreAfterQueuedComparison: applied
            case .differentProfile: other
            case .saved, .applyAfterDone, .applyAfterQueuedComparison: saved
            }
        var target = runtime.publishPendingDSPConfig(destination)
        if replacement == .applyThroughQueuedComparison || replacement == .restoreAfterQueuedComparison {
            queueDiscardedComparison()
            target = runtime.publishPendingDSPConfig(
                applied, for: replacement == .restoreAfterQueuedComparison ? .restore : .activate)
        }
        let first = render(120)
        if replacement == .applyAfterQueuedComparison {
            queueDiscardedComparison()
            _ = render(1)
        }
        if replacement == .applyAfterDone || replacement == .applyAfterQueuedComparison {
            target = runtime.publishPendingDSPConfig(applied)
        }
        let second = render(120)
        for i in first.indices {
            let frame = i / 2
            let firstFrame = appliesForward ? 240 + frame : 239 - frame
            let secondFrame: Int
            switch replacement {
            case .apply, .applyThroughQueuedComparison, .restoreAfterQueuedComparison: secondFrame = 360 + frame
            case .applyAfterDone: secondFrame = 120 + frame
            case .applyAfterQueuedComparison: secondFrame = 119 + frame
            case .saved, .differentProfile: secondFrame = 119 - frame
            }
            #expect(abs(first[i] - audible(firstFrame)) < 0.000_001)
            #expect(abs(second[i] - audible(secondFrame)) < 0.000_001)
        }
        #expect(!runtime.dspTransitionProgress().hasCompleted(entering))
        #expect(runtime.dspTransitionProgress().hasCompleted(target) == appliesForward)
        let settled = try #require(render(18_000).last)
        let expected: Float =
            switch replacement {
            case .saved: 0.25
            case .differentProfile: 0.09375
            case .apply, .applyThroughQueuedComparison, .restoreAfterQueuedComparison, .applyAfterDone,
                .applyAfterQueuedComparison:
                0.75
            }
        #expect(abs(settled - expected) < 0.000_001)
        #expect(runtime.dspTransitionProgress().hasCompleted(target))
        #expect(!runtime.snapshotProgrammeComparison().isActive)
        runtime.drainDSPConfigBoxes()
    }

    // MARK: - Helpers

    private func renderProgrammeAndAlerts(
        _ total: Int, runtime: SystemTapAudioEngine.AudioRuntime, chunks: [Int] = [17, 255, 1, 257, 480]
    ) -> [Float] {
        var samples: [Float] = []
        var block = 0
        var remaining = total
        while remaining > 0 {
            let frames = min(chunks[block % chunks.count], remaining)
            _ = withMappedBuffers(channelLayout: [2, 2], frames: frames, prefill: 0.125) { input in
                let output = withMappedBuffers(channelLayout: [2], frames: frames) { buffers in
                    runtime.render(
                        inputData: UnsafePointer(input.unsafeMutablePointer), inputTime: AudioTimeStamp(),
                        outputData: buffers.unsafeMutablePointer, outputTime: AudioTimeStamp())
                }
                samples += output[0]
            }
            remaining -= frames
            block += 1
        }
        return samples
    }

    /// Builds an AudioBufferList with one garbage-prefilled buffer per channelLayout entry,
    /// runs the body against it, and returns the resulting buffer contents.
    private func withMappedBuffers(
        channelLayout: [Int],
        frames: Int,
        prefill: Float = -1,
        _ body: (UnsafeMutableAudioBufferListPointer) -> Void
    ) -> [[Float]] {
        let storages = channelLayout.map { channels -> UnsafeMutableBufferPointer<Float> in
            let storage = UnsafeMutableBufferPointer<Float>.allocate(capacity: channels * frames)
            storage.initialize(repeating: prefill)
            return storage
        }
        defer {
            for storage in storages {
                storage.deallocate()
            }
        }

        let bufferList = AudioBufferList.allocate(maximumBuffers: channelLayout.count)
        defer {
            free(bufferList.unsafeMutablePointer)
        }
        for (index, channels) in channelLayout.enumerated() {
            bufferList[index] = AudioBuffer(
                mNumberChannels: UInt32(channels),
                mDataByteSize: UInt32(channels * frames * MemoryLayout<Float>.stride),
                mData: UnsafeMutableRawPointer(storages[index].baseAddress)
            )
        }

        body(bufferList)

        return storages.map(Array.init)
    }

    private func mappedCopy(
        source: [Float],
        sourceChannelCount: Int,
        channelLayout: [Int],
        frames: Int,
        destinationFrameOffset: Int = 0,
        frameCount: Int? = nil,
        pair: (left: Int, right: Int) = (0, 1)
    ) -> [[Float]] {
        withMappedBuffers(channelLayout: channelLayout, frames: frames) { buffers in
            source.withUnsafeBufferPointer { sourcePointer in
                SystemTapAudioEngine.copyInterleavedSamples(
                    sourcePointer,
                    sourceFrameOffset: 0,
                    destinationFrameOffset: destinationFrameOffset,
                    frameCount: frameCount ?? frames,
                    sourceChannelCount: sourceChannelCount,
                    destinationLeftChannel: pair.left,
                    destinationRightChannel: pair.right,
                    to: buffers
                )
            }
        }
    }

    private func withInputBuffers(
        _ input: [Float], layout: [Int], frames: Int, _ body: (UnsafeMutableAudioBufferListPointer) -> Void
    ) {
        _ = withMappedBuffers(channelLayout: layout, frames: frames) { buffers in
            var offset = 0
            input.withUnsafeBufferPointer { source in
                for index in buffers.indices {
                    let count = layout[index] * frames
                    buffers[index].mData?.assumingMemoryBound(to: Float.self).update(
                        from: source.baseAddress!.advanced(by: offset), count: count)
                    offset += count
                }
            }
            body(buffers)
        }
    }

    private func copiedInput(
        input: [Float],
        inputChannelLayout: [Int],
        frameCount: Int,
        channelCount: Int,
        sourceChannelOffset: Int
    ) -> [Float] {
        var samples = Array(repeating: Float.zero, count: frameCount * channelCount)
        withInputBuffers(input, layout: inputChannelLayout, frames: frameCount) { buffers in
            samples.withUnsafeMutableBufferPointer { destination in
                SystemTapAudioEngine.copyInputSamples(
                    from: buffers,
                    into: destination,
                    frameCount: frameCount,
                    channelCount: channelCount,
                    sourceChannelOffset: sourceChannelOffset
                )
            }
        }
        return samples
    }

    private func mixedInput(
        input: [Float],
        inputChannelLayout: [Int],
        samples: [Float],
        frameCount: Int,
        channelCount: Int,
        sourceChannelOffset: Int,
        preampGains: (left: Float, right: Float),
        incomingPreampGains: (left: Float, right: Float)? = nil,
        transition: borrowing EQTransitionRenderResult = EQTransitionRenderResult()
    ) -> (samples: [Float], saturated: UInt64) {
        var samples = samples
        var saturated: UInt64 = 0
        withInputBuffers(input, layout: inputChannelLayout, frames: frameCount) { buffers in
            samples.withUnsafeMutableBufferPointer { destination in
                saturated = SystemTapAudioEngine.mixInputSamples(
                    from: buffers,
                    into: destination,
                    frameCount: frameCount,
                    channelCount: channelCount,
                    sourceChannelOffset: sourceChannelOffset,
                    preampGains: preampGains,
                    incomingPreampGains: incomingPreampGains,
                    transition: transition
                )
            }
        }
        return (samples, saturated)
    }
}

private extension SystemTapAudioEngine.AudioRuntime {
    @discardableResult
    func publishPendingDSPConfig(
        _ config: EQRenderConfiguration, for purpose: SystemTapAudioEngine.DSPPublication = .activate
    ) -> DSPTransitionProgress.Target {
        publishPendingDSPConfig(EQProcessor(renderConfiguration: config), for: purpose)
    }
}

private final class TapLayoutProbe {
    private var now = ContinuousClock.now
    private(set) var sleepCount = 0

    func wait(
        physicalChannels: Int, timeout: Duration, read: () throws -> [Int]
    ) throws -> [UInt32] {
        try SystemTapAudioEngine.waitForPhysicalFirstAggregateTapLayout(
            tapChannelOffset: physicalChannels,
            tapChannelCount: 4,
            timeout: timeout, pollInterval: 0.001,
            now: { now },
            sleep: { interval in
                now = now.advanced(by: .seconds(interval))
                sleepCount += 1
            },
            readStreamChannelCounts: read
        )
    }
}
