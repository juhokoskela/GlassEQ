import AVFAudio
import Foundation
import GlassEQCore
import GlassEQProfileImport
import GlassEQSettingsIPC
import Testing

@Suite
final class ImpulseResponseWAVImporterTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("GlassEQ-import-\(UUID())")

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    @Test
    func fileLoaderPackagesSingleTextAndImpulseResponseSelections() throws {
        let textURL = try writeText("Preamp: -3 dB")
        let wavURL = try writeWAV(channels: [[1, 0.25]])

        let textSelection = try SettingsFileImportLoader.load(from: textURL)
        guard case let .text(suggestedName, filename, text) = textSelection else {
            Issue.record("Expected a text-file selection")
            return
        }
        #expect(suggestedName == textURL.deletingPathExtension().lastPathComponent)
        #expect(filename == textURL.lastPathComponent)
        #expect(text == "Preamp: -3 dB")

        let wavSelection = try SettingsFileImportLoader.load(from: wavURL)
        guard case let .impulseResponse(profile, channels, sourceFileCount) = wavSelection else {
            Issue.record("Expected an impulse-response selection")
            return
        }
        #expect(profile.mode == .convolution)
        #expect(channels.map(\.frameCount) == [2])
        #expect(sourceFileCount == 1)
    }

    @Test(arguments: ["right.WAV", "right.wave", "right.BWF", "right"])
    func fileLoaderUsesSelectedWAVTypeForSingleAndPairedImports(filename: String) throws {
        let leftURL = try writeWAV(channels: [[1]])
        let rightURL = directory.appendingPathComponent(filename)
        try FileManager.default.moveItem(at: writeWAV(channels: [[-0.25, 0.5]]), to: rightURL)
        if rightURL.pathExtension.isEmpty {
            try FileManager.default.setAttributes([.hfsTypeCode: kAudioFileWAVEType], ofItemAtPath: rightURL.path)
        }

        let single = try SettingsFileImportLoader.load(from: rightURL)
        let pair = try SettingsFileImportLoader.loadStereoPair(leftURL: leftURL, rightURL: rightURL)
        guard case let .impulseResponse(mono, _, _) = single,
            case let .impulseResponse(stereo, channels, _) = pair
        else {
            Issue.record("Expected WAV selections")
            return
        }
        #expect(try requireImpulse(mono.convolution).samples == [-0.25, 0.5])
        #expect(try requireImpulse(stereo.leftConvolution).samples == [1])
        #expect(try requireImpulse(stereo.rightConvolution).samples == [-0.25, 0.5])
        #expect(channels.map(\.filename) == [leftURL.lastPathComponent, filename])
    }

    @Test(arguments: [("right.wav", "target"), ("right", "target.bwf")])
    func fileLoaderImportsWAVSymlinksOnTheirOwnOrInPairs(linkName: String, targetName: String) throws {
        let leftURL = try writeWAV(channels: [[1]])
        let target = directory.appendingPathComponent(targetName)
        try FileManager.default.moveItem(at: writeWAV(channels: [[-0.25]]), to: target)
        let link = directory.appendingPathComponent(linkName)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        guard case let .impulseResponse(mono, _, _) = try SettingsFileImportLoader.load(from: link),
            case let .impulseResponse(stereo, channels, _) = try SettingsFileImportLoader.loadStereoPair(
                leftURL: leftURL, rightURL: link)
        else {
            Issue.record("Expected WAV selections")
            return
        }
        #expect(try requireImpulse(mono.convolution).samples == [-0.25])
        #expect(try requireImpulse(stereo.leftConvolution).samples == [1])
        #expect(try requireImpulse(stereo.rightConvolution).samples == [-0.25])
        #expect(channels.map(\.filename) == [leftURL.lastPathComponent, linkName])
    }

    @Test
    func fileLoaderPackagesStereoTextSelection() throws {
        let leftURL = try writeText("Preamp: -2 dB")
        let rightURL = directory.appendingPathComponent("Right")
        try FileManager.default.moveItem(at: writeText("Preamp: -4 dB"), to: rightURL)

        let selection = try SettingsFileImportLoader.loadStereoPair(
            leftURL: leftURL,
            rightURL: rightURL
        )

        guard case let .stereoText(profile, leftFilename, rightFilename) = selection else {
            Issue.record("Expected a stereo text selection")
            return
        }
        #expect(profile.channelMode == .stereo)
        #expect(profile.leftPreampDB == -2)
        #expect(profile.rightPreampDB == -4)
        #expect(leftFilename == leftURL.lastPathComponent)
        #expect(rightFilename == rightURL.lastPathComponent)
    }

    @Test
    func fileLoaderRejectsMixedStereoFileTypes() throws {
        let leftURL = try writeText("Preamp: -2 dB")
        let rightURL = try writeWAV(channels: [[1]])

        #expect(throws: StereoTextPairImportError.filesMustUseSameFormat) {
            _ = try SettingsFileImportLoader.loadStereoPair(
                leftURL: leftURL,
                rightURL: rightURL
            )
        }
    }

    @Test
    func importsMonoWAVAsLinkedImpulseResponse() throws {
        let url = try writeWAV(channels: [[1, 0.25, -0.125]])

        let imported = try ImpulseResponseWAVImporter.load(from: url)

        #expect(imported.channels.count == 1)
        let channel = imported.channels[0]
        #expect(channel.filename == url.lastPathComponent)
        #expect(channel.frameCount == 3)
        #expect(imported.sourceFileCount == 1)
        #expect(imported.profile.channelMode == .linked)
        let source = try requireImpulse(imported.profile.convolution)
        #expect(source.sampleRate == 48_000)
        #expect(source.samples == [1, 0.25, -0.125])
    }

    @Test(arguments: [1, 4])
    func rejectsAnIncompleteWAVOnItsOwnOrInAStereoPair(missingBytes: Int) throws {
        let leftURL = try writeWAV(channels: [[1, -0.5, 0.25]])
        let rightURL = try writeWAV(channels: [[-1, 0.5, -0.25]])
        let completeFile = try Data(contentsOf: rightURL)
        try completeFile.dropLast(missingBytes).write(to: rightURL)

        let expected = ImpulseResponseWAVImportError.incompleteFile(rightURL.lastPathComponent)
        #expect(throws: expected) {
            try SettingsFileImportLoader.load(from: rightURL)
        }
        #expect(throws: expected) {
            try SettingsFileImportLoader.loadStereoPair(leftURL: leftURL, rightURL: rightURL)
        }
    }

    @Test
    func importsStreamedWAVWithUnspecifiedChunkLengths() throws {
        let url = try writeWAV(channels: [[1, -0.5, 0.25]])
        var contents = try Data(contentsOf: url)
        let dataChunk = try #require(contents.range(of: Data("data".utf8)))
        let unspecifiedSize = [UInt8](repeating: 0xff, count: 4)
        contents.replaceSubrange(4..<8, with: unspecifiedSize)
        contents.replaceSubrange(dataChunk.upperBound..<(dataChunk.upperBound + 4), with: unspecifiedSize)
        try contents.write(to: url)

        let imported = try ImpulseResponseWAVImporter.load(from: url)

        #expect(try requireImpulse(imported.profile.convolution).samples == [1, -0.5, 0.25])
    }

    @Test(arguments: [
        "UklGRiTw/39XQVZFZm10IBAAAAABAAEAgLsAAAB3AQACABAAZGF0YQDw/38AQADgABA=",
        "UklGRkTw/39XQVZFZm10ICgAAAD+/wIAgLsAAABlBAAGABgAFgAYAAMAAAABAAAAAAAQAIAAAKoA"
            + "OJtxZmFjdAQAAACqUlUVZGF0Yfzv/38AAEAAAEAAAOAAAOAAABAAABA=",
    ])
    func importsSoXStreamsWithWholePCMFrames(fixture: String) throws {
        // SoX 14.4.2 wrote these 16-bit mono and 24-bit stereo fixtures to a pipe.
        let contents = try #require(Data(base64Encoded: fixture))
        let url = directory.appendingPathComponent("stream.wav")
        try contents.write(to: url)
        let imported = try ImpulseResponseWAVImporter.load(from: url)
        #expect(try requireImpulse(imported.profile.leftConvolution).samples == [0.5, -0.25, 0.125])
        #expect(try requireImpulse(imported.profile.rightConvolution).samples == [0.5, -0.25, 0.125])

        try contents.dropLast().write(to: url)
        #expect(throws: ImpulseResponseWAVImportError.incompleteFile(url.lastPathComponent)) {
            try ImpulseResponseWAVImporter.load(from: url)
        }
    }

    @Test
    func checksThe64BitLengthOfRF64BroadcastWAVs() throws {
        // FFmpeg wrote three signed 16-bit PCM frames with -rf64 always.
        let contents = try #require(
            Data(
                base64Encoded: "UkY2NP////9XQVZFZHM2NBwAAABOAAAAAAAAAAYAAAAAAAAAAwAAAAAAAAAAAAAA"
                    + "Zm10IBAAAAABAAEAgLsAAAB3AQACABAAZGF0Yf////8AQADgABA="))
        let url = directory.appendingPathComponent("impulse.bwf")
        try contents.write(to: url)
        let imported = try ImpulseResponseWAVImporter.load(from: url)
        #expect(try requireImpulse(imported.profile.convolution).samples == [0.5, -0.25, 0.125])

        try contents.dropLast(2).write(to: url)
        #expect(throws: ImpulseResponseWAVImportError.incompleteFile(url.lastPathComponent)) {
            try SettingsFileImportLoader.load(from: url)
        }
    }

    @Test
    func importsStereoWAVWithoutCombiningChannels() throws {
        let url = try writeWAV(channels: [
            [1, 0.5, 0.25],
            [-1, -0.5, -0.25],
        ])

        var imported = try ImpulseResponseWAVImporter.load(from: url)

        #expect(imported.channels.count == 2)
        #expect(imported.sourceFileCount == 1)
        #expect(imported.profile.channelMode == .stereo)
        #expect(imported.stereoFileChannelNumber(at: 0) == 1)
        #expect(imported.stereoFileChannelNumber(at: 1) == 2)
        #expect(try requireImpulse(imported.profile.leftConvolution).samples == [1, 0.5, 0.25])
        #expect(try requireImpulse(imported.profile.rightConvolution).samples == [-1, -0.5, -0.25])

        imported.swapStereoChannels()

        #expect(imported.stereoFileChannelNumber(at: 0) == 2)
        #expect(imported.stereoFileChannelNumber(at: 1) == 1)
        #expect(try requireImpulse(imported.profile.leftConvolution).samples == [-1, -0.5, -0.25])
        #expect(try requireImpulse(imported.profile.rightConvolution).samples == [1, 0.5, 0.25])
    }

    @Test
    func importsSeparateMonoWAVsAsLeftAndRightSources() throws {
        let leftURL = try writeWAV(channels: [[1, 0.5, 0.25]])
        let rightURL = try writeWAV(channels: [[-1, -0.25]])

        var imported = try ImpulseResponseWAVImporter.loadStereoPair(
            leftURL: leftURL,
            rightURL: rightURL
        )

        #expect(imported.sourceFileCount == 2)
        #expect(imported.channels.count == 2)
        #expect(imported.stereoFileChannelNumber(at: 0) == nil)
        let leftChannel = imported.channels[0]
        let rightChannel = imported.channels[1]
        #expect(leftChannel.filename == leftURL.lastPathComponent)
        #expect(leftChannel.frameCount == 3)
        #expect(rightChannel.filename == rightURL.lastPathComponent)
        #expect(rightChannel.frameCount == 2)
        let left = try requireImpulse(imported.profile.leftConvolution)
        let right = try requireImpulse(imported.profile.rightConvolution)
        #expect(left.samples == [1, 0.5, 0.25])
        #expect(right.samples == [-1, -0.25])

        imported.swapStereoChannels()

        #expect(imported.channels == [rightChannel, leftChannel])
        #expect(try requireImpulse(imported.profile.leftConvolution).samples == right.samples)
        #expect(try requireImpulse(imported.profile.rightConvolution).samples == left.samples)
    }

    @Test(arguments: [0, 3])
    func importedImpulseResponseRejectsInvalidChannelCountsWithoutTrapping(channelCount: Int) {
        let channel = SettingsImpulseResponseChannelDTO(
            filename: "ir.wav", frameCount: 4, sampleRate: 48_000)
        let imported = ImportedImpulseResponse(
            profile: .flatConvolution,
            channels: Array(repeating: channel, count: channelCount),
            sourceFileCount: 1
        )
        #expect(imported == nil)
    }

    @Test(arguments: [
        (
            [[Float(1)], [0.5]], 48_000.0,
            ImpulseResponseWAVImportError.separateFilesMustBeMono(leftChannels: 2, rightChannels: 1)
        ),
        ([[1]], 96_000, .channelSampleRateMismatch(left: 48_000, right: 96_000)),
    ])
    func rejectsIncompatibleWAVPair(leftChannels: [[Float]], rightRate: Double, expected: ImpulseResponseWAVImportError)
        throws
    {
        let leftURL = try writeWAV(channels: leftChannels)
        let rightURL = try writeWAV(channels: [[1]], sampleRate: rightRate)
        #expect(throws: expected) {
            try ImpulseResponseWAVImporter.loadStereoPair(leftURL: leftURL, rightURL: rightURL)
        }
    }

    @Test
    func mismatchedWAVPairReportsBothSampleRates() throws {
        let leftURL = try writeWAV(channels: [[1]], sampleRate: 47_952)
        let rightURL = try writeWAV(channels: [[1]], sampleRate: 48_000)
        let failure = #expect(throws: ImpulseResponseWAVImportError.self) {
            try ImpulseResponseWAVImporter.loadStereoPair(leftURL: leftURL, rightURL: rightURL)
        }
        #expect(failure?.localizedDescription.contains(47.952.formatted()) == true)
        #expect(failure?.localizedDescription.contains(48.formatted(.number.precision(.fractionLength(1)))) == true)
    }

    @Test
    func importsSeparateTextFilesAsLeftAndRightFilters() throws {
        let leftURL = try writeText(
            """
            Preamp: -2 dB
            Filter 1: ON PK Fc 100 Hz Gain 3 dB Q 1
            """)
        let rightURL = try writeText(
            """
            Preamp: -4 dB
            Filter 1: ON PK Fc 200 Hz Gain -2 dB Q 2
            """)

        var imported = try StereoTextPairImporter.load(
            leftURL: leftURL,
            rightURL: rightURL
        )

        #expect(imported.profile.mode == .parametric)
        #expect(imported.profile.channelMode == .stereo)
        #expect(imported.profile.leftPreampDB == -2)
        #expect(imported.profile.rightPreampDB == -4)
        #expect(imported.profile.leftFilters.map(\.frequency) == [100])
        #expect(imported.profile.rightFilters.map(\.frequency) == [200])
        #expect(imported.leftFilename == leftURL.lastPathComponent)
        #expect(imported.rightFilename == rightURL.lastPathComponent)

        imported.swapChannels()

        #expect(imported.profile.leftPreampDB == -4)
        #expect(imported.profile.rightPreampDB == -2)
        #expect(imported.profile.leftFilters.map(\.frequency) == [200])
        #expect(imported.profile.rightFilters.map(\.frequency) == [100])
        #expect(imported.leftFilename == rightURL.lastPathComponent)
        #expect(imported.rightFilename == leftURL.lastPathComponent)
    }

    @Test
    func importsSeparateGraphicEQFilesAsStereoResponseCurves() throws {
        let leftURL = try writeText("GraphicEQ: 20 1; 20000 -1")
        let rightURL = try writeText("GraphicEQ: 20 -2; 20000 2")

        let imported = try StereoTextPairImporter.load(
            leftURL: leftURL,
            rightURL: rightURL
        )

        #expect(imported.profile.mode == .convolution)
        #expect(imported.profile.channelMode == .stereo)
        #expect(try requireCurve(imported.profile.leftConvolution).points.map(\.gainDB) == [1, -1])
        #expect(try requireCurve(imported.profile.rightConvolution).points.map(\.gainDB) == [-2, 2])
    }

    private func requireImpulse(
        _ source: EQConvolutionSource?, sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> ImpulseResponseSource {
        let impulse: ImpulseResponseSource? = if case .impulseResponse(let value) = source { value } else { nil }
        return try #require(impulse, sourceLocation: sourceLocation)
    }

    private func requireCurve(
        _ source: EQConvolutionSource?, sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> MagnitudeCurveSource {
        let curve: MagnitudeCurveSource? = if case .magnitudeCurve(let value) = source { value } else { nil }
        return try #require(curve, sourceLocation: sourceLocation)
    }

    @Test
    func importsSeparateREWFilesAsLeftAndRightFilters() throws {
        let leftURL = try writeText(
            """
            Filter Settings file
            Room EQ V5.31.3
            Equaliser: Generic
            Filter 1: ON PK Fc 45 Hz Gain -4.5 dB Q 3.2
            """)
        let rightURL = try writeText(
            """
            Filter Settings file
            Room EQ V5.31.3
            Equaliser: Generic
            Filter 1: ON PK Fc 63 Hz Gain -2.5 dB Q 2.1
            """)

        let imported = try StereoTextPairImporter.load(
            leftURL: leftURL,
            rightURL: rightURL
        )

        #expect(imported.profile.mode == .parametric)
        #expect(imported.profile.channelMode == .stereo)
        #expect(imported.profile.leftFilters.map(\.frequency) == [45])
        #expect(imported.profile.rightFilters.map(\.frequency) == [63])
        #expect(imported.profile.leftFilters.map(\.gainDB) == [-4.5])
        #expect(imported.profile.rightFilters.map(\.gainDB) == [-2.5])
    }

    @Test
    func importsWAVAtAnySupportedSampleRate() throws {
        let url = try writeWAV(channels: [[1]], sampleRate: 96_000)

        let imported = try ImpulseResponseWAVImporter.load(from: url)

        #expect(imported.sampleRate == 96_000)
    }

    private func writeWAV(
        channels: [[Float]],
        sampleRate: Double = 48_000
    ) throws -> URL {
        let frameCount = try #require(channels.first?.count)
        #expect(channels.allSatisfy { $0.count == frameCount })
        let format = try #require(
            AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: AVAudioChannelCount(channels.count),
                interleaved: false
            ))
        let url = directory.appendingPathComponent("GlassEQ-IR-\(UUID().uuidString).wav")
        let file = try AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let buffer = try #require(
            AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(frameCount)
            ))
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let storage = try #require(buffer.floatChannelData)
        for channel in channels.indices {
            for frame in channels[channel].indices {
                storage[channel][frame] = channels[channel][frame]
            }
        }
        try file.write(from: buffer)
        return url
    }

    private func writeText(_ text: String) throws -> URL {
        let url = directory.appendingPathComponent("GlassEQ-EQ-\(UUID().uuidString).txt")
        try Data(text.utf8).write(to: url)
        return url
    }
}
