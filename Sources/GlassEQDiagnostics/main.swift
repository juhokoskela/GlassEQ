import Darwin
import Foundation
import GlassEQAudio
import GlassEQCore

let arguments = Array(CommandLine.arguments.dropFirst().drop { $0 == "--" })
if arguments.first == "dsp-benchmark" || arguments.first == "--dsp-benchmark" {
    let benchmarkArguments = arguments.dropFirst()
    let maximumCallbackBudgetPercent = benchmarkArguments.contains("--check") ? 50.0 : nil
    let curvePath = benchmarkArguments.first { $0 != "--check" }
    exit(
        runDSPBenchmark(
            curvePath: curvePath,
            maximumCallbackBudgetPercent: maximumCallbackBudgetPercent
        ) ? 0 : 1)
}

do {
    let options = try DiagnosticsOptions(arguments: arguments)
    exit(Int32(runDiagnostics(options: options)))
} catch let error as DiagnosticsArgumentError {
    print("GlassEQ diagnostics arguments failed: \(error)")
    exit(2)
} catch {
    print("GlassEQ diagnostics failed: \(error)")
    exit(1)
}

private struct DiagnosticsOptions {
    var duration: TimeInterval = 3
    var holdAfterStart: TimeInterval = 3
    var health = false
    var expectPermissionDenied = false
    var intentionalCrashAfterStart = false
    var listOutputs = false
    var outputObjectID: UInt32?

    init(arguments: [String]) throws {
        var positionalDuration: TimeInterval?
        var explicitHoldAfterStart: TimeInterval?
        var remaining = arguments.makeIterator()
        while let argument = remaining.next() {
            let parts = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let option = parts.first.map(String.init) ?? argument
            func value() throws -> String {
                if parts.count == 2 { return String(parts[1]) }
                guard let next = remaining.next() else { throw DiagnosticsArgumentError.missingValue(option) }
                return next
            }
            switch argument {
            case "--health":
                health = true
            case "--expect-permission-denied":
                expectPermissionDenied = true
            case "--intentional-crash-after-start":
                intentionalCrashAfterStart = true
            case "--list-outputs":
                listOutputs = true
            case _ where option == "--output-id":
                outputObjectID = try Self.parseObjectID(value(), option: option)
            case _ where option == "--hold-after-start":
                explicitHoldAfterStart = try Self.parseSeconds(value(), option: option)
            case let value where value.hasPrefix("--"):
                throw DiagnosticsArgumentError.unknownOption(value)
            default:
                guard positionalDuration == nil, let seconds = Double(argument), seconds.isFinite else {
                    throw DiagnosticsArgumentError.unexpectedArgument(argument)
                }
                positionalDuration = max(seconds, 0.5)
            }
        }

        duration = positionalDuration ?? 3
        holdAfterStart = explicitHoldAfterStart ?? duration
    }

    private static func parseSeconds(_ value: String, option: String) throws -> TimeInterval {
        guard let seconds = Double(value), seconds.isFinite, seconds >= 0 else {
            throw DiagnosticsArgumentError.invalidSeconds(option: option, value: value)
        }
        return seconds
    }

    private static func parseObjectID(_ value: String, option: String) throws -> UInt32 {
        guard let objectID = UInt32(value), objectID > 0 else {
            throw DiagnosticsArgumentError.invalidObjectID(option: option, value: value)
        }
        return objectID
    }
}

private enum DiagnosticsArgumentError: Error, CustomStringConvertible {
    case missingValue(String)
    case invalidSeconds(option: String, value: String)
    case invalidObjectID(option: String, value: String)
    case unknownOption(String)
    case unexpectedArgument(String)

    var description: String {
        switch self {
        case .missingValue(let option):
            "\(option) requires a value."
        case .invalidSeconds(let option, let value):
            "\(option) requires a non-negative seconds value; got \(value)."
        case .invalidObjectID(let option, let value):
            "\(option) requires a positive Core Audio object ID; got \(value)."
        case .unknownOption(let option):
            "Unknown option \(option)."
        case .unexpectedArgument(let argument):
            "Unexpected argument \(argument)."
        }
    }
}

private func runDiagnostics(options: DiagnosticsOptions) -> Int32 {
    let engine = SystemTapAudioEngine()

    do {
        if options.listOutputs {
            for output in try CoreAudioDeviceQuery.outputDevices() {
                print("\(output.id)\t\(output.name)\t\(output.uid)")
            }
            return 0
        }
        let output =
            if let objectID = options.outputObjectID {
                try CoreAudioDeviceQuery.outputDevice(id: objectID)
            } else {
                try CoreAudioDeviceQuery.defaultOutputDevice()
            }
        print("GlassEQ diagnostics")
        if options.health {
            print("Mode: health")
        }
        print("Output: \(output.name)")
        print("UID: \(output.uid)")
        print("Sample rate: \(output.nominalSampleRate)")
        print("Output channels: \(output.outputChannelCount)")
        print("Buffer frames (before tuning): \(output.bufferFrameSize)")
        if let transportType = output.transportType {
            print("Transport type: \(transportType)")
        }

        printAudioEngineStatus(.starting)
        try engine.start(output: output, profile: .flatGraphic31)
        printAudioEngineStatus(engine.status)

        if case .running(let activeOutput) = engine.state {
            print("Active buffer frames: \(activeOutput.bufferFrameSize)")
        }
        if let latencyMetadata = engine.snapshotLatencyMetadata() {
            printLatencyMetadata(latencyMetadata.physicalDevice, label: "Physical device")
            printLatencyMetadata(latencyMetadata.aggregateDevice, label: "Combined aggregate")
        }
        if options.intentionalCrashAfterStart {
            print("Intentional crash requested after engine start.")
            fflush(stdout)
            abort()
        }

        print("Engine started for \(options.holdAfterStart) seconds. Play system audio now to exercise the tap path.")
        Thread.sleep(forTimeInterval: options.holdAfterStart)
        let metrics = engine.snapshotMetrics()
        engine.stop()
        printMetrics(metrics, sampleRate: output.nominalSampleRate)
        printAudioEngineStatus(.stopped)
        print("Engine stopped cleanly.")

        if options.expectPermissionDenied {
            print("Expected permission denial, but the engine started successfully.")
            return 1
        }
        if options.health {
            print("Health: passed")
        }
        return 0
    } catch {
        engine.stop()
        let status = SystemTapAudioEngine.status(from: error)
        printAudioEngineStatus(status)
        print("GlassEQ diagnostics failed: \(error)")

        guard options.expectPermissionDenied else { return 1 }
        if case .permissionRequired = status {
            print("Expected permission denial observed.")
            return 0
        }
        print("Expected permission denial, but observed a different failure.")
        return 1
    }
}

private func printLatencyMetadata(_ metadata: AudioDeviceLatencyMetadata, label: String) {
    let nominalRate = (try? CoreAudioDeviceQuery.outputDevice(id: metadata.objectID))?.nominalSampleRate
    print("\(label) object ID: \(metadata.objectID)")
    print("\(label) nominal sample rate: \(displayed(nominalRate))")
    print("\(label) buffer frames: \(displayed(metadata.bufferFrameSize))")
    print("\(label) input stream channels: \(displayed(metadata.inputStreamChannelCounts))")
    print("\(label) output stream channels: \(displayed(metadata.outputStreamChannelCounts))")
    print("\(label) input latency: \(displayed(metadata.inputLatencyFrames))")
    print("\(label) input safety offset: \(displayed(metadata.inputSafetyOffsetFrames))")
    print("\(label) input safety offset settable: \(displayed(metadata.inputSafetyOffsetSettable))")
    print("\(label) output latency: \(displayed(metadata.outputLatencyFrames))")
    print("\(label) output safety offset: \(displayed(metadata.outputSafetyOffsetFrames))")
    print("\(label) output safety offset settable: \(displayed(metadata.outputSafetyOffsetSettable))")
}

private func displayed<Value>(_ value: Value?) -> String {
    value.map { String(describing: $0) } ?? "unavailable"
}

private func printAudioEngineStatus(_ status: AudioEngineStatus) {
    switch status {
    case .stopped:
        print("Status: stopped")
    case .starting:
        print("Status: starting")
    case .running(let output):
        print("Status: running")
        print("Status output: \(output.name)")
    case .permissionRequired(let failure):
        print("Status: permission required")
        printAudioEngineFailure(failure)
    case .failed(let failure):
        print("Status: failed")
        printAudioEngineFailure(failure)
    }
}

private func printAudioEngineFailure(_ failure: AudioEngineFailure) {
    print("Failure category: \(failure.category)")
    print("Failure message: \(failure.userMessage)")
    print("Failure operation: \(failure.operation)")
    if let status = failure.status { print("Failure OSStatus: \(formatOSStatus(status))") }
    if let statusFourCC = failure.statusFourCC { print("Failure FourCC: \(statusFourCC)") }
}

private func printMetrics(_ metrics: AudioEngineMetrics, sampleRate: Double) {
    print("Captured frames: \(metrics.capturedFrames)")
    print("Played frames: \(metrics.playedFrames)")
    print("Playback underrun frames: \(metrics.playbackUnderrunFrames)")
    print("Dropped input frames: \(metrics.droppedInputFrames)")
    print("Saturated samples: \(metrics.saturatedSamples)")
    print("Input timestamp jumps: \(metrics.inputTimestampDiscontinuities)")
    print("Output timestamp jumps: \(metrics.outputTimestampDiscontinuities)")
    print("Paired timestamp jumps: \(metrics.pairedTimestampDiscontinuities)")
    if metrics.pairedTimestampDiscontinuities > 0 {
        printJump(
            "Last input jump", frames: metrics.lastInputTimestampJumpFrames,
            errorNS: metrics.lastInputHostIntervalErrorNanoseconds)
        printJump(
            "Last output jump", frames: metrics.lastOutputTimestampJumpFrames,
            errorNS: metrics.lastOutputHostIntervalErrorNanoseconds)
    }
    printSummary("Paired jump interval", metrics.timestampJumpInterval)
    print("Max capture callback frames: \(metrics.maximumCaptureCallbackFrames)")
    print("Max playback callback frames: \(metrics.maximumPlaybackCallbackFrames)")
    print("Render deadline misses: \(metrics.renderDeadlineMisses)")
    print("Start starvations: \(metrics.callbackStartStarvations)")
    print("Render overruns: \(metrics.renderOverruns)")
    printExtremeDuration("Callback start late", metrics.renderTiming.callbackStartLateness)
    if metrics.renderTiming.directHead.observations > 0 {
        printExtremeDuration("FIR head", metrics.renderTiming.directHead)
        printExtremeDuration("FIR tail", metrics.renderTiming.tailWork)
        print(
            "Tail completion slack: \(metrics.renderTiming.minimumTailCompletionSlackFrames) frames minimum, \(metrics.renderTiming.tailDeadlineMisses) misses"
        )
    }
    printExtremeDuration("Total render", metrics.renderTiming.totalRender)
    printExtremeDuration("Completion late", metrics.renderTiming.completionLateness)
    printSummary("Tap-to-output latency", metrics.tapToOutputLatency)
    printSummary("Input age", metrics.inputAge, sampleRate: sampleRate)
    printSummary("Output lead", metrics.outputLead, sampleRate: sampleRate)
}

private func printJump(_ label: String, frames: Double, errorNS: Int64) {
    print(String(format: "\(label): %+.3f frames, host interval error %+.3f ms", frames, Double(errorNS) / 1_000_000))
}

private func printSummary(_ label: String, _ summary: AudioDurationSummary, sampleRate: Double? = nil) {
    guard summary.observations > 0 else {
        print("\(label): unavailable")
        return
    }
    let avgMs = summary.averageNanoseconds / 1_000_000
    let minMs = Double(summary.minimumNanoseconds) / 1_000_000
    let maxMs = Double(summary.maximumNanoseconds) / 1_000_000
    if let sampleRate {
        let frames = summary.averageNanoseconds * sampleRate / 1_000_000_000
        print(String(format: "\(label): %.3f ms average, %.3f frames, %.3f to %.3f ms", avgMs, frames, minMs, maxMs))
    } else {
        print(String(format: "\(label): %.3f ms average, %.3f to %.3f ms", avgMs, minMs, maxMs))
    }
}

private func printExtremeDuration(_ label: String, _ timing: AudioDurationPercentiles) {
    guard timing.observations > 0 else {
        print("\(label): unavailable")
        return
    }
    print(
        String(
            format: "\(label): %.3f us p99.99, %.3f us maximum over %llu published callbacks",
            Double(timing.p9999Nanoseconds) / 1_000,
            Double(timing.maximumNanoseconds) / 1_000,
            timing.observations
        ))
}
