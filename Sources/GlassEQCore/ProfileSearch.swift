import Foundation
import ICU

extension EQProfile {
    package static func matching(_ query: String, in profiles: [Self]) -> [Self] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return profiles }
        let matchesModelNumber = headphoneModelNumberMatcher(
            for: query, maximumUTF8Bytes: ProfilePersistence.maxProfileNameUTF8Bytes)
        return profiles.filter { $0.name.localizedStandardContains(query) || matchesModelNumber?($0.name) == true }
    }
}

package func headphoneModelNumberMatcher(for query: String, maximumUTF8Bytes: Int) -> ((String) -> Bool)? {
    guard query.utf8.count <= maximumUTF8Bytes,
        let digit = query.utf8.first(where: { (0x30...0x39).contains($0) }),
        query.contains(where: \.isLetter)
    else { return nil }
    let code = foldModelDiacritics(query).unicodeScalars.filter {
        !$0.properties.isDash && !$0.properties.isWhitespace
    }
    guard code.allSatisfy(CharacterSet.alphanumerics.contains) else { return nil }
    let pattern = ModelNumberPattern(code)
    return { name in name.utf8.contains(digit) && pattern.matches(foldModelDiacritics(name)) }
}

private func foldModelDiacritics(_ text: String) -> String {
    guard text.utf8.contains(where: { $0 >= 0x80 }) else { return text }
    return text.folding(options: .diacriticInsensitive, locale: .current)
}

private struct ModelNumberPattern {
    // ICU's \b treats combining marks and format characters differently from ASCII punctuation.
    private static let wordBoundary: NSRegularExpression = {
        guard let expression = try? NSRegularExpression(pattern: #"\b"#) else {
            preconditionFailure("Invalid word-boundary expression")
        }
        return expression
    }()
    private let asciiUnits: [(isWord: Bool, isSeparator: Bool, positions: [UInt64])]
    private let positions: [UInt32: [UInt64]]
    private let scalarStarts: [UInt64]
    private let lastBit: UInt64

    init(_ code: String.UnicodeScalarView) {
        var units: [(value: UInt32, startsScalar: Bool)] = []
        for scalar in code {
            Self.forEachFoldedUnit(of: scalar) { units.append(($0, $1)) }
        }
        // Bit i marks position i in the folded query. Each machine word covers 64 positions.
        let empty = [UInt64](repeating: 0, count: (units.count + 63) / 64)
        var positions: [UInt32: [UInt64]] = [:]
        var starts = empty
        for (index, unit) in units.enumerated() {
            let word = index / 64
            let bit = UInt64(1) << (index % 64)
            positions[unit.value, default: empty][word] |= bit
            if unit.startsScalar { starts[word] |= bit }
        }
        asciiUnits = (UInt8(0)..<128).map { byte in
            let scalar = Unicode.Scalar(byte)
            return (
                CharacterSet.alphanumerics.contains(scalar) || scalar == "_",
                scalar.properties.isDash || scalar.properties.isWhitespace,
                positions[Self.asciiLowercase(byte)] ?? empty
            )
        }
        self.positions = positions
        self.scalarStarts = starts
        lastBit = UInt64(1) << ((units.count - 1) % 64)
    }

    func matches(_ name: String) -> Bool {
        if name.utf8.allSatisfy({ $0 < 128 }) { return matchesASCII(name.utf8) }
        let boundaries = Set(
            Self.wordBoundary.matches(in: name, range: NSRange(name.startIndex..., in: name)).map(\.range.location))
        var matched = Array(repeating: UInt64(0), count: scalarStarts.count)
        var utf16Offset = 0
        var followsSeparator = false
        for scalar in name.unicodeScalars {
            let startsWord = boundaries.contains(utf16Offset)
            utf16Offset += scalar.utf16.count
            if scalar.properties.isDash || scalar.properties.isWhitespace {
                followsSeparator = true
                continue
            }
            Self.forEachFoldedUnit(of: scalar) { unit, startsScalar in
                advance(
                    &matched, positions: positions[unit], startsWord: startsScalar && startsWord,
                    startsScalar: startsScalar, followsSeparator: followsSeparator)
                followsSeparator = false
            }
            if matched[matched.count - 1] & lastBit != 0 { return true }
        }
        return false
    }

    private func matchesASCII(_ bytes: String.UTF8View) -> Bool {
        var matched = Array(repeating: UInt64(0), count: scalarStarts.count)
        var startsWord = true
        var followsSeparator = false
        for byte in bytes {
            let unit = asciiUnits[Int(byte)]
            if unit.isSeparator {
                followsSeparator = true
                startsWord = true
                continue
            }
            advance(
                &matched, positions: unit.positions, startsWord: startsWord,
                startsScalar: true, followsSeparator: followsSeparator)
            if matched[matched.count - 1] & lastBit != 0 { return true }
            followsSeparator = false
            startsWord = !unit.isWord
        }
        return false
    }

    // Shift-And advances every matching prefix once per input unit, including overlapping starts.
    private func advance(
        _ matched: inout [UInt64], positions: [UInt64]?, startsWord: Bool, startsScalar: Bool, followsSeparator: Bool
    ) {
        var carry: UInt64 = startsWord ? 1 : 0
        for word in matched.indices {
            let nextCarry = matched[word] >> 63
            var next = ((matched[word] << 1) | carry) & (positions?[word] ?? 0)
            // A case expansion (ß → ss) consumes a whole scalar. A separator can occur only between query scalars.
            if !startsScalar { next &= ~scalarStarts[word] }
            if followsSeparator { next &= scalarStarts[word] }
            matched[word] = next
            carry = nextCarry
        }
    }

    private static func asciiLowercase(_ byte: UInt8) -> UInt32 {
        UInt32((UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) ? byte + 32 : byte)
    }

    private static func forEachFoldedUnit(of scalar: Unicode.Scalar, _ body: (UInt32, Bool) -> Void) {
        if scalar.isASCII {
            body(asciiLowercase(UInt8(scalar.value)), true)
            return
        }
        let source = Array(scalar.utf16)
        let sourceCount = Int32(source.count)
        let options = UInt32(U_FOLD_CASE_DEFAULT)
        var first: UInt16 = 0
        var status = U_ZERO_ERROR
        let count = u_strFoldCase(&first, 1, source, sourceCount, options, &status)
        if count == 1 {
            precondition(status.rawValue <= 0)
            body(UInt32(first), true)
            return
        }
        precondition(status == U_BUFFER_OVERFLOW_ERROR)
        var folded = Array(repeating: UInt16(0), count: Int(count))
        status = U_ZERO_ERROR
        _ = u_strFoldCase(&folded, count, source, sourceCount, options, &status)
        precondition(status.rawValue <= 0)
        for (index, unit) in String(decoding: folded, as: UTF16.self).unicodeScalars.enumerated() {
            body(unit.value, index == 0)
        }
    }
}
