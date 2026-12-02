import GlassEQCore
import SwiftUI
import Testing
@testable import GlassEQSettingsUI

@MainActor
@Suite
struct ParametricFilterSelectionTests {
    @Test(arguments: [false, true])
    func switchAndPickerWriteTheCurrentlySelectedFilter(wasEnabled: Bool) {
        let first = EQFilter(kind: .peak, frequency: 100)
        let second = EQFilter(kind: .highShelf, frequency: 200, isEnabled: wasEnabled)
        var filters = [first, second]
        var selected: UUID? = first.id
        let editor = ParametricFilterEditor(
            filters: Binding(get: { filters }, set: { filters = $0 }),
            selectedFilterID: Binding(get: { selected }, set: { selected = $0 }))
        let enabled = editor.enabledBinding(for: first)
        let kind = editor.kindBinding(for: first)

        selected = second.id
        #expect(kind.wrappedValue == second.kind)
        enabled.wrappedValue = false
        kind.wrappedValue = .lowPass
        var expected = second
        expected.isEnabled = !wasEnabled
        expected.kind = .lowPass
        #expect(filters == [first, expected])

        editor.enabledBinding(for: expected).wrappedValue = expected.isEnabled
        #expect(filters == [first, expected])

        filters.removeAll()
        enabled.wrappedValue = true
        kind.wrappedValue = .peak
        #expect(filters.isEmpty)
    }

    @Test
    func switchingChannelsRetiresOldEditorActionsAndTheirSelectionChanges() {
        let first = EQFilter(kind: .peak, frequency: 100)
        let second = EQFilter(kind: .highShelf, frequency: 200)
        let profile = EQProfile(name: "Stereo", mode: .parametric, channelMode: .stereo, filters: [first, second])
        @Bindable var controller = SettingsController(
            model: GlassEQSettingsViewModel(snapshot: profileSnapshot([profile], selected: profile)))
        let tab = EditorTab(controller: controller)
        var selected: UUID? = second.id
        let selection = Binding(get: { selected }, set: { selected = $0 })
        func currentEditor() -> ParametricFilterEditor {
            let context = controller.editorContextID
            return ParametricFilterEditor(
                filters: tab.editorBinding($controller.draftProfile[channel: context.channel].filters, in: context),
                selectedFilterID: tab.editorBinding(selection, in: context))
        }

        let left = currentEditor()
        controller.editChannel = .right
        left.deleteSelectedFilter()
        left.addFilter()
        #expect(controller.draftProfile == profile)
        #expect(selected == second.id)
        #expect(!controller.hasUnsavedDraft)

        currentEditor().deleteSelectedFilter()
        #expect(controller.draftProfile.leftFilters == [first, second])
        #expect(controller.draftProfile.rightFilters == [first])
        #expect(selected == first.id)
    }
}
