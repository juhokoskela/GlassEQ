import CoreAudio
import Foundation

public struct AudioOutputDevice: Equatable, Sendable {
    public var id: AudioObjectID
    public var uid: String
    public var name: String
    public var nominalSampleRate: Double
    public var outputChannelCount: Int
    public var bufferFrameSize: UInt32
    public var transportType: UInt32?

    public init(
        id: AudioObjectID,
        uid: String,
        name: String,
        nominalSampleRate: Double,
        outputChannelCount: Int,
        bufferFrameSize: UInt32,
        transportType: UInt32? = nil
    ) {
        self.id = id
        self.uid = uid
        self.name = name
        self.nominalSampleRate = nominalSampleRate
        self.outputChannelCount = outputChannelCount
        self.bufferFrameSize = bufferFrameSize
        self.transportType = transportType
    }

    package func matchesRenderRoute(_ other: AudioOutputDevice) -> Bool {
        id == other.id && uid == other.uid && nominalSampleRate == other.nominalSampleRate
            && outputChannelCount == other.outputChannelCount
    }

    public var requiresHeadsetClockQualification: Bool {
        isBluetoothTransport && nominalSampleRate <= 24_000
    }

    public var isBluetoothTransport: Bool {
        transportType == kAudioDeviceTransportTypeBluetooth
            || transportType == kAudioDeviceTransportTypeBluetoothLE
    }
}

public struct AudioBufferFrameSizeRange: Equatable, Sendable {
    public var minimum: UInt32
    public var maximum: UInt32

    public init(minimum: UInt32, maximum: UInt32) {
        self.minimum = minimum
        self.maximum = maximum
    }
}

public enum AudioDeviceAvailabilityError: Error, Equatable, LocalizedError, CustomStringConvertible, Sendable {
    case noDefaultOutput
    case defaultOutputChanged(AudioOutputDevice)
    case outputDeviceNotAlive(AudioObjectID)
    case outputDeviceHasNoOutputChannels(AudioObjectID)
    case unsupportedOutputChannelCount(AudioObjectID, Int)
    case unsupportedOutputBufferFrameSize(AudioObjectID, UInt32, maximum: UInt32)
    case invalidDeviceMetadata(AudioObjectID, String)

    public var description: String {
        switch self {
        case .noDefaultOutput:
            "No default output device is available"
        case .defaultOutputChanged:
            "The default output changed during startup."
        case .outputDeviceNotAlive(let id):
            "Output device \(id) is not available"
        case .outputDeviceHasNoOutputChannels(let id):
            "Output device \(id) has no output channels"
        case .unsupportedOutputChannelCount(let id, let channelCount):
            "Output device \(id) reports channel count \(channelCount); GlassEQ supports up to \(CoreAudioDeviceQuery.maxChannelCount) output channels"
        case .unsupportedOutputBufferFrameSize(let id, let frameSize, let maximum):
            "Output device \(id) uses \(frameSize)-frame buffers; GlassEQ supports playback callbacks up to \(maximum) frames"
        case .invalidDeviceMetadata(let id, let message):
            "Output device \(id) reported invalid Core Audio metadata: \(message)"
        }
    }

    public var errorDescription: String? {
        description
    }
}

public enum CoreAudioDeviceQuery {
    static let maxStreamConfigurationBytes: UInt32 = 1_048_576
    static let maxSampleRate = AggregateAudioRouteFingerprint.maximumSampleRate
    static let maxBufferFrameSize: UInt32 = 1_048_576
    static let maxChannelCount = AggregateAudioRouteFingerprint.maximumChannelCount

    public static func defaultOutputDevice() throws -> AudioOutputDevice {
        let deviceID = try getUInt32Property(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice
        )
        guard deviceID != kAudioObjectUnknown else {
            throw AudioDeviceAvailabilityError.noDefaultOutput
        }

        return try outputDevice(id: deviceID)
    }

    public static func outputDevices() throws -> [AudioOutputDevice] {
        try audioDeviceIDs().compactMap { deviceID in
            try? outputDevice(id: deviceID)
        }
    }

    public static func outputDevice(id: AudioObjectID) throws -> AudioOutputDevice {
        guard id != kAudioObjectUnknown else {
            throw AudioDeviceAvailabilityError.noDefaultOutput
        }
        guard try isDeviceAlive(id: id) else {
            throw AudioDeviceAvailabilityError.outputDeviceNotAlive(id)
        }
        let uid = try getStringProperty(objectID: id, selector: kAudioDevicePropertyDeviceUID)
        // Some devices report names with trailing spaces, which show up as gaps before punctuation.
        let name = try getStringProperty(objectID: id, selector: kAudioObjectPropertyName)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sampleRate = try validatedSampleRate(
            readProperty(objectID: id, selector: kAudioDevicePropertyNominalSampleRate, initialValue: Float64(0)),
            objectID: id
        )
        let outputChannelCount = try getChannelCount(objectID: id, scope: kAudioDevicePropertyScopeOutput)
        guard outputChannelCount > 0 else {
            throw AudioDeviceAvailabilityError.outputDeviceHasNoOutputChannels(id)
        }
        let bufferFrameSize = try validatedBufferFrameSize(
            getUInt32Property(objectID: id, selector: kAudioDevicePropertyBufferFrameSize),
            objectID: id
        )
        let transportType = try? getUInt32Property(objectID: id, selector: kAudioDevicePropertyTransportType)

        return AudioOutputDevice(
            id: id,
            uid: uid,
            name: name,
            nominalSampleRate: sampleRate,
            outputChannelCount: outputChannelCount,
            bufferFrameSize: bufferFrameSize,
            transportType: transportType
        )
    }

    public static func bufferFrameSizeRangeValue(objectID: AudioObjectID) throws -> AudioBufferFrameSizeRange {
        let range = try bufferFrameSizeRange(objectID: objectID)
        return try validatedBufferFrameSizeRange(range, objectID: objectID)
    }

    public static func isDeviceAlive(id: AudioObjectID) throws -> Bool {
        try getUInt32Property(objectID: id, selector: kAudioDevicePropertyDeviceIsAlive) != 0
    }

    public static func bufferFrameSizeRange(objectID: AudioObjectID) throws -> AudioValueRange {
        try readProperty(
            objectID: objectID, selector: kAudioDevicePropertyBufferFrameSizeRange,
            initialValue: AudioValueRange(), name: "buffer frame size range"
        )
    }

    public static func setBufferFrameSize(_ frameSize: UInt32, objectID: AudioObjectID) throws {
        var address = PropertyAddress(kAudioDevicePropertyBufferFrameSize)
        let value = try validatedBufferFrameSize(frameSize, objectID: objectID)
        try withUnsafePointer(to: value) { pointer in
            try checkOSStatus(
                AudioObjectSetPropertyData(objectID, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), pointer),
                operation: "AudioObjectSetPropertyData(buffer frame size)")
        }
    }

    static func readProperty<T: BitwiseCopyable>(
        objectID: AudioObjectID, selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        initialValue: T, name: String? = nil
    ) throws -> T {
        var address = PropertyAddress(selector, scope: scope)
        var value = initialValue
        let expected = UInt32(MemoryLayout<T>.size)
        var size = expected
        let operation = "AudioObjectGetPropertyData(\(name ?? String(selector)))"
        try checkOSStatus(AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &value), operation: operation)
        try validatePropertySize(actual: size, expected: expected, operation: operation, objectID: objectID)
        return value
    }

    private static func audioDeviceIDs() throws -> [AudioObjectID] {
        let objectID = AudioObjectID(kAudioObjectSystemObject)
        var address = PropertyAddress(kAudioHardwarePropertyDevices)
        var size = UInt32(0)
        try checkOSStatus(
            AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &size),
            operation: "AudioObjectGetPropertyDataSize(devices)"
        )
        guard size % UInt32(MemoryLayout<AudioObjectID>.size) == 0 else {
            throw AudioDeviceAvailabilityError.invalidDeviceMetadata(
                objectID,
                "devices returned \(size) bytes; expected a multiple of \(MemoryLayout<AudioObjectID>.size)"
            )
        }
        guard size <= maxStreamConfigurationBytes else {
            throw AudioDeviceAvailabilityError.invalidDeviceMetadata(
                objectID,
                "devices is too large (\(size) bytes)"
            )
        }

        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        guard count > 0 else {
            return []
        }

        var deviceIDs = Array(repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        try deviceIDs.withUnsafeMutableBufferPointer { buffer in
            try checkOSStatus(
                AudioObjectGetPropertyData(
                    objectID,
                    &address,
                    0,
                    nil,
                    &size,
                    buffer.baseAddress!
                ),
                operation: "AudioObjectGetPropertyData(devices)"
            )
        }
        return deviceIDs.filter { $0 != kAudioObjectUnknown }
    }

    static func getUInt32Property(
        objectID: AudioObjectID, selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) throws -> UInt32 {
        try readProperty(objectID: objectID, selector: selector, scope: scope, initialValue: UInt32(0))
    }

    static func getStringProperty(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) throws -> String {
        var address = PropertyAddress(selector, scope: scope)
        var raw: Unmanaged<CFString>?
        let expected = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var size = expected
        let operation = "AudioObjectGetPropertyData(\(selector))"
        try withUnsafeMutablePointer(to: &raw) { pointer in
            try checkOSStatus(
                AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, UnsafeMutableRawPointer(pointer)),
                operation: operation)
        }
        try validatePropertySize(actual: size, expected: expected, operation: operation, objectID: objectID)
        guard let raw else {
            throw CoreAudioError(
                operation: "AudioObjectGetPropertyData(\(selector)) nil", status: kAudioHardwareBadObjectError)
        }
        return raw.takeRetainedValue() as String
    }

    /// The device's preferred stereo pair as raw 1-based channel numbers; callers sanitize
    /// (the HAL reports zeros when the pair was never configured).
    static func preferredStereoChannels(objectID: AudioObjectID) throws -> (left: UInt32, right: UInt32) {
        try readProperty(
            objectID: objectID, selector: kAudioDevicePropertyPreferredChannelsForStereo,
            scope: kAudioDevicePropertyScopeOutput, initialValue: (UInt32(0), UInt32(0)),
            name: "preferred stereo channels")
    }

    static func getChannelCount(
        objectID: AudioObjectID,
        scope: AudioObjectPropertyScope
    ) throws -> Int {
        try streamChannelCounts(objectID: objectID, scope: scope).reduce(0, +)
    }

    static func streamChannelCounts(
        objectID: AudioObjectID,
        scope: AudioObjectPropertyScope
    ) throws -> [Int] {
        var address = PropertyAddress(kAudioDevicePropertyStreamConfiguration, scope: scope)
        var size = UInt32(0)
        try checkOSStatus(
            AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &size),
            operation: "AudioObjectGetPropertyDataSize(stream configuration)"
        )
        try validateStreamConfigurationSize(size, objectID: objectID)

        let rawPointer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer {
            rawPointer.deallocate()
        }

        try checkOSStatus(
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, rawPointer),
            operation: "AudioObjectGetPropertyData(stream configuration)"
        )
        try validateStreamConfigurationSize(size, objectID: objectID)

        let bufferCount = Int(rawPointer.load(as: UInt32.self))
        try validateAudioBufferListStorage(
            bufferCount: bufferCount,
            byteCount: Int(size),
            objectID: objectID
        )
        guard bufferCount > 0 else {
            return []
        }
        let bufferList = rawPointer.bindMemory(to: AudioBufferList.self, capacity: 1)
        return UnsafeMutableAudioBufferListPointer(bufferList).map { buffer in
            Int(buffer.mNumberChannels)
        }
    }

    static func validatePropertySize(
        actual: UInt32,
        expected: UInt32,
        operation: String,
        objectID: AudioObjectID
    ) throws {
        guard actual == expected else {
            throw AudioDeviceAvailabilityError.invalidDeviceMetadata(
                objectID,
                "\(operation) returned \(actual) bytes; expected \(expected)"
            )
        }
    }

    static func validateStreamConfigurationSize(_ size: UInt32, objectID: AudioObjectID) throws {
        guard let buffersOffset = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers) else {
            throw AudioDeviceAvailabilityError.invalidDeviceMetadata(
                objectID,
                "cannot determine AudioBufferList layout"
            )
        }
        guard size >= UInt32(buffersOffset) else {
            throw AudioDeviceAvailabilityError.invalidDeviceMetadata(
                objectID,
                "stream configuration is too small (\(size) bytes)"
            )
        }
        guard size <= maxStreamConfigurationBytes else {
            throw AudioDeviceAvailabilityError.invalidDeviceMetadata(
                objectID,
                "stream configuration is too large (\(size) bytes)"
            )
        }
    }

    static func validatedSampleRate(_ sampleRate: Double, objectID: AudioObjectID) throws -> Double {
        guard sampleRate.isFinite, sampleRate > 0, sampleRate <= maxSampleRate else {
            throw AudioDeviceAvailabilityError.invalidDeviceMetadata(
                objectID,
                "nominal sample rate \(sampleRate) is outside the supported range"
            )
        }
        return sampleRate
    }

    static func validatedBufferFrameSize(_ frameSize: UInt32, objectID: AudioObjectID) throws -> UInt32 {
        guard frameSize > 0, frameSize <= maxBufferFrameSize else {
            throw AudioDeviceAvailabilityError.invalidDeviceMetadata(
                objectID,
                "buffer frame size \(frameSize) is outside the supported range"
            )
        }
        return frameSize
    }

    static func validatedBufferFrameSizeRange(
        _ range: AudioValueRange,
        objectID: AudioObjectID
    ) throws -> AudioBufferFrameSizeRange {
        guard range.mMinimum.isFinite,
            range.mMaximum.isFinite,
            range.mMinimum > 0,
            range.mMaximum > 0,
            range.mMinimum <= range.mMaximum
        else {
            throw AudioDeviceAvailabilityError.invalidDeviceMetadata(
                objectID,
                "buffer frame size range \(range.mMinimum)...\(range.mMaximum) is invalid"
            )
        }

        let roundedMinimum = range.mMinimum.rounded(.up)
        let roundedMaximum = range.mMaximum.rounded(.down)
        guard roundedMinimum >= 1,
            roundedMaximum >= roundedMinimum,
            roundedMaximum <= Double(maxBufferFrameSize),
            roundedMinimum <= Double(UInt32.max),
            roundedMaximum <= Double(UInt32.max)
        else {
            throw AudioDeviceAvailabilityError.invalidDeviceMetadata(
                objectID,
                "buffer frame size range \(range.mMinimum)...\(range.mMaximum) is outside supported bounds"
            )
        }

        return AudioBufferFrameSizeRange(
            minimum: UInt32(roundedMinimum),
            maximum: UInt32(roundedMaximum)
        )
    }

    static func validateAudioBufferListStorage(
        bufferCount: Int,
        byteCount: Int,
        objectID: AudioObjectID
    ) throws {
        guard let buffersOffset = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers) else {
            throw AudioDeviceAvailabilityError.invalidDeviceMetadata(
                objectID, "cannot determine AudioBufferList layout")
        }
        guard bufferCount >= 0, bufferCount <= maxChannelCount else {
            throw AudioDeviceAvailabilityError.invalidDeviceMetadata(
                objectID,
                "stream configuration has invalid buffer count \(bufferCount)"
            )
        }
        let requiredBytes = buffersOffset + bufferCount * MemoryLayout<AudioBuffer>.stride
        guard requiredBytes <= byteCount else {
            throw AudioDeviceAvailabilityError.invalidDeviceMetadata(
                objectID,
                "stream configuration buffer list exceeds returned size"
            )
        }
    }
}
