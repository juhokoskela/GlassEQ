import SwiftUI
import Testing
@testable import GlassEQSettingsUI

@MainActor
@Suite
struct ProfileImportModelTests {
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
