import Foundation
import GlassEQCore

struct EQAnalysisSignature: Equatable, Sendable {
    static let defaultSampleRate = 48_000.0

    var sampleRate: Double
    var mode: EQMode
    var channelMode: EQChannelMode
    private let linked: EQChannelSettings
    private let left: EQChannelSettings
    private let right: EQChannelSettings

    init(profile: EQProfile, sampleRate: Double) {
        self.sampleRate = Self.effectiveSampleRate(sampleRate)
        mode = profile.mode
        channelMode = profile.channelMode
        linked = profile[channel: .linked]
        left = profile[channel: .left]
        right = profile[channel: .right]
    }

    static func effectiveSampleRate(_ sampleRate: Double) -> Double {
        guard sampleRate.isFinite, sampleRate > 0 else {
            return defaultSampleRate
        }
        return sampleRate
    }

    func hasSameResponseContent(as other: Self) -> Bool {
        func matches(_ a: EQChannelSettings, _ b: EQChannelSettings) -> Bool {
            a.filters == b.filters && a.convolution == b.convolution
        }
        return sampleRate == other.sampleRate && mode == other.mode && channelMode == other.channelMode
            && matches(linked, other.linked) && matches(left, other.left) && matches(right, other.right)
    }
}

struct EQAnalysisSnapshot: Equatable, Sendable {
    var signature: EQAnalysisSignature
    var channelMode: EQChannelMode { signature.channelMode }
    var recommendedPreampDB: Double?
    var maximumUsableFrequency: Double
    var inactiveEnabledFilterCount: Int
    var linkedPoints: [FrequencyResponsePoint] { curves[.linked]?.points ?? [] }
    var leftPoints: [FrequencyResponsePoint] { curves[.left]?.points ?? [] }
    var rightPoints: [FrequencyResponsePoint] { curves[.right]?.points ?? [] }

    private struct Curve: Equatable, Sendable {
        let source: [FrequencyResponsePoint]
        var points: [FrequencyResponsePoint] = []

        mutating func applyPreamp(_ preampDB: Double) {
            points = source.map {
                FrequencyResponsePoint(frequency: $0.frequency, magnitudeDB: preampDB + $0.magnitudeDB)
            }
        }
    }

    private var curves: [EQProfileChannel: Curve] = [:]
    private var sourcePeaks: [EQProfileChannel: Double]?

    @concurrent
    static func analyze(
        profile: EQProfile,
        sampleRate: Double,
        cancellationCheck: @Sendable () throws -> Void = { try Task.checkCancellation() }
    ) async throws -> Self {
        let response = try Self(
            profile: profile,
            sampleRate: sampleRate,
            cancellationCheck: cancellationCheck
        )
        return try await response.analyzingHeadroom(profile: profile, cancellationCheck: cancellationCheck)
    }

    @concurrent
    static func response(profile: EQProfile, sampleRate: Double) async throws -> Self {
        try Self(profile: profile, sampleRate: sampleRate, cancellationCheck: { try Task.checkCancellation() })
    }

    @concurrent
    func analyzingHeadroom(
        profile: EQProfile,
        cancellationCheck: @Sendable () throws -> Void = { try Task.checkCancellation() }
    ) async throws -> Self {
        var result = self
        var peaks: [EQProfileChannel: Double] = [:]
        for channel in profile.activeChannels {
            let settings = profile[channel: channel]
            peaks[channel] = try EQProfileAnalysis.peakMagnitudeDB(
                mode: profile.mode,
                filters: settings.filters,
                source: settings.convolution,
                preampDB: 0,
                sampleRate: signature.sampleRate,
                cancellationCheck: cancellationCheck
            )
        }
        result.sourcePeaks = peaks
        result.updateHeadroom(for: profile)
        try cancellationCheck()
        return result
    }

    private init(
        profile: EQProfile,
        sampleRate: Double,
        cancellationCheck: @Sendable () throws -> Void
    ) throws {
        try cancellationCheck()
        let sampleRate = EQAnalysisSignature.effectiveSampleRate(sampleRate)
        self.signature = EQAnalysisSignature(profile: profile, sampleRate: sampleRate)
        self.maximumUsableFrequency = EQRouteFrequencyPolicy.maximumUsableFrequency(
            sampleRate: sampleRate
        )
        self.inactiveEnabledFilterCount = EQRouteFrequencyPolicy.inactiveEnabledFilterCount(
            profile: profile,
            sampleRate: sampleRate
        )

        for channel in profile.activeChannels {
            let settings = profile[channel: channel]
            let points = try Self.responsePoints(
                mode: profile.mode, filters: settings.filters, source: settings.convolution,
                sampleRate: sampleRate, cancellationCheck: cancellationCheck
            )
            var curve = Curve(source: points)
            curve.applyPreamp(settings.preampDB)
            curves[channel] = curve
        }
        try cancellationCheck()
    }

    func updatingPreamp(profile: EQProfile, sampleRate: Double) -> Self? {
        let nextSignature = EQAnalysisSignature(profile: profile, sampleRate: sampleRate)
        guard signature.hasSameResponseContent(as: nextSignature) else {
            return nil
        }

        var updated = self
        updated.signature = nextSignature
        for channel in profile.activeChannels {
            updated.curves[channel]?.applyPreamp(profile[channel: channel].preampDB)
        }
        updated.updateHeadroom(for: profile)
        return updated
    }

    private mutating func updateHeadroom(for profile: EQProfile) {
        recommendedPreampDB = sourcePeaks?.map { channel, peak in
            profile[channel: channel].preampDB + peak
        }.max().map { profile.activePreampDB - max($0 + 0.5, 0) }
    }

    private static func responsePoints(
        mode: EQMode,
        filters: [EQFilter],
        source: EQConvolutionSource?,
        sampleRate: Double,
        cancellationCheck: @Sendable () throws -> Void
    ) rethrows -> [FrequencyResponsePoint] {
        if mode == .convolution {
            return try FrequencyResponse.points(
                for: source,
                preampDB: 0,
                sampleRate: sampleRate,
                cancellationCheck: cancellationCheck
            )
        }
        try cancellationCheck()
        let points = FrequencyResponse.points(
            for: filters,
            preampDB: 0,
            sampleRate: sampleRate
        )
        try cancellationCheck()
        return points
    }

    var hasOffScaleResponse: Bool {
        curves.values.contains { $0.points.contains { !PlotScale.magnitudeRange.contains($0.magnitudeDB) } }
    }

    func readout(at frequency: Double) -> String? {
        switch channelMode {
        case .linked:
            guard let gain = Self.plottedGain(at: frequency, in: linkedPoints) else { return nil }
            return localized("At \(localizedFrequency(frequency)): \(localizedDecibels(gain))")
        case .stereo:
            guard let left = Self.plottedGain(at: frequency, in: leftPoints),
                let right = Self.plottedGain(at: frequency, in: rightPoints)
            else { return nil }
            return localized(
                "At \(localizedFrequency(frequency)): Left \(localizedDecibels(left)), Right \(localizedDecibels(right))"
            )
        }
    }

    // The displayed response is piecewise linear in dB on a logarithmic frequency axis.
    static func plottedGain(at frequency: Double, in points: [FrequencyResponsePoint]) -> Double? {
        guard let first = points.first, frequency >= first.frequency,
            let index = points.firstIndex(where: { $0.frequency >= frequency })
        else { return nil }
        let high = points[index]
        guard high.frequency != frequency, index > 0 else { return high.magnitudeDB }
        let low = points[index - 1]
        let fraction = log(frequency / low.frequency) / log(high.frequency / low.frequency)
        return low.magnitudeDB + fraction * (high.magnitudeDB - low.magnitudeDB)
    }

    var accessibilitySummary: String {
        let preamp = recommendedPreampDB.map { localizedDecibels($0) } ?? localized("Analyzing…")
        let curveSummary: String
        switch channelMode {
        case .linked:
            let range = magnitudeRange(in: linkedPoints)
            curveSummary = localized(
                "Linked curve from \(localizedDecibels(range.lowerBound)) to \(localizedDecibels(range.upperBound)); recommended preamp \(preamp)"
            )
        case .stereo:
            let left = magnitudeRange(in: leftPoints)
            let right = magnitudeRange(in: rightPoints)
            curveSummary = localized(
                "Left curve from \(localizedDecibels(left.lowerBound)) to \(localizedDecibels(left.upperBound)); right curve from \(localizedDecibels(right.lowerBound)) to \(localizedDecibels(right.upperBound)); recommended preamp \(preamp)"
            )
        }
        guard let inactiveFilterSummary else {
            return curveSummary
        }
        return localized("\(curveSummary). \(inactiveFilterSummary)")
    }

    var inactiveFilterSummary: String? {
        guard inactiveEnabledFilterCount > 0 else {
            return nil
        }
        let count = localizedInteger(inactiveEnabledFilterCount)
        let ceiling = localizedFrequency(maximumUsableFrequency)
        if inactiveEnabledFilterCount == 1 {
            return localized("\(count) enabled filter above \(ceiling) is inactive on this route")
        }
        return localized("\(count) enabled filters above \(ceiling) are inactive on this route")
    }

    private func magnitudeRange(in points: [FrequencyResponsePoint]) -> ClosedRange<Double> {
        let magnitudes = points.map(\.magnitudeDB)
        return (magnitudes.min() ?? 0)...(magnitudes.max() ?? 0)
    }
}
