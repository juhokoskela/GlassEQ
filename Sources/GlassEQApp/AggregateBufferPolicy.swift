import Foundation
import GlassEQAudio
import GlassEQCore
import GlassEQSettingsIPC

struct AggregateBufferSelection: Equatable, Sendable {
    var mode: SettingsAggregateBufferMode
    var frameSize: UInt32
    var automaticFrameSize: UInt32
}

@MainActor
final class AggregateBufferPolicyStore {
    static let maximumStoreBytes = 262_144
    static let maximumRecordCount = ProfilePersistence.maxBufferPreferenceCount

    private enum PersistenceError: Error {
        case storeTooLarge
        case tooManyRecords
    }

    private struct Record: Codable, Equatable {
        var route: AggregateAudioRouteFingerprint
        var mode: SettingsAggregateBufferMode
        var automaticFrameSize: UInt32
        var failureWindowStartedAt: Date?
        var failureCount: Int
        var cleanSessionCount: Int

        init(route: AggregateAudioRouteFingerprint) {
            self.route = route
            mode = .automatic
            automaticFrameSize = 16
            failureCount = 0
            cleanSessionCount = 0
        }

        private enum CodingKeys: String, CodingKey {
            case route
            case mode
            case automaticFrameSize
            case failureWindowStartedAt
            case failureCount
            case cleanSessionCount
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            route = try container.decode(AggregateAudioRouteFingerprint.self, forKey: .route)
            mode = try container.decode(SettingsAggregateBufferMode.self, forKey: .mode)
            automaticFrameSize = try container.decode(UInt32.self, forKey: .automaticFrameSize)
            failureWindowStartedAt = try container.decodeIfPresent(Date.self, forKey: .failureWindowStartedAt)
            failureCount = try container.decodeIfPresent(Int.self, forKey: .failureCount) ?? 0
            cleanSessionCount = try container.decodeIfPresent(Int.self, forKey: .cleanSessionCount) ?? 0
        }
    }

    private struct Document: Codable {
        static let schemaVersion = 2

        var schemaVersion: Int
        var records: [Record]
    }

    var libraryChoices: [OutputBufferPreference]? {
        didSet {
            libraryModes = libraryChoices.map {
                Dictionary($0.map { ($0.route, $0.mode) }, uniquingKeysWith: { first, _ in first })
            }
        }
    }
    private var libraryModes: [AggregateAudioRouteFingerprint: AggregateBufferMode]?

    var fixedChoices: [OutputBufferPreference] {
        if let libraryChoices { return libraryChoices }
        var seen = Set<AggregateAudioRouteFingerprint>()
        return records.compactMap { record in
            guard seen.insert(record.route).inserted, record.mode != .automatic else { return nil }
            return OutputBufferPreference(route: record.route, mode: record.mode)
        }
    }

    private let url: URL
    private var records: [Record]

    static let failureWindow: TimeInterval = 5 * 60
    static let cleanSessionsBeforeRetry = 3

    init(url: URL) {
        self.url = url
        self.records = Self.load(from: url)
    }

    static func defaultURL() -> URL {
        let baseURL =
            FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? FileManager.default.temporaryDirectory
        return
            baseURL
            .appendingPathComponent("GlassEQ", isDirectory: true)
            .appendingPathComponent("aggregate-buffer-policy.json")
    }

    func selection(
        for route: AggregateAudioRouteFingerprint,
        isBluetooth: Bool = false
    ) -> AggregateBufferSelection {
        selection(for: route, record: records.first { $0.route == route }, isBluetooth: isBluetooth)
    }

    private func selection(
        for route: AggregateAudioRouteFingerprint, record: Record?, isBluetooth: Bool = false
    ) -> AggregateBufferSelection {
        let mode = libraryModes.map { $0[route] ?? .automatic } ?? record?.mode ?? .automatic
        let automaticFrameSize = max(
            record?.automaticFrameSize ?? 16,
            Self.defaultFrameSize(isBluetooth: isBluetooth)
        )
        return AggregateBufferSelection(
            mode: mode,
            frameSize: mode.fixedFrameSize ?? automaticFrameSize,
            automaticFrameSize: automaticFrameSize
        )
    }

    func selectionSnapshot() -> [AggregateAudioRouteFingerprint: AggregateBufferSelection] {
        var snapshot: [AggregateAudioRouteFingerprint: AggregateBufferSelection] = [:]
        for record in records where snapshot[record.route] == nil {
            snapshot[record.route] = selection(for: record.route, record: record)
        }
        for choice in libraryChoices ?? [] where snapshot[choice.route] == nil {
            snapshot[choice.route] = selection(for: choice.route, record: nil)
        }
        return snapshot
    }

    func setMode(
        _ mode: SettingsAggregateBufferMode,
        for route: AggregateAudioRouteFingerprint
    ) throws {
        let effectiveMode = selection(for: route).mode
        try update(route: route) { record in
            guard record.mode != mode || effectiveMode != mode else {
                return
            }
            record.mode = mode
            record.failureWindowStartedAt = nil
            record.failureCount = 0
            record.cleanSessionCount = 0
        }
    }

    @discardableResult
    func recordAutomaticFailure(
        for route: AggregateAudioRouteFingerprint,
        isBluetooth: Bool = false,
        occurrences: UInt64 = 1,
        at now: Date = Date()
    ) throws -> UInt32? {
        guard occurrences > 0,
            selection(for: route).mode == .automatic
        else {
            return nil
        }
        var resultingFrameSize: UInt32?
        try update(route: route) { record in
            let windowAge = record.failureWindowStartedAt.map {
                now.timeIntervalSince($0)
            }
            if let windowAge,
                windowAge >= 0,
                windowAge <= Self.failureWindow
            {
                record.failureCount += Int(clamping: occurrences)
            } else {
                record.failureWindowStartedAt = now
                record.failureCount = Int(clamping: occurrences)
            }
            record.cleanSessionCount = 0

            guard record.failureCount >= 2 else {
                return
            }
            record.failureWindowStartedAt = nil
            record.failureCount = 0
            guard
                let nextFrameSize = Self.nextFrameSize(
                    after: max(record.automaticFrameSize, Self.defaultFrameSize(isBluetooth: isBluetooth))
                )
            else {
                return
            }
            record.automaticFrameSize = nextFrameSize
            resultingFrameSize = nextFrameSize
        }
        return resultingFrameSize
    }

    @discardableResult
    func recordCleanAutomaticSession(
        for route: AggregateAudioRouteFingerprint,
        isBluetooth: Bool = false
    ) throws -> UInt32? {
        let selection = selection(for: route, isBluetooth: isBluetooth)
        guard selection.mode == .automatic,
            selection.automaticFrameSize > Self.defaultFrameSize(isBluetooth: isBluetooth)
        else {
            return nil
        }
        var resultingFrameSize: UInt32?
        try update(route: route) { record in
            record.failureWindowStartedAt = nil
            record.failureCount = 0
            record.cleanSessionCount += 1
            guard record.cleanSessionCount >= Self.cleanSessionsBeforeRetry,
                let previousFrameSize = Self.previousAutomaticFrameSize(
                    before: record.automaticFrameSize
                )
            else {
                return
            }
            record.automaticFrameSize = previousFrameSize
            record.cleanSessionCount = 0
            resultingFrameSize = previousFrameSize
        }
        return resultingFrameSize
    }

    func retryAutomaticBuffer(
        for route: AggregateAudioRouteFingerprint,
        isBluetooth: Bool = false
    ) throws {
        try update(route: route) { record in
            record.mode = .automatic
            record.automaticFrameSize = Self.defaultFrameSize(isBluetooth: isBluetooth)
            record.failureWindowStartedAt = nil
            record.failureCount = 0
            record.cleanSessionCount = 0
        }
    }

    private func update(
        route: AggregateAudioRouteFingerprint,
        _ update: (inout Record) -> Void
    ) throws {
        guard route.isValid else {
            return
        }
        let index = records.firstIndex { $0.route == route }
        let previous = index.map { records[$0] } ?? Record(route: route)
        var record = previous
        update(&record)
        guard record != previous else { return }

        var updated = records
        if let index {
            updated[index] = record
        } else {
            guard records.count < Self.maximumRecordCount else { throw PersistenceError.tooManyRecords }
            updated.append(record)
        }
        try write(updated)
        records = updated
    }

    private func write(_ records: [Record]) throws {
        let document = Document(
            schemaVersion: Document.schemaVersion,
            records: records.sorted {
                ($0.route.outputDeviceUID, $0.route.nativeOutputStreamIndex, $0.route.nominalSampleRate)
                    < ($1.route.outputDeviceUID, $1.route.nativeOutputStreamIndex, $1.route.nominalSampleRate)
            }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(document)
        guard data.count <= Self.maximumStoreBytes else {
            throw PersistenceError.storeTooLarge
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }

    private static func load(from url: URL) -> [Record] {
        guard
            let data = try? Data(
                contentsOf: url, maximumBytes: maximumStoreBytes,
                tooLarge: { _ in
                    PersistenceError.storeTooLarge
                }),
            let document = try? JSONDecoder().decode(Document.self, from: data),
            document.schemaVersion == Document.schemaVersion,
            document.records.count <= maximumRecordCount
        else {
            return []
        }
        return document.records.compactMap { record in
            guard record.route.isValid,
                [16, 32, 64, 128].contains(record.automaticFrameSize)
            else {
                return nil
            }
            var record = record
            record.failureCount = min(max(record.failureCount, 0), 1)
            record.cleanSessionCount = min(
                max(record.cleanSessionCount, 0),
                Self.cleanSessionsBeforeRetry - 1
            )
            return record
        }
    }

    nonisolated static func defaultFrameSize(isBluetooth: Bool) -> UInt32 {
        isBluetooth ? 64 : 16
    }

    nonisolated static func nextFrameSize(after frameSize: UInt32) -> UInt32? {
        [32, 64, 128].first { $0 > frameSize }
    }

    private static func previousAutomaticFrameSize(before frameSize: UInt32) -> UInt32? {
        [64, 32, 16].first { $0 < frameSize }
    }
}
