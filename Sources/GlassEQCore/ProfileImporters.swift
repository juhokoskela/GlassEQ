import Foundation

public struct ProfileImportLimits: Equatable, Sendable {
    public var maxUTF8Bytes: Int
    public var maxLineCount: Int
    public var maxFiltersPerChannel: Int
    public var maxTotalFilters: Int
    public var maxMagnitudePoints: Int
    public var frequencyRange: ClosedRange<Double>
    public var gainRange: ClosedRange<Double>
    public var preampRange: ClosedRange<Double>
    public var qRange: ClosedRange<Double>

    public init(
        maxUTF8Bytes: Int,
        maxLineCount: Int,
        maxFiltersPerChannel: Int,
        maxTotalFilters: Int,
        frequencyRange: ClosedRange<Double>,
        gainRange: ClosedRange<Double>,
        preampRange: ClosedRange<Double>,
        qRange: ClosedRange<Double>,
        maxMagnitudePoints: Int = 2_048
    ) {
        self.maxUTF8Bytes = maxUTF8Bytes
        self.maxLineCount = maxLineCount
        self.maxFiltersPerChannel = maxFiltersPerChannel
        self.maxTotalFilters = maxTotalFilters
        self.maxMagnitudePoints = maxMagnitudePoints
        self.frequencyRange = frequencyRange
        self.gainRange = gainRange
        self.preampRange = preampRange
        self.qRange = qRange
    }

    public static let `default` = ProfileImportLimits(
        maxUTF8Bytes: 1_048_576,
        maxLineCount: 10_000,
        maxFiltersPerChannel: 128,
        maxTotalFilters: 256,
        frequencyRange: 1...24_000,
        gainRange: -120...120,
        preampRange: -120...120,
        qRange: 0.01...100
    )
}

public enum ProfileImportError: Error, Equatable, Sendable, LocalizedError {
    case noSupportedFilters
    case mixedEqualizerAPOFormats(graphicEQLine: Int, filterLine: Int)
    case unsupportedEqualizerAPOFilter(line: Int, kind: String?)
    case unsupportedREWFilter(line: Int, kind: String?)
    case unsupportedFilterParameters(line: Int, format: String, parameters: String)
    case unsupportedEqualizerAPOChannel(line: Int, selectors: String?)
    case multipleEqualizerAPOGraphicEQ(line: Int, channel: String)
    case inputTooLarge(byteCount: Int, maximum: Int)
    case tooManyLines(lineCount: Int, maximum: Int)
    case invalidNumber(line: Int, field: String, value: String)
    case missingNumber(line: Int, field: String)
    case valueOutOfRange(line: Int, field: String, value: Double, range: ClosedRange<Double>)
    case tooManyFilters(line: Int, channel: String, count: Int, maximum: Int)
    case tooManyTotalFilters(line: Int, count: Int, maximum: Int)
    case tooManyMagnitudePoints(line: Int, count: Int, maximum: Int)
    case insufficientMagnitudePoints(line: Int, count: Int, minimum: Int)
    case duplicateMagnitudeFrequency(line: Int, frequency: Double)

    public var errorDescription: String? {
        switch self {
        case .noSupportedFilters:
            return "No supported filters were found in the imported profile."
        case let .mixedEqualizerAPOFormats(graphicEQLine, filterLine):
            return
                "Line \(graphicEQLine) contains GraphicEQ, but line \(filterLine) contains a Filter directive. Import one EqualizerAPO format at a time."
        case let .unsupportedEqualizerAPOFilter(line, kind):
            if let kind {
                return "Line \(line) uses unsupported enabled EqualizerAPO filter kind \(kind)."
            }
            return "Line \(line) is missing a supported enabled EqualizerAPO filter kind."
        case let .unsupportedREWFilter(line, kind):
            if let kind {
                return "Line \(line) uses unsupported enabled REW filter kind \(kind)."
            }
            return "Line \(line) is missing a supported enabled REW filter kind."
        case let .unsupportedFilterParameters(line, format, parameters):
            return "Line \(line) uses unsupported \(format) filter parameters: \(parameters)."
        case let .unsupportedEqualizerAPOChannel(line, selectors):
            if let selectors {
                return "Line \(line) selects unsupported EqualizerAPO channels \(selectors)."
            }
            return "Line \(line) is missing an EqualizerAPO channel selector."
        case let .multipleEqualizerAPOGraphicEQ(line, channel):
            return
                "Line \(line) adds a second GraphicEQ stage to the \(channel) channel, which cannot be imported without changing its response."
        case let .inputTooLarge(byteCount, maximum):
            return "Imported profile is \(byteCount) UTF-8 bytes, which exceeds the \(maximum)-byte limit."
        case let .tooManyLines(lineCount, maximum):
            return "Imported profile has \(lineCount) lines, which exceeds the \(maximum)-line limit."
        case let .invalidNumber(line, field, value):
            return "Line \(line) has an invalid \(field) value: \(value)."
        case let .missingNumber(line, field):
            return "Line \(line) is missing a numeric \(field) value."
        case let .valueOutOfRange(line, field, value, range):
            return
                "Line \(line) has \(field) \(format(value)), outside the allowed range \(format(range.lowerBound))...\(format(range.upperBound))."
        case let .tooManyFilters(line, channel, count, maximum):
            return "Line \(line) adds filter \(count) to \(channel), which exceeds the \(maximum)-filter channel limit."
        case let .tooManyTotalFilters(line, count, maximum):
            return "Line \(line) adds filter \(count), which exceeds the \(maximum)-filter total limit."
        case let .tooManyMagnitudePoints(line, count, maximum):
            return "Line \(line) contains \(count) magnitude points, which exceeds the \(maximum)-point limit."
        case let .insufficientMagnitudePoints(line, count, minimum):
            return "Line \(line) contains \(count) magnitude points, but GraphicEQ requires at least \(minimum)."
        case let .duplicateMagnitudeFrequency(line, frequency):
            return "Line \(line) contains duplicate frequency \(format(frequency))."
        }
    }

    private func format(_ value: Double) -> String {
        String(format: "%g", value)
    }
}

public enum EQProfileTextImporter {
    private enum ImportChannel {
        case linked, leftAndRight, left, right

        init(selectors: ArraySlice<String>, line: Int) throws {
            let tokens = selectors.flatMap { $0.split(separator: ",").map { $0.uppercased() } }
            if tokens == ["ALL"] {
                self = .linked
                return
            }
            var left = false
            var right = false
            for token in tokens {
                switch token {
                case "L", "LEFT", "1": left = true
                case "R", "RIGHT", "2": right = true
                default:
                    throw ProfileImportError.unsupportedEqualizerAPOChannel(
                        line: line, selectors: selectors.joined(separator: " "))
                }
            }
            guard left || right else {
                throw ProfileImportError.unsupportedEqualizerAPOChannel(line: line, selectors: nil)
            }
            self = left && right ? .leftAndRight : (left ? .left : .right)
        }
    }

    private struct Channels {
        var linked = EQChannelSettings(preampDB: 0, filters: [])
        var left = EQChannelSettings(preampDB: 0, filters: [])
        var right = EQChannelSettings(preampDB: 0, filters: [])
        private var channelMode: EQChannelMode?

        mutating func update(
            _ selection: ImportChannel,
            _ body: (inout EQChannelSettings, String) throws -> Void
        ) rethrows {
            if selection == .linked {
                channelMode = channelMode ?? .linked
                try body(&linked, "linked")
            } else {
                channelMode = .stereo
            }
            if selection != .right { try body(&left, "left") }
            if selection != .left { try body(&right, "right") }
        }

        func profile(name: String) throws -> EQProfile {
            guard let channelMode else { throw ProfileImportError.noSupportedFilters }
            var left = left
            var right = right
            let mode: EQMode
            if case .magnitudeCurve(let curve) = left.convolution ?? right.convolution {
                mode = .convolution
                if left.convolution == nil || right.convolution == nil {
                    let points = curve.points.map { EQMagnitudePoint(frequency: $0.frequency, gainDB: 0) }
                    let identity = EQConvolutionSource.magnitudeCurve(MagnitudeCurveSource(points: points))
                    left.convolution = left.convolution ?? identity
                    right.convolution = right.convolution ?? identity
                }
            } else {
                let leftMode = inferredMode(filters: left.filters)
                mode = leftMode == inferredMode(filters: right.filters) ? leftMode : .parametric
            }
            var profile = EQProfile(name: name, mode: mode, channelMode: channelMode, filters: [])
            profile[channel: .linked] = linked
            profile[channel: .left] = left
            profile[channel: .right] = right
            return profile
        }
    }

    public static func importAutoEQ(
        _ text: String,
        profileName: String = "Imported AutoEQ",
        limits: ProfileImportLimits = .default
    ) throws -> EQProfile {
        try validateInput(text, limits: limits)
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let isGraphic = try isGraphicEQ(lines)
        var channels = Channels()
        var selection = ImportChannel.linked
        var filterCount = 0
        for (index, raw) in lines.enumerated() {
            let lineNumber = index + 1
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let fields = isGraphic ? tokens(in: line) : equalizerAPOTokens(in: line)
            let command = fields.first
            if command?.caseInsensitiveCompare("Channel") == .orderedSame {
                selection = try ImportChannel(selectors: fields.dropFirst(), line: lineNumber)
            } else if isGraphic
                ? line.lowercased().hasPrefix("preamp") : command?.caseInsensitiveCompare("Preamp") == .orderedSame
            {
                let value = try preamp(in: fields, line: lineNumber)
                try validate(value, in: limits.preampRange, field: "preamp", line: lineNumber)
                try channels.update(selection) { channel, name in
                    channel.preampDB += value
                    let field = name == "linked" ? "preamp" : "\(name) preamp"
                    try validate(channel.preampDB, in: limits.preampRange, field: field, line: lineNumber)
                }
            } else if isGraphic, line.lowercased().hasPrefix("graphiceq"), let colon = line.firstIndex(of: ":") {
                let points = try magnitudePoints(
                    in: line[line.index(after: colon)...], line: lineNumber, limits: limits)
                try channels.update(selection) { channel, name in
                    guard channel.convolution == nil else {
                        throw ProfileImportError.multipleEqualizerAPOGraphicEQ(
                            line: lineNumber, channel: name == "linked" ? "left" : name)
                    }
                    channel.convolution = .magnitudeCurve(MagnitudeCurveSource(points: points))
                }
            } else if !isGraphic, command?.caseInsensitiveCompare("Filter") == .orderedSame,
                let filter = try parseFilter(fields, format: .equalizerAPO, line: lineNumber, limits: limits)
            {
                try channels.update(selection) { channel, name in
                    try append(
                        filter, to: &channel.filters, channelName: name, line: lineNumber,
                        limits: limits, totalFilterCount: filterCount)
                }
                filterCount += 1
            }
        }
        if isGraphic, channels.left.convolution == nil, channels.right.convolution == nil {
            throw ProfileImportError.noSupportedFilters
        }
        return try channels.profile(name: profileName)
    }

    private static func isGraphicEQ(_ lines: [Substring]) throws -> Bool {
        var graphicLine: Int?
        var filterLine: Int?
        for (index, raw) in lines.enumerated() {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            if line.lowercased().hasPrefix("graphiceq") {
                graphicLine = graphicLine ?? index + 1
            } else {
                let fields = tokens(in: line)
                if fields.first?.lowercased() == "filter", !fields.contains(where: { $0.lowercased() == "off" }) {
                    filterLine = filterLine ?? index + 1
                }
            }
        }
        if let graphicLine, let filterLine {
            throw ProfileImportError.mixedEqualizerAPOFormats(graphicEQLine: graphicLine, filterLine: filterLine)
        }

        return graphicLine != nil
    }

    private static func magnitudePoints(in declarations: Substring, line: Int, limits: ProfileImportLimits) throws
        -> [EQMagnitudePoint]
    {
        var points: [EQMagnitudePoint] = []
        var frequencies = Set<Double>()
        for pair in declarations.split(separator: ";") {
            let fields = pair.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2 else {
                throw ProfileImportError.missingNumber(line: line, field: "GraphicEQ frequency/gain pair")
            }
            let frequency = try parseNumber(String(fields[0]), field: "frequency", line: line)
            let gain = try parseNumber(String(fields[1]), field: "gain", line: line)
            try validate(frequency, in: limits.frequencyRange, field: "frequency", line: line)
            try validate(gain, in: limits.gainRange, field: "gain", line: line)
            guard frequencies.insert(frequency).inserted else {
                throw ProfileImportError.duplicateMagnitudeFrequency(line: line, frequency: frequency)
            }
            guard points.count < limits.maxMagnitudePoints else {
                throw ProfileImportError.tooManyMagnitudePoints(
                    line: line, count: points.count + 1, maximum: limits.maxMagnitudePoints)
            }
            points.append(EQMagnitudePoint(frequency: frequency, gainDB: gain))
        }
        guard points.count >= 2 else {
            throw ProfileImportError.insufficientMagnitudePoints(line: line, count: points.count, minimum: 2)
        }
        return points.sorted { $0.frequency < $1.frequency }
    }

    public static func importREW(
        _ text: String,
        profileName: String = "Imported REW",
        limits: ProfileImportLimits = .default
    ) throws -> EQProfile {
        try validateInput(text, limits: limits)
        var filters: [EQFilter] = []
        for (index, raw) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let fields = tokens(in: String(raw))
            guard fields.first?.caseInsensitiveCompare("Filter") == .orderedSame, fields.count > 1,
                Int(fields[1]) != nil,
                let filter = try parseFilter(fields, format: .rew, line: index + 1, limits: limits)
            else { continue }
            try append(
                filter, to: &filters, channelName: "linked", line: index + 1,
                limits: limits, totalFilterCount: filters.count)
        }
        guard !filters.isEmpty else { throw ProfileImportError.noSupportedFilters }
        return EQProfile(name: profileName, mode: inferredMode(filters: filters), filters: filters)
    }

    private enum FilterFormat: String {
        case equalizerAPO = "EqualizerAPO"
        case rew = "REW"
    }

    private static func tokens(in line: String) -> [String] {
        line.replacingOccurrences(of: ":", with: " ").split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private static func equalizerAPOTokens(in line: String) -> [String] {
        guard line.contains("\u{00A0}"),
            let match = line.firstMatch(of: /(?i)\bFc\s*+([-+0-9.,eE\u{00A0}]++)\s*+Hz\b/),
            match.1.contains("\u{00A0}")
        else { return tokens(in: line) }
        var normalized = line
        let frequency = match.1.filter { $0 != "\u{00A0}" }
        normalized.replaceSubrange(match.range, with: "Fc \(frequency) Hz")
        return tokens(in: normalized)
    }

    private static func parseFilter(
        _ tokens: [String], format: FilterFormat, line: Int, limits: ProfileImportLimits
    ) throws -> EQFilter? {
        if tokens.contains(where: {
            $0.caseInsensitiveCompare("OFF") == .orderedSame
                || (format == .rew && $0.caseInsensitiveCompare("None") == .orderedSame)
        }) {
            return nil
        }
        let kindToken = tokens.firstIndex(where: { $0.caseInsensitiveCompare("ON") == .orderedSame }).flatMap {
            tokens.dropFirst($0 + 1).first
        }
        guard let kindToken, let kind = filterKind(kindToken, format: format)
        else {
            switch format {
            case .rew: throw ProfileImportError.unsupportedREWFilter(line: line, kind: kindToken)
            case .equalizerAPO: throw ProfileImportError.unsupportedEqualizerAPOFilter(line: line, kind: kindToken)
            }
        }
        if let parameters = unsupportedFilterParameters(in: tokens, kindToken: kindToken) {
            throw ProfileImportError.unsupportedFilterParameters(
                line: line, format: format.rawValue, parameters: parameters)
        }
        let fc =
            try optionalValue(
                after: "Fc", in: tokens, field: "frequency", line: line, equalizerAPOFrequency: format == .equalizerAPO)
            ?? optionalValue(after: "F", in: tokens, field: "frequency", line: line)
        guard
            let frequency = try fc
                ?? (format == .rew ? value(beforeUnit: "Hz", in: tokens, field: "frequency", line: line) : nil)
        else { throw ProfileImportError.missingNumber(line: line, field: "frequency") }
        try validate(frequency, in: limits.frequencyRange, field: "frequency", line: line)
        let gain: Double
        switch format {
        case .rew: gain = try value(beforeUnit: "dB", in: tokens, field: "gain", line: line) ?? 0
        case .equalizerAPO: gain = try optionalValue(after: "Gain", in: tokens, field: "gain", line: line) ?? 0
        }
        try validate(gain, in: limits.gainRange, field: "gain", line: line)
        let q = try optionalValue(after: "Q", in: tokens, field: "Q", line: line)
        var filter = EQFilter(kind: kind, frequency: frequency, gainDB: gain)
        if let q {
            filter.q = q
        } else if ["LSQ", "HSQ"].contains(kindToken.uppercased()) {
            throw ProfileImportError.missingNumber(line: line, field: "Q")
        }
        if format == .equalizerAPO, kind == .lowShelf || kind == .highShelf {
            normalizeEqualizerAPOShelf(&filter, token: kindToken, explicitQ: q)
        }
        try validate(filter.q, in: limits.qRange, field: "Q", line: line)
        if filter.frequency != frequency {
            try validate(filter.frequency, in: limits.frequencyRange, field: "frequency", line: line)
        }
        return filter
    }

    private static func normalizeEqualizerAPOShelf(_ filter: inout EQFilter, token: String, explicitQ: Double?) {
        let amplitude = pow(10, filter.gainDB / 40)
        let shelfTerm = amplitude + 1 / amplitude
        if let q = explicitQ {
            // LS and HS with Q specify a corner. LSC and HSC already specify the center.
            guard !token.uppercased().hasSuffix("C") else { return }
            let inverseSlope = 1 + (1 / (q * q) - 2) / shelfTerm
            let factor = pow(10, abs(filter.gainDB) / 80 * inverseSlope)
            filter.frequency = filter.kind == .lowShelf ? filter.frequency * factor : filter.frequency / factor
        } else {
            // Without Q, all four spellings use the supplied center and RBJ shelf slope 0.9.
            filter.q = 1 / sqrt(2 + shelfTerm * (1 / 0.9 - 1))
        }
    }

    private static func filterKind(_ token: String, format: FilterFormat) -> FilterKind? {
        switch (token.uppercased(), format) {
        case ("PK", _), ("PEQ", _), ("MODAL", .rew):
            return .peak
        case ("LS", _), ("LSC", _), ("LSQ", .rew):
            return .lowShelf
        case ("HS", _), ("HSC", _), ("HSQ", .rew):
            return .highShelf
        case ("HP", _), ("HPQ", _):
            return .highPass
        case ("LP", _), ("LPQ", _):
            return .lowPass
        default:
            return nil
        }
    }

    private static func unsupportedFilterParameters(
        in tokens: [String],
        kindToken: String
    ) -> String? {
        if tokens.contains(where: { $0.caseInsensitiveCompare("BW") == .orderedSame })
            || tokens.contains(where: { $0.caseInsensitiveCompare("Oct") == .orderedSame })
        {
            return "BW Oct"
        }

        guard
            let kindIndex = tokens.firstIndex(where: {
                $0.caseInsensitiveCompare(kindToken) == .orderedSame
            }),
            let frequencyIndex = tokens[(kindIndex + 1)...].firstIndex(where: {
                $0.caseInsensitiveCompare("Fc") == .orderedSame
                    || $0.caseInsensitiveCompare("F") == .orderedSame
            }),
            frequencyIndex > kindIndex + 1
        else {
            return nil
        }

        return tokens[(kindIndex + 1)..<frequencyIndex].joined(separator: " ")
    }

    private static func optionalValue(
        after label: String, in tokens: [String], field: String, line: Int, equalizerAPOFrequency: Bool = false
    ) throws -> Double? {
        guard let index = tokens.firstIndex(where: { $0.caseInsensitiveCompare(label) == .orderedSame }) else {
            return nil
        }
        guard tokens.indices.contains(index + 1) else {
            throw ProfileImportError.missingNumber(line: line, field: field)
        }

        let token = tokens[index + 1]
        let value = try parseNumber(token, field: field, line: line)
        return equalizerAPOFrequency && isGroupedEqualizerAPOFrequency(token) ? (value * 1_000).rounded() : value
    }

    private static func preamp(in tokens: [String], line: Int) throws -> Double {
        if let value = try optionalValue(after: "Preamp", in: tokens, field: "preamp", line: line) { return value }
        for token in tokens.dropFirst() {
            if let value = try parseNumberIfPresent(token, field: "preamp", line: line) { return value }
        }
        throw ProfileImportError.missingNumber(line: line, field: "preamp")
    }

    private static func value(beforeUnit unit: String, in tokens: [String], field: String, line: Int) throws -> Double?
    {
        guard let index = tokens.firstIndex(where: { $0.caseInsensitiveCompare(unit) == .orderedSame }),
            index > tokens.startIndex
        else {
            return nil
        }
        return try parseNumber(tokens[index - 1], field: field, line: line)
    }

    private static func parseNumber(_ token: String, field: String, line: Int) throws -> Double {
        guard let value = try parseNumberIfPresent(token, field: field, line: line) else {
            throw ProfileImportError.invalidNumber(line: line, field: field, value: token)
        }
        return value
    }

    private static func parseNumberIfPresent(_ token: String, field: String, line: Int) throws -> Double? {
        let unsigned = token.hasPrefix("+") || token.hasPrefix("-") ? token.dropFirst() : token[...]
        guard !unsigned.lowercased().hasPrefix("0x") else {
            throw ProfileImportError.invalidNumber(line: line, field: field, value: token)
        }
        let normalized =
            token.contains(",") && !token.contains(".") && token.count(where: { $0 == "," }) == 1
            ? token.replacingOccurrences(of: ",", with: ".") : token
        guard let value = Double(normalized) else { return nil }
        guard value.isFinite else {
            throw ProfileImportError.invalidNumber(line: line, field: field, value: token)
        }
        return value
    }

    private static func validate(_ value: Double, in range: ClosedRange<Double>, field: String, line: Int) throws {
        guard value.isFinite else {
            throw ProfileImportError.invalidNumber(line: line, field: field, value: String(value))
        }
        guard range.contains(value) else {
            throw ProfileImportError.valueOutOfRange(line: line, field: field, value: value, range: range)
        }
    }

    private static func validateInput(_ text: String, limits: ProfileImportLimits) throws {
        let byteCount = text.utf8.count
        guard byteCount <= limits.maxUTF8Bytes else {
            throw ProfileImportError.inputTooLarge(byteCount: byteCount, maximum: limits.maxUTF8Bytes)
        }

        let lineCount = text.count(where: \.isNewline) + (text.last?.isNewline == false ? 1 : 0)
        guard lineCount <= limits.maxLineCount else {
            throw ProfileImportError.tooManyLines(lineCount: lineCount, maximum: limits.maxLineCount)
        }
    }

    private static func append(
        _ filter: EQFilter,
        to filters: inout [EQFilter],
        channelName: String,
        line: Int,
        limits: ProfileImportLimits,
        totalFilterCount: Int
    ) throws {
        let channelCount = filters.count + 1
        guard channelCount <= limits.maxFiltersPerChannel else {
            throw ProfileImportError.tooManyFilters(
                line: line,
                channel: channelName,
                count: channelCount,
                maximum: limits.maxFiltersPerChannel
            )
        }

        let totalCount = totalFilterCount + 1
        guard totalCount <= limits.maxTotalFilters else {
            throw ProfileImportError.tooManyTotalFilters(line: line, count: totalCount, maximum: limits.maxTotalFilters)
        }

        filters.append(filter)
    }

    private static func inferredMode(filters: [EQFilter]) -> EQMode {
        let mode: EQMode
        let bands: [Double]
        switch filters.count {
        case GraphicEQBands.tenBand.count:
            mode = .graphic10
            bands = GraphicEQBands.tenBand
        case GraphicEQBands.thirtyOneBand.count:
            mode = .graphic31
            bands = GraphicEQBands.thirtyOneBand
        default:
            return .parametric
        }
        let matches = zip(filters, bands).allSatisfy { filter, band in
            filter.kind == .peak && abs(filter.frequency - band) <= 0.1
                && abs(filter.q - GraphicEQBands.graphicQ) <= 0.01
        }
        return matches ? mode : .parametric
    }
}

public enum EQProfileTextExportError: Error, Equatable, Sendable, LocalizedError {
    case impulseResponseUnsupported

    public var errorDescription: String? {
        switch self {
        case .impulseResponseUnsupported:
            "Impulse-response profiles cannot be exported as EqualizerAPO text."
        }
    }
}

public enum EQProfileTextExporter {
    public static func exportEqualizerAPO(_ profile: EQProfile) throws -> String {
        let sections = try profile.activeChannels.map { channel in
            let settings = profile[channel: channel]
            var lines: [String] = []
            switch channel {
            case .linked: break
            case .left: lines.append("Channel: L")
            case .right: lines.append("Channel: R")
            }
            lines.append("Preamp: \(settings.preampDB) dB")
            if profile.mode == .convolution {
                if let line = try graphicEQLine(settings.convolution) { lines.append(line) }
            } else {
                lines.append(contentsOf: filterLines(settings.filters))
            }
            return lines.joined(separator: "\n")
        }
        return sections.joined(separator: "\n\n")
    }

    private static func graphicEQLine(_ source: EQConvolutionSource?) throws -> String? {
        guard let source else {
            return nil
        }
        guard case .magnitudeCurve(let curve) = source else {
            throw EQProfileTextExportError.impulseResponseUnsupported
        }
        let declarations = curve.points
            .sorted { $0.frequency < $1.frequency }
            .map { "\($0.frequency) \($0.gainDB)" }
            .joined(separator: "; ")
        return "GraphicEQ: \(declarations)"
    }

    private static func filterLines(_ filters: [EQFilter]) -> [String] {
        filters.enumerated().map { index, filter in
            let state = filter.isEnabled ? "ON" : "OFF"
            let kind = equalizerAPOKind(filter.kind)
            return "Filter \(index + 1): \(state) \(kind) Fc \(filterFrequency(filter.frequency)) Hz"
                + " Gain \(filter.gainDB) dB Q \(filter.q)"
        }
    }

    private static func filterFrequency(_ frequency: Double) -> String {
        let text = String(frequency)
        if isGroupedEqualizerAPOFrequency(text) {
            return text + "0"
        }
        return text
    }

    private static func equalizerAPOKind(_ kind: FilterKind) -> String {
        switch kind {
        case .peak: "PK"
        case .lowShelf: "LSC"
        case .highShelf: "HSC"
        case .highPass: "HP"
        case .lowPass: "LP"
        }
    }
}

// Equalizer APO treats a separator three digits from the end of Fc as a thousands separator.
private func isGroupedEqualizerAPOFrequency(_ token: String) -> Bool {
    guard let separator = token.suffix(4).first, separator == "." || separator == ",", token.count >= 5 else {
        return false
    }
    return !token.contains("e") && !token.contains("E")
}
