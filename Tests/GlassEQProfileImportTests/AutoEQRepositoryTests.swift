import Foundation
import Synchronization
import Testing
@testable import GlassEQProfileImport

@Suite
struct AutoEQRepositoryTests {
    @Test
    func catalogueSearchPreservesLocalizedSourceSpellingAndOrder() {
        let sources = ["ガレージ", "ガレージ".decomposedStringWithCanonicalMapping]
        let entries = sources.enumerated().map { index, source in
            AutoEQCatalogueEntry(name: "Model", encodedResultPath: "source/model-\(index)", source: source, form: nil)
        }
        for catalogue in [entries, Array(entries.reversed())] {
            let expected = catalogue.filter { $0.source.localizedStandardContains("カ") }
            #expect(AutoEQCatalogueEntry.matching("カ", in: catalogue) == expected)
        }
    }

    @Test(arguments: [
        ("wh1000xm5", "Sony WH-1000XM5"),
        ("WH 1000 XM5", "Sony WH-1000XM5"),
        ("WH‑1000XM5", "Sony WH-1000XM5"),
        ("Bohm B66", "BÖHM B-66"),
    ])
    func catalogueSearchFindsAlternateModelNumberSpellings(query: String, name: String) {
        let entry = AutoEQCatalogueEntry(name: name, encodedResultPath: "test/model", source: "test", form: nil)

        #expect(AutoEQCatalogueEntry.matching(query, in: [entry]) == [entry])
    }

    @Test
    func catalogueSearchRanksDirectMatchesBeforeAlternateModelNumbers() throws {
        let entries = try AutoEQCatalogueParser.parse(
            """
            - [Denon AH-D600](./test/denon)
            - [Sennheiser HD 600](./test/hd600)
            - [Reference](./HD-600/reference)
            - [Sennheiser HD 600 (2020)](./test/2020)
            - [Studio HD-600](./test/studio)
            """)

        #expect(
            AutoEQCatalogueEntry.matching("HD-600", in: entries).map(\.name) == [
                "Reference", "Studio HD-600", "Sennheiser HD 600", "Sennheiser HD 600 (2020)",
            ])
        #expect(AutoEQCatalogueEntry.matching("HD.600", in: entries).isEmpty)
    }

    @Test
    func autoEQCatalogueParserReadsRecommendedResults() throws {
        let markdown = """
            # Recommended Results
            - [Sennheiser HD 58X](./oratory1990/over-ear/Sennheiser%20HD%2058X)
            - [7Hz Salnotes Zero](./crinacle/711%20in-ear/7Hz%20Salnotes%20Zero)
            """

        let entries = try AutoEQCatalogueParser.parse(markdown)

        #expect(
            entries == [
                AutoEQCatalogueEntry(
                    name: "Sennheiser HD 58X",
                    encodedResultPath: "oratory1990/over-ear/Sennheiser%20HD%2058X",
                    source: "oratory1990",
                    form: "Over-ear"
                ),
                AutoEQCatalogueEntry(
                    name: "7Hz Salnotes Zero",
                    encodedResultPath: "crinacle/711%20in-ear/7Hz%20Salnotes%20Zero",
                    source: "crinacle",
                    form: "In-ear"
                ),
            ])
    }

    @Test
    func autoEQCatalogueParserDeduplicatesResultPaths() throws {
        let markdown = """
            - [First](./source/over-ear/model)
            - [Duplicate](./source/over-ear/model)
            """

        let entries = try AutoEQCatalogueParser.parse(markdown)

        #expect(entries.map(\.name) == ["First"])
    }

    @Test
    func autoEQCatalogueParserRejectsEntryCountAmplification() {
        let markdown = """
            - [One](./source/over-ear/one)
            - [Two](./source/over-ear/two)
            - [Three](./source/over-ear/three)
            """

        #expect(throws: AutoEQRepositoryError.catalogueTooLarge) {
            _ = try AutoEQCatalogueParser.parse(markdown, maximumEntryCount: 2)
        }
    }

    @Test
    func autoEQCatalogueParserSkipsOversizedAndEncodedSeparatorComponents() throws {
        let longName = String(repeating: "x", count: 513)
        let markdown = """
            - [\(longName)](./source/over-ear/long-name)
            - [Encoded separator](./source%2Fother/over-ear/model)
            - [Fragment injection](./source/otherfile.txt#x)
            - [Query injection](./source/over-ear/model?foo=bar)
            - [Valid](./source/over-ear/valid)
            """

        let entries = try AutoEQCatalogueParser.parse(markdown)

        #expect(entries.map(\.name) == ["Valid"])
    }

    @Test
    func autoEQProfileURLPreservesResultPathAndEncodesFilename() throws {
        let entry = AutoEQCatalogueEntry(
            name: "Sennheiser HD 58X",
            encodedResultPath: "oratory1990/over-ear/Sennheiser%20HD%2058X",
            source: "oratory1990",
            form: "Over-ear"
        )

        let responseCurveURL = try AutoEQRepositoryClient.profileURL(
            for: entry,
            kind: .responseCurve
        )
        let parametricURL = try AutoEQRepositoryClient.profileURL(
            for: entry,
            kind: .parametric
        )

        #expect(
            responseCurveURL.absoluteString.hasSuffix(
                "/Sennheiser%20HD%2058X/Sennheiser%20HD%2058X%20GraphicEQ.txt"
            ))
        #expect(
            parametricURL.absoluteString.hasSuffix(
                "/Sennheiser%20HD%2058X/Sennheiser%20HD%2058X%20ParametricEQ.txt"
            ))
    }

    @Test(arguments: [
        "oratory1990/otherfile.txt#x",
        "oratory1990/over-ear/Model?foo=bar",
        "oratory1990/over-ear/Model%3Ffoo=bar",
        "oratory1990/over-ear/Model%23frag",
    ])
    func autoEQProfileURLRejectsQueryAndFragmentInjection(path: String) {
        let entry = AutoEQCatalogueEntry(name: "Injected", encodedResultPath: path, source: "oratory1990", form: nil)
        #expect(throws: AutoEQRepositoryError.invalidResultPath(path)) {
            _ = try AutoEQRepositoryClient.profileURL(for: entry, kind: .responseCurve)
        }
    }

    @Test
    func autoEQProfileDownloadAcceptsTheExactByteLimit() async throws {
        let body = Data(repeating: 0x78, count: 32)
        let text = try await downloadProfile(
            named: "At Limit", kind: .responseCurve, maximumBytes: 32, response: .init(body: body))
        #expect(text == String(repeating: "x", count: body.count))
    }

    @Test(arguments: [true, false])
    func autoEQProfileDownloadRejectsTheFirstByteBeyondTheLimit(includesContentLength: Bool) async throws {
        let response = AutoEQTestURLResponse(
            body: Data(repeating: 0x78, count: 33), includesContentLength: includesContentLength,
            chunkSize: includesContentLength ? nil : 8)
        await #expect(throws: AutoEQRepositoryError.profileTooLarge) {
            try await downloadProfile(
                named: includesContentLength ? "Too Large" : "Unknown Length", kind: .parametric, maximumBytes: 32,
                response: response)
        }
    }

    @Test
    func autoEQCatalogueDownloadUsesItsOwnSizeError() async {
        let url = URL(string: "https://raw.githubusercontent.com/jaakkopasanen/AutoEq/master/results/README.md")!
        let response = AutoEQTestURLResponse(body: Data(repeating: 0x78, count: 9))
        await #expect(throws: AutoEQRepositoryError.catalogueTooLarge) {
            try await response.serve(at: url) { session in
                try await AutoEQRepositoryClient(session: session, maximumCatalogueBytes: 8).catalogue()
            }
        }
    }

    @Test
    func autoEQDownloadRejectsAnUnsuccessfulHTTPResponse() async throws {
        await #expect(throws: AutoEQRepositoryError.invalidResponse) {
            try await downloadProfile(
                named: "Unavailable", kind: .responseCurve, response: .init(statusCode: 503, body: Data()))
        }
    }

    private func downloadProfile(
        named name: String, kind: AutoEQProfileKind,
        maximumBytes: Int = AutoEQRepositoryClient.defaultMaximumProfileBytes,
        response: AutoEQTestURLResponse
    ) async throws -> String {
        let entry = AutoEQCatalogueEntry(
            name: name,
            encodedResultPath: "test/\(name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!)",
            source: "test", form: nil)
        let url = try AutoEQRepositoryClient.profileURL(for: entry, kind: kind)
        return try await response.serve(at: url) { session in
            try await AutoEQRepositoryClient(session: session, maximumProfileBytes: maximumBytes).profileText(
                for: entry, kind: kind)
        }
    }
}

private struct AutoEQTestURLResponse: Sendable {
    var statusCode = 200
    let body: Data
    var includesContentLength = true
    var chunkSize: Int?

    func serve<Value>(at url: URL, perform: (URLSession) async throws -> Value) async rethrows -> Value {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AutoEQTestURLProtocol.self]
        let session = URLSession(configuration: configuration)
        AutoEQTestURLProtocol.responses.withLock { $0[url] = self }
        defer {
            session.invalidateAndCancel()
            AutoEQTestURLProtocol.responses.withLock { $0[url] = nil }
        }
        return try await perform(session)
    }
}

private final class AutoEQTestURLProtocol: URLProtocol, @unchecked Sendable {
    static let responses = Mutex<[URL: AutoEQTestURLResponse]>([:])

    override static func canInit(with request: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url,
            let stub = Self.responses.withLock({ $0[url] }),
            let response = HTTPURLResponse(
                url: url,
                statusCode: stub.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: stub.includesContentLength
                    ? ["Content-Length": String(stub.body.count)]
                    : nil
            )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let chunkSize = stub.chunkSize {
            for start in stride(from: 0, to: stub.body.count, by: chunkSize) {
                let end = min(start + chunkSize, stub.body.count)
                client?.urlProtocol(self, didLoad: stub.body[start..<end])
            }
        } else {
            client?.urlProtocol(self, didLoad: stub.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
