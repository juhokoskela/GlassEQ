import GlassEQProfileImport
import SwiftUI
import Testing
@testable import GlassEQSettingsUI

@MainActor
@Suite
struct ProfileImportModelTests {
    @Test
    func fileImportKeepsPastedSettingsWhenVisitingTheCatalogue() throws {
        _ = NSApplication.shared
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineCatalogue.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let controller = SettingsController(model: GlassEQSettingsViewModel())
        let sheet = ProfileImportSheet(
            controller: controller, catalogueClient: AutoEQRepositoryClient(session: session))
        let host = NSHostingView(rootView: sheet)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 580),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        func descendants(of view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        func textArea() -> NSTextView? {
            descendants(of: host).compactMap { $0 as? NSTextView }.first { !$0.isFieldEditor }
        }

        host.layoutSubtreeIfNeeded()
        let frame = try #require(host.superview)
        #expect(descendants(of: frame).allSatisfy { !($0 is NSSegmentedControl) })
        let editor = try #require(textArea())
        let settings = "Preamp: -6 dB\nFilter 1: ON PK Fc 80 Hz Gain 4 dB Q 1.4"
        editor.insertText(settings, replacementRange: editor.selectedRange())
        controller.importRoute = .autoEQ
        host.layoutSubtreeIfNeeded()
        #expect(textArea() == nil)
        controller.importRoute = .text
        host.layoutSubtreeIfNeeded()
        #expect(textArea()?.string == settings)
    }

    @Test
    func changingSelectionCancelsPreparationAndPreservesTheNewCommit() async {
        let model = ProfileImportModel()
        var selected = "First"
        var added: [String] = []
        let choice = model.selectionBinding(Binding(get: { selected }, set: { selected = $0 }))
        let oldDownload = AsyncStream<Void>.makeStream()
        let releaseOldDownload: CheckedContinuation<Void, Never> = await withCheckedContinuation { started in
            model.commit(
                preparing: {
                    await withCheckedContinuation { started.resume(returning: $0) }
                    oldDownload.continuation.finish()
                    return "First"
                },
                { value in
                    added.append(value)
                    return nil
                },
                onSuccess: { Issue.record("The superseded import succeeded.") }
            )
        }

        choice.wrappedValue = "First"
        #expect(model.phase == .preparing)
        choice.wrappedValue = "Second"
        guard model.phase == .idle else {
            releaseOldDownload.resume()
            Issue.record("Changing the selection left the old download in progress.")
            return
        }

        await withCheckedContinuation { finished in
            model.commit(
                preparing: { choice.wrappedValue },
                { value in
                    choice.wrappedValue = "Third"
                    releaseOldDownload.resume()
                    for await _ in oldDownload.stream {}
                    #expect(model.isCommitInFlight)
                    added.append(value)
                    return nil
                },
                onSuccess: { finished.resume() }
            )
        }
        #expect(selected == "Second")
        #expect(added == ["Second"])
        #expect(model.phase == .idle)
    }
}

private final class OfflineCatalogue: URLProtocol, @unchecked Sendable {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}
