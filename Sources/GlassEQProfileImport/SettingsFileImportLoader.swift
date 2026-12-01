import Foundation
import GlassEQCore
import GlassEQSettingsIPC

package enum SettingsFileImportLoader {
    package static func load(from url: URL) throws -> SettingsFileImportSelectionDTO {
        if isWAV(url) {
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
        guard isWAV(leftURL) == isWAV(rightURL) else {
            throw StereoTextPairImportError.filesMustUseSameFormat
        }
        if isWAV(leftURL) {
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

    private static func isWAV(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "wav"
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
