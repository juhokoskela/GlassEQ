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

        try checkWAVLength(at: url)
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

    private static func checkWAVLength(at url: URL) throws {
        // AVAudioFile reports only the available frames when a copy ends partway through its samples.
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 36), header.count >= 12,
            header[8..<12].elementsEqual("WAVE".utf8)
        else { return }

        let length = try handle.seekToEnd()
        if header.starts(with: "RF64".utf8), header.count >= 28,
            header[12..<16].elementsEqual("ds64".utf8), header.littleEndian(UInt32.self, at: 16) >= 28
        {
            let size = header.littleEndian(UInt64.self, at: 20)
            if size == .max || (length >= 8 && size <= length - 8) { return }
        } else if header.starts(with: "RIFF".utf8) {
            let size = header.littleEndian(UInt32.self, at: 4)
            if size == .max || UInt64(size) + 8 <= length { return }
            if try isSoXStream(header: header, riffSize: size, length: length, handle: handle) { return }
        } else {
            return
        }
        throw ImpulseResponseWAVImportError.incompleteFile(url.lastPathComponent)
    }

    private static func isSoXStream(header: Data, riffSize: UInt32, length: UInt64, handle: FileHandle) throws -> Bool {
        guard header.count >= 34, header[12..<16].elementsEqual("fmt ".utf8) else { return false }
        let blockSize = UInt32(header.littleEndian(UInt16.self, at: 32))
        guard blockSize > 0 else { return false }
        // SoX writes 0x7ffff000 rounded down to a whole block, then pads the RIFF length to an even byte.
        let dataSize = 0x7fff_f000 / blockSize * blockSize
        let paddedSize = dataSize + dataSize % 2
        guard riffSize >= paddedSize + 36 else { return false }
        let dataHeaderOffset = UInt64(riffSize - paddedSize)
        guard dataHeaderOffset + 8 <= length else { return false }
        try handle.seek(toOffset: dataHeaderOffset)
        guard let chunk = try handle.read(upToCount: 8), chunk.count == 8,
            chunk.starts(with: "data".utf8), chunk.littleEndian(UInt32.self, at: 4) == dataSize
        else { return false }
        let bytes = length - dataHeaderOffset - 8
        let block = UInt64(blockSize)
        return bytes.isMultiple(of: block)
            || (bytes > 0 && bytes.isMultiple(of: 2) && (bytes - 1).isMultiple(of: block))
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

private extension Data {
    func littleEndian<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
    }
}
