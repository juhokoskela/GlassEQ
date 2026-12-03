import Foundation

extension EQProfile {
    package static func matching(_ query: String, in profiles: [Self]) -> [Self] {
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
    func foldingDiacritics(_ text: String) -> String {
        guard text.utf8.contains(where: { $0 >= 0x80 }) else { return text }
        return text.folding(options: .diacriticInsensitive, locale: .current)
    }
    let code = foldingDiacritics(query).unicodeScalars.filter {
        !$0.properties.isDash && !$0.properties.isWhitespace
    }
    guard code.allSatisfy(CharacterSet.alphanumerics.contains) else { return nil }
    // Start at a word boundary so "HD-600" finds "HD 600" without matching inside "AH-D600".
    let expression = #"\b"# + code.map(String.init).joined(separator: #"[\p{Dash}\s]*"#)
    guard let pattern = try? NSRegularExpression(pattern: expression, options: .caseInsensitive) else { return nil }
    return { name in
        guard name.utf8.contains(digit) else { return false }
        let candidate = foldingDiacritics(name)
        let range = NSRange(candidate.startIndex..., in: candidate)
        return pattern.rangeOfFirstMatch(in: candidate, range: range).location != NSNotFound
    }
}
