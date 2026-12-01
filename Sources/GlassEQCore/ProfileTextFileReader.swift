import Foundation

package enum ProfileTextFileReader {
    package static func read(
        _ url: URL,
        maximumBytes: Int = ProfileImportLimits.default.maxUTF8Bytes
    ) throws -> String {
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer {
            if hasAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let data = try Data(
            contentsOf: url, maximumBytes: maximumBytes,
            beforeRead: { try Task.checkCancellation() },
            tooLarge: { ProfileImportError.inputTooLarge(byteCount: $0, maximum: maximumBytes) }
        )
        return try decodeUTF8(data)
    }

    package static func readBounded(
        from handle: FileHandle,
        knownFileSize: Int?,
        maximumBytes: Int
    ) throws -> String {
        let data = try Data(
            reading: handle, maximumBytes: maximumBytes, knownFileSize: knownFileSize,
            beforeRead: { try Task.checkCancellation() },
            tooLarge: { ProfileImportError.inputTooLarge(byteCount: $0, maximum: maximumBytes) }
        )
        return try decodeUTF8(data)
    }

    private static func decodeUTF8(_ data: Data) throws -> String {
        guard let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return text
    }
}
