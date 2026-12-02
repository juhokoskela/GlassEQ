import Foundation

package struct AutoEQCatalogueEntry: Hashable, Identifiable, Sendable {
    package let name: String
    package let encodedResultPath: String
    package let source: String
    package let form: String?

    package init(name: String, encodedResultPath: String, source: String, form: String?) {
        self.name = name
        self.encodedResultPath = encodedResultPath
        self.source = source
        self.form = form
    }

    package var id: String { encodedResultPath }

    package var detail: String {
        form.map { "\(source) · \($0)" } ?? source
    }

    package static func matching(_ query: String, in entries: [Self]) -> [Self] {
        guard !query.isEmpty else { return [] }
        // Localized search can distinguish canonically equivalent spellings. NSString keeps them separate.
        let sources = Set(entries.lazy.map { $0.source as NSString })
        let matchingSources = sources.filter { $0.localizedStandardContains(query) }
        let matchesModelNumber = modelNumberMatcher(for: query)
        var directMatches: [Self] = []
        var alternateMatches: [Self] = []
        for entry in entries {
            if (!matchingSources.isEmpty && matchingSources.contains(entry.source as NSString))
                || entry.name.localizedStandardContains(query)
            {
                directMatches.append(entry)
            } else if matchesModelNumber?(entry.name) == true {
                alternateMatches.append(entry)
            }
        }
        return directMatches + alternateMatches
    }

    private static func modelNumberMatcher(for query: String) -> ((String) -> Bool)? {
        guard query.utf8.count <= AutoEQCatalogueParser.maximumNameUTF8Bytes,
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
}

package enum AutoEQProfileKind: String, Sendable {
    case responseCurve = "GraphicEQ.txt"
    case parametric = "ParametricEQ.txt"
}

package enum AutoEQRepositoryError: Error, LocalizedError, Equatable {
    case invalidResponse
    case catalogueTooLarge
    case profileTooLarge
    case emptyCatalogue
    case invalidResultPath(String)
    case unreadableText

    package var errorDescription: String? {
        switch self {
        case .invalidResponse:
            "AutoEq returned an unexpected response. Try again in a moment."
        case .catalogueTooLarge:
            "The AutoEq catalogue was larger than GlassEQ can safely load."
        case .profileTooLarge:
            "The selected AutoEq profile was larger than GlassEQ can safely load."
        case .emptyCatalogue:
            "No headphone profiles were found in the AutoEq catalogue."
        case .invalidResultPath:
            "The selected AutoEq result has an invalid download path."
        case .unreadableText:
            "AutoEq returned text that GlassEQ could not read."
        }
    }
}

package enum AutoEQCatalogueParser {
    package static let maximumEntryCount = 10_000
    fileprivate static let maximumNameUTF8Bytes = 512
    private static let maximumPathUTF8Bytes = 2_048
    private static let maximumPathComponentUTF8Bytes = 512

    package static func parse(
        _ markdown: String,
        maximumEntryCount: Int = Self.maximumEntryCount
    ) throws -> [AutoEQCatalogueEntry] {
        var entries: [AutoEQCatalogueEntry] = []
        entries.reserveCapacity(min(6_500, maximumEntryCount))
        var seenPaths: Set<String> = []
        seenPaths.reserveCapacity(min(6_500, maximumEntryCount))

        for rawLine in markdown.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("- ["),
                let nameEnd = line.range(of: "]("),
                line.hasSuffix(")")
            else {
                continue
            }

            let name = String(line.dropFirst(3)[..<nameEnd.lowerBound])
            let target = line[nameEnd.upperBound...].dropLast()
            guard target.hasPrefix("./") else { continue }
            let path = String(target.dropFirst(2))
            guard !name.isEmpty, name.utf8.count <= maximumNameUTF8Bytes,
                path.utf8.count <= maximumPathUTF8Bytes,
                let result = resultPath(path), seenPaths.insert(path).inserted
            else { continue }

            guard entries.count < maximumEntryCount else {
                throw AutoEQRepositoryError.catalogueTooLarge
            }
            entries.append(
                AutoEQCatalogueEntry(
                    name: name,
                    encodedResultPath: path,
                    source: result.source,
                    form: result.form
                ))
        }

        guard !entries.isEmpty else {
            throw AutoEQRepositoryError.emptyCatalogue
        }
        return entries
    }

    fileprivate static func resultPath(_ path: String) -> (source: String, form: String?, directoryName: String?)? {
        var source: String?
        var form: String?
        var directoryName: String?
        for raw in path.split(separator: "/", omittingEmptySubsequences: false) {
            directoryName = raw.removingPercentEncoding
            let component = directoryName ?? String(raw)
            let hasForbiddenCharacter = component.unicodeScalars.contains { scalar in
                switch scalar {
                case "/", "\\", "?", "#": true
                default: scalar.value < 0x20 || scalar.value == 0x7F
                }
            }
            guard !component.isEmpty, component.utf8.count <= maximumPathComponentUTF8Bytes,
                component != ".", component != "..", !hasForbiddenCharacter
            else { return nil }
            if source == nil { source = component }
            if form == nil {
                let lowercased = component.lowercased()
                if lowercased.contains("over-ear") {
                    form = "Over-ear"
                } else if lowercased.contains("in-ear") {
                    form = "In-ear"
                }
            }
        }
        guard let source else { return nil }
        return (source, form, directoryName)
    }
}

package struct AutoEQRepositoryClient: Sendable {
    private static let catalogueURL = URL(
        string: "https://raw.githubusercontent.com/jaakkopasanen/AutoEq/master/results/README.md"
    )!
    private static let resultRoot =
        "https://raw.githubusercontent.com/jaakkopasanen/AutoEq/master/results/"
    package static let defaultMaximumCatalogueBytes = 2_000_000
    package static let defaultMaximumProfileBytes = 1_048_576

    private let session: URLSession
    private let maximumCatalogueBytes: Int
    private let maximumProfileBytes: Int

    package init(
        session: URLSession = .shared,
        maximumCatalogueBytes: Int = Self.defaultMaximumCatalogueBytes,
        maximumProfileBytes: Int = Self.defaultMaximumProfileBytes
    ) {
        self.session = session
        self.maximumCatalogueBytes = maximumCatalogueBytes
        self.maximumProfileBytes = maximumProfileBytes
    }

    package func catalogue() async throws -> [AutoEQCatalogueEntry] {
        let markdown = try await download(
            Self.catalogueURL, maximumBytes: maximumCatalogueBytes, tooLargeError: .catalogueTooLarge)
        return try AutoEQCatalogueParser.parse(markdown)
    }

    package func profileText(
        for entry: AutoEQCatalogueEntry,
        kind: AutoEQProfileKind
    ) async throws -> String {
        try await download(
            Self.profileURL(for: entry, kind: kind), maximumBytes: maximumProfileBytes, tooLargeError: .profileTooLarge)
    }

    package static func profileURL(
        for entry: AutoEQCatalogueEntry,
        kind: AutoEQProfileKind
    ) throws -> URL {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/%?#")
        let path = entry.encodedResultPath
        guard let directoryName = AutoEQCatalogueParser.resultPath(path)?.directoryName,
            let filename = "\(directoryName) \(kind.rawValue)".addingPercentEncoding(withAllowedCharacters: allowed),
            let url = URL(string: Self.resultRoot + path + "/" + filename),
            url.scheme == "https",
            url.host == "raw.githubusercontent.com",
            url.query == nil,
            url.fragment == nil,
            url.path.hasPrefix("/jaakkopasanen/AutoEq/master/results/")
        else { throw AutoEQRepositoryError.invalidResultPath(path) }
        return url
    }

    private func download(
        _ url: URL,
        maximumBytes: Int,
        tooLargeError: AutoEQRepositoryError
    ) async throws -> String {
        var request = URLRequest(
            url: url,
            cachePolicy: .useProtocolCachePolicy,
            timeoutInterval: 20
        )
        request.setValue("text/plain, text/markdown", forHTTPHeaderField: "Accept")

        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse,
            response.statusCode == 200
        else {
            throw AutoEQRepositoryError.invalidResponse
        }
        guard response.expectedContentLength <= Int64(maximumBytes) else {
            throw tooLargeError
        }

        var data = Data()
        data.reserveCapacity(Int(max(response.expectedContentLength, 0)))
        for try await byte in bytes {
            guard data.count < maximumBytes else {
                throw tooLargeError
            }
            data.append(byte)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw AutoEQRepositoryError.unreadableText
        }
        return text
    }
}
