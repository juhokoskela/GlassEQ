import AVFAudio
import Foundation
import GlassEQCore
import GlassEQSettingsIPC

package enum ImpulseResponseWAVImportError: Error, Equatable, LocalizedError {
    case empty
    case incompleteFile(String)
    case unsupportedChannelCount(Int)
    case tooManyFrames(count: Int, maximum: Int)
    case invalidSampleRate(Double)
    case separateFilesMustBeMono(leftChannels: Int, rightChannels: Int)
    case channelSampleRateMismatch(left: Double, right: Double)
    case unreadableSamples
    case nonFiniteSample(channel: Int, frame: Int)

    package var errorDescription: String? {
        switch self {
        case .empty:
            "The WAV file does not contain an impulse response."
        case .incompleteFile(let filename):
            "“\(filename)” is incomplete. Copy or export the WAV file again."
        case .unsupportedChannelCount(let count):
            "The WAV file has \(count) channels. GlassEQ currently supports mono and stereo impulse responses."
        case let .tooManyFrames(count, maximum):
            "The impulse response has \(count) taps. GlassEQ currently supports up to \(maximum) taps per channel."
        case .invalidSampleRate(let sampleRate):
            "The WAV file has an invalid sample rate (\(sampleRate) Hz)."
        case let .separateFilesMustBeMono(leftChannels, rightChannels):
            "Separate left and right imports require two mono WAV files. The selected files have \(leftChannels) and \(rightChannels) channels."
        case let .channelSampleRateMismatch(left, right):
            "The left and right files use different sample rates: \(ImpulseResponseSource.sampleRateLabel(left)) and \(ImpulseResponseSource.sampleRateLabel(right))."
        case .unreadableSamples:
            "GlassEQ could not read PCM samples from the WAV file."
        case let .nonFiniteSample(channel, frame):
            "The WAV file contains an invalid sample in channel \(channel + 1) at frame \(frame)."
        }
    }
}

package struct ImportedImpulseResponse: Equatable, Sendable {
    package typealias Channel = SettingsImpulseResponseChannelDTO

    package var profile: EQProfile
    package private(set) var channels: [Channel]
    package var sourceFileCount: Int
    private var stereoChannelsSwapped = false

    package init?(profile: EQProfile, channels: [Channel], sourceFileCount: Int) {
        guard (1...2).contains(channels.count) else { return nil }
        self.profile = profile
        self.channels = channels
        self.sourceFileCount = sourceFileCount
    }

    package var sampleRate: Double {
        channels[0].sampleRate
    }

    package func stereoFileChannelNumber(at index: Int) -> Int? {
        guard sourceFileCount == 1, channels.count == 2 else { return nil }
        return stereoChannelsSwapped ? 2 - index : index + 1
    }

    package mutating func swapStereoChannels() {
        guard channels.count == 2 else { return }
        profile.swapStereoChannels()
        channels.swapAt(0, 1)
        stereoChannelsSwapped.toggle()
    }
}

package enum ImpulseResponseWAVImporter {
    package static func load(from url: URL) throws -> ImportedImpulseResponse {
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer {
            if hasAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        try checkRIFFLength(at: url)
        let file = try AVAudioFile(
            forReading: url,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let format = file.processingFormat
        let channelCount = Int(format.channelCount)
        guard (1...2).contains(channelCount) else {
            throw ImpulseResponseWAVImportError.unsupportedChannelCount(channelCount)
        }

        let sampleRate = format.sampleRate
        guard sampleRate.isFinite,
            ProfilePersistence.impulseSampleRateRange.contains(sampleRate)
        else {
            throw ImpulseResponseWAVImportError.invalidSampleRate(sampleRate)
        }

        guard file.length > 0 else {
            throw ImpulseResponseWAVImportError.empty
        }
        guard file.length <= AVAudioFramePosition(ImpulseResponseSource.maximumFrameCount) else {
            throw ImpulseResponseWAVImportError.tooManyFrames(
                count: Int(file.length),
                maximum: ImpulseResponseSource.maximumFrameCount
            )
        }

        let capacity = AVAudioFrameCount(file.length)
        guard
            let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: capacity
            )
        else {
            throw ImpulseResponseWAVImportError.unreadableSamples
        }
        try file.read(into: buffer, frameCount: capacity)
        guard buffer.frameLength == capacity else {
            throw ImpulseResponseWAVImportError.incompleteFile(url.lastPathComponent)
        }
        let frameCount = Int(buffer.frameLength)
        guard let channelData = buffer.floatChannelData else {
            throw ImpulseResponseWAVImportError.unreadableSamples
        }

        func source(at channel: Int) throws -> EQConvolutionSource {
            let samples = withExtendedLifetime(buffer) {
                Array(UnsafeBufferPointer(start: channelData[channel], count: frameCount))
            }
            if let frame = samples.firstIndex(where: { !$0.isFinite }) {
                throw ImpulseResponseWAVImportError.nonFiniteSample(channel: channel, frame: frame)
            }
            return .impulseResponse(ImpulseResponseSource(sampleRate: sampleRate, samples: samples))
        }

        let name = url.deletingPathExtension().lastPathComponent
        let channel = ImportedImpulseResponse.Channel(
            filename: url.lastPathComponent,
            frameCount: frameCount,
            sampleRate: sampleRate
        )
        let first = try source(at: 0)
        let stereo = channelCount == 2
        let profile = EQProfile(
            name: name, mode: .convolution, channelMode: stereo ? .stereo : .linked, filters: [],
            convolution: stereo ? nil : first, leftConvolution: first,
            rightConvolution: stereo ? try source(at: 1) : first
        )
        guard
            let imported = ImportedImpulseResponse(
                profile: profile, channels: stereo ? [channel, channel] : [channel],
                sourceFileCount: 1)
        else {
            throw ImpulseResponseWAVImportError.unsupportedChannelCount(channelCount)
        }
        return imported
    }

    private static func checkRIFFLength(at url: URL) throws {
        // AVAudioFile reports only the available frames when a copy ends partway through its samples.
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 12), header.count == 12,
            header.starts(with: "RIFF".utf8), header.suffix(4).elementsEqual("WAVE".utf8)
        else { return }

        let size = header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) }
        // Streamed WAV files can leave the RIFF size unspecified.
        guard size != .max else { return }
        guard try handle.seekToEnd() >= UInt64(size) + 8 else {
            throw ImpulseResponseWAVImportError.incompleteFile(url.lastPathComponent)
        }
    }

    package static func loadStereoPair(
        leftURL: URL,
        rightURL: URL
    ) throws -> ImportedImpulseResponse {
        let left = try load(from: leftURL)
        let right = try load(from: rightURL)
        guard left.channels.count == 1, right.channels.count == 1 else {
            throw ImpulseResponseWAVImportError.separateFilesMustBeMono(
                leftChannels: left.channels.count,
                rightChannels: right.channels.count
            )
        }
        guard abs(left.sampleRate - right.sampleRate) < 0.5 else {
            throw ImpulseResponseWAVImportError.channelSampleRateMismatch(
                left: left.sampleRate,
                right: right.sampleRate
            )
        }
        let name = EQProfile.inferredStereoImportName(
            leftURL: leftURL, rightURL: rightURL, fallback: "Imported Stereo IR")
        guard
            let imported = ImportedImpulseResponse(
                profile: EQProfile(name: name, left: left.profile, right: right.profile),
                channels: [left.channels[0], right.channels[0]],
                sourceFileCount: 2
            )
        else {
            throw ImpulseResponseWAVImportError.unsupportedChannelCount(2)
        }
        return imported
    }
}
