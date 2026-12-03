import Foundation
import GlassEQCore
import GlassEQSettingsIPC
import UniformTypeIdentifiers

package enum SettingsFileImportLoader {
    package static func load(from url: URL) throws -> SettingsFileImportSelectionDTO {
        if try isWAV(url) {
            return selection(for: try ImpulseResponseWAVImporter.load(from: url))
        }
        return .text(
            suggestedName: url.deletingPathExtension().lastPathComponent,
            filename: url.lastPathComponent,
            text: try ProfileTextFileReader.read(url)
        )
    }

    package static func loadStereoPair(
        leftURL: URL,
        rightURL: URL
    ) throws -> SettingsFileImportSelectionDTO {
        let leftIsWAV = try isWAV(leftURL)
        guard try isWAV(rightURL) == leftIsWAV else {
            throw StereoTextPairImportError.filesMustUseSameFormat
        }
        if leftIsWAV {
            return selection(
                for: try ImpulseResponseWAVImporter.loadStereoPair(
                    leftURL: leftURL,
                    rightURL: rightURL
                ))
        }
        let imported = try StereoTextPairImporter.load(
            leftURL: leftURL,
            rightURL: rightURL
        )
        return .stereoText(
            profile: imported.profile,
            leftFilename: imported.leftFilename,
            rightFilename: imported.rightFilename
        )
    }

    private static func isWAV(_ url: URL) throws -> Bool {
        try Task.checkCancellation()
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer {
            if hasAccess { url.stopAccessingSecurityScopedResource() }
        }
        let type = try url.resourceValues(forKeys: [.contentTypeKey]).contentType
        if type == .symbolicLink {
            if UTType(filenameExtension: url.pathExtension)?.conforms(to: .wav) == true { return true }
            let target = try url.resolvingSymlinksInPath().resourceValues(forKeys: [.contentTypeKey])
            return target.contentType?.conforms(to: .wav) == true
        }
        return (type ?? UTType(filenameExtension: url.pathExtension))?.conforms(to: .wav) == true
    }

    private static func selection(
        for imported: ImportedImpulseResponse
    ) -> SettingsFileImportSelectionDTO {
        .impulseResponse(
            profile: imported.profile,
            channels: imported.channels,
            sourceFileCount: imported.sourceFileCount
        )
    }
}
