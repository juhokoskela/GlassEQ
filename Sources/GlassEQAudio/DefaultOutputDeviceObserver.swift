import CoreAudio
import Dispatch

public enum DefaultOutputDeviceChangeReason: Equatable, Sendable {
    case initial
    case defaultOutputDevice
    case nominalSampleRate
    case bufferFrameSize
    case streamConfiguration
    case deviceAlive
    case settled

    public var requiresFreshAudioGraph: Bool {
        switch self {
        case .nominalSampleRate, .streamConfiguration, .deviceAlive:
            true
        case .initial, .defaultOutputDevice, .bufferFrameSize, .settled:
            false
        }
    }

    fileprivate var reportsUnchangedOutput: Bool {
        self == .initial || requiresFreshAudioGraph
    }
}

public typealias DefaultOutputDeviceChangeHandler =
    @Sendable (
        Result<AudioOutputDevice, Error>,
        DefaultOutputDeviceChangeReason
    ) -> Void

final class DispatchRefreshCoalescer: @unchecked Sendable {
    private let queue: DispatchQueue
    private let delay: DispatchTimeInterval
    private var generation = 0

    init(queue: DispatchQueue, delay: DispatchTimeInterval) {
        self.queue = queue
        self.delay = delay
    }

    func cancelPending() {
        generation += 1
    }

    func schedule(_ operation: @escaping @Sendable () -> Void) {
        generation += 1
        let scheduledGeneration = generation
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self,
                self.generation == scheduledGeneration
            else {
                return
            }
            operation()
        }
    }
}

struct DefaultOutputChangeTracker {
    private var lastObservedOutput: AudioOutputDevice?

    mutating func shouldSendChange(
        for output: AudioOutputDevice,
        sendChange: Bool,
        reason: DefaultOutputDeviceChangeReason
    ) -> Bool {
        let shouldSend =
            sendChange
            && (reason.reportsUnchangedOutput || output != lastObservedOutput)
        lastObservedOutput = output
        return shouldSend
    }

    mutating func reset() {
        lastObservedOutput = nil
    }
}

public final class DefaultOutputDeviceObserver: @unchecked Sendable {
    private let queue: DispatchQueue
    private let queueSpecific = DispatchSpecificKey<Void>()
    private let refreshCoalescer: DispatchRefreshCoalescer
    private var systemListeners: [ListenerToken] = []
    private var outputListeners: [ListenerToken] = []
    private var observedOutputID = AudioObjectID(kAudioObjectUnknown)
    private var outputChangeTracker = DefaultOutputChangeTracker()
    private var isStarted = false
    private let onChange: DefaultOutputDeviceChangeHandler

    private struct ListenerToken {
        var objectID: AudioObjectID
        var address: AudioObjectPropertyAddress
        var listener: AudioObjectPropertyListenerBlock
    }

    public convenience init(
        onChange: @escaping @Sendable (Result<AudioOutputDevice, Error>) -> Void
    ) {
        self.init(onEvent: { result, _ in
            onChange(result)
        })
    }

    public init(onEvent: @escaping DefaultOutputDeviceChangeHandler) {
        let queue = DispatchQueue(label: "com.glasseq.default-output-observer")
        self.queue = queue
        self.refreshCoalescer = DispatchRefreshCoalescer(queue: queue, delay: .milliseconds(50))
        self.onChange = onEvent
        queue.setSpecific(key: queueSpecific, value: ())
    }

    deinit {
        stop()
    }

    public func start(sendInitialValue: Bool = true) throws {
        try performOnQueue {
            try startOnQueue(sendInitialValue: sendInitialValue)
        }
    }

    public func startAsync(sendInitialValue: Bool = true) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                continuation.resume(
                    with: Result { if let self { try self.startOnQueue(sendInitialValue: sendInitialValue) } })
            }
        }
    }

    public func stop() {
        performOnQueue {
            stopOnQueue()
        }
    }

    public func stopAsync() async {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                self?.stopOnQueue()
                continuation.resume()
            }
        }
    }

    private func performOnQueue<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueSpecific) != nil {
            return try body()
        }
        return try queue.sync(execute: body)
    }

    private func startOnQueue(sendInitialValue: Bool) throws {
        guard !isStarted else {
            if sendInitialValue {
                refreshObservedOutput(sendChange: true, reason: .initial)
            }
            return
        }

        let listener = try addListener(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            address: PropertyAddress(kAudioHardwarePropertyDefaultOutputDevice),
            name: "default output"
        ) { [weak self] _, _ in
            self?.scheduleRefreshObservedOutput(reason: .defaultOutputDevice)
        }
        systemListeners.append(listener)
        isStarted = true

        refreshObservedOutput(sendChange: sendInitialValue, reason: .initial)
    }

    private func stopOnQueue() {
        removeOutputListeners()
        removeListeners(&systemListeners)
        isStarted = false
        refreshCoalescer.cancelPending()
        outputChangeTracker.reset()
    }

    private func refreshObservedOutput(
        sendChange: Bool,
        reason: DefaultOutputDeviceChangeReason
    ) {
        guard isStarted else {
            return
        }

        do {
            let output = try CoreAudioDeviceQuery.defaultOutputDevice()
            try observeOutputChanges(for: output.id)
            if outputChangeTracker.shouldSendChange(
                for: output,
                sendChange: sendChange,
                reason: reason
            ) {
                onChange(.success(output), reason)
            }
        } catch {
            removeOutputListeners()
            outputChangeTracker.reset()
            if sendChange {
                onChange(.failure(error), reason)
            }
        }
    }

    private func scheduleRefreshObservedOutput(reason: DefaultOutputDeviceChangeReason) {
        guard isStarted else { return }
        refreshCoalescer.schedule { [weak self] in
            self?.refreshObservedOutput(sendChange: true, reason: reason)
        }
    }

    private static let outputProperties:
        [(address: AudioObjectPropertyAddress, reason: DefaultOutputDeviceChangeReason, name: String)] = [
            (PropertyAddress(kAudioDevicePropertyNominalSampleRate), .nominalSampleRate, "output sample rate"),
            (PropertyAddress(kAudioDevicePropertyBufferFrameSize), .bufferFrameSize, "output buffer frame size"),
            (
                PropertyAddress(kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeOutput),
                .streamConfiguration, "output stream configuration"
            ),
            (PropertyAddress(kAudioDevicePropertyDeviceIsAlive), .deviceAlive, "output alive"),
        ]

    private func observeOutputChanges(for outputID: AudioObjectID) throws {
        guard outputID != observedOutputID || outputListeners.isEmpty else { return }
        removeOutputListeners()

        for (address, reason, name) in Self.outputProperties {
            let immediate = Self.shouldRefreshImmediately(selector: address.mSelector)
            let token = try addListener(objectID: outputID, address: address, name: name) { [weak self] _, _ in
                guard let self, self.isStarted, self.observedOutputID == outputID else { return }
                if immediate {
                    self.refreshObservedOutput(sendChange: true, reason: reason)
                    self.scheduleRefreshObservedOutput(reason: .settled)
                } else {
                    self.scheduleRefreshObservedOutput(reason: reason)
                }
            }
            outputListeners.append(token)
        }
        observedOutputID = outputID
    }

    private func addListener(
        objectID: AudioObjectID, address: AudioObjectPropertyAddress, name: String,
        listener: @escaping AudioObjectPropertyListenerBlock
    ) throws -> ListenerToken {
        var address = address
        try checkOSStatus(
            AudioObjectAddPropertyListenerBlock(objectID, &address, queue, listener),
            operation: "AudioObjectAddPropertyListenerBlock(\(name))")
        return ListenerToken(objectID: objectID, address: address, listener: listener)
    }

    static func shouldRefreshImmediately(selector: AudioObjectPropertySelector) -> Bool {
        outputProperties.first { $0.address.mSelector == selector }?.reason.requiresFreshAudioGraph == true
    }

    private func removeOutputListeners() {
        removeListeners(&outputListeners)
        observedOutputID = AudioObjectID(kAudioObjectUnknown)
    }

    private func removeListeners(_ listeners: inout [ListenerToken]) {
        for listener in listeners {
            var address = listener.address
            _ = AudioObjectRemovePropertyListenerBlock(
                listener.objectID,
                &address,
                queue,
                listener.listener
            )
        }
        listeners.removeAll()
    }
}
