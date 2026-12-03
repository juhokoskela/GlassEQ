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
        let kind = editor.selectionBinding(for: first).kind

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
    func sliderIncrementsAndAbsoluteValuesUseTheHighlightedFilter() {
        let first = EQFilter(kind: .peak, frequency: 100, gainDB: 1)
        let second = EQFilter(kind: .peak, frequency: 200, gainDB: 2)
        var filters = [first, second]
        var selected: UUID? = first.id
        let editor = ParametricFilterEditor(
            filters: Binding(get: { filters }, set: { filters = $0 }),
            selectedFilterID: Binding(get: { selected }, set: { selected = $0 }))
        let selection = editor.selectionBinding(for: first)
        let gain = selection.gainDB

        selected = second.id
        gain.wrappedValue += 4.8
        #expect(filters.map(\.gainDB) == [1, 6.8])
        gain.wrappedValue = 12
        selection.wrappedValue = first
        #expect(filters.map(\.gainDB) == [1, 12])
        #expect(filters.map(\.id) == [first.id, second.id])

        selection.kind.wrappedValue = .highPass
        gain.wrappedValue += 4.8
        selection.frequency.wrappedValue = 250
        selection.q.wrappedValue = 1.5
        let cutoff = EQFilter(id: second.id, kind: .highPass, frequency: 250, gainDB: 12, q: 1.5)
        #expect(filters == [first, cutoff])

        selection.kind.wrappedValue = .peak
        gain.wrappedValue = -3
        #expect(filters[1].gainDB == -3)
    }

    @Test
    func typedValueFollowsItsFilterAcrossMovesAndIgnoresDeletion() {
        let first = EQFilter(kind: .peak, frequency: 100)
        let second = EQFilter(kind: .peak, frequency: 200)
        var filters = [first, second]
        let binding = Binding(get: { filters }, set: { filters = $0 })
        let typedFrequency = binding.binding(to: first, at: 0).frequency

        filters.swapAt(0, 1)
        typedFrequency.wrappedValue = 175
        #expect(filters.map(\.frequency) == [200, 175])

        filters.removeLast()
        typedFrequency.wrappedValue = 300
        #expect(filters == [second])
        filters.removeAll()
        #expect(typedFrequency.wrappedValue == 100)
        typedFrequency.wrappedValue = 400
        #expect(filters.isEmpty)
    }

    @Test
    func aRetiredGraphicBandCanFinishReadingAfterSwitchingToAnEmptyProfile() {
        let graphic = EQProfile.flatGraphic31
        let empty = EQProfile(name: "Empty", mode: .parametric, filters: [])
        @Bindable var controller = SettingsController(
            model: GlassEQSettingsViewModel(snapshot: profileSnapshot([graphic, empty], selected: graphic)))
        let tab = EditorTab(controller: controller)
        let context = controller.editorContextID
        let priorChannel = tab.editorBinding($controller.draftProfile[channel: context.channel], in: context)
        let priorBand = priorChannel.filters.binding(to: graphic.filters[30], at: 30)

        controller.selectProfile(empty.id)
        #expect(priorChannel.wrappedValue.filters == graphic.filters)
        #expect(priorBand.wrappedValue == graphic.filters[30])
        priorBand.gainDB.wrappedValue = -3
        #expect(controller.draftProfile == empty)
        #expect(!controller.hasUnsavedDraft)
    }

    @Test(arguments: [EQMode.graphic10, .graphic31])
    func graphicBandAndPreampEditsStayOnTheirChannel(mode: EQMode) {
        var profile = mode == .graphic10 ? EQProfile.flatGraphic10 : .flatGraphic31
        profile.channelMode = .stereo
        profile.leftPreampDB = -3
        profile.rightPreampDB = -8
        profile.leftFilters[0].gainDB = 1
        profile.rightFilters[0].gainDB = -4
        @Bindable var controller = SettingsController(
            model: GlassEQSettingsViewModel(snapshot: profileSnapshot([profile], selected: profile)))
        let tab = EditorTab(controller: controller)
        func channelSettings() -> Binding<EQChannelSettings> {
            let context = controller.editorContextID
            return tab.editorBinding($controller.draftProfile[channel: context.channel], in: context)
        }

        let left = channelSettings()
        controller.editChannel = .right
        left.preampDB.wrappedValue = 8
        left.filters[0].gainDB.wrappedValue += 2.4
        #expect(controller.draftProfile == profile)
        #expect(!controller.hasUnsavedDraft)

        let right = channelSettings()
        right.preampDB.wrappedValue = -6
        right.filters[0].gainDB.wrappedValue = 5
        var expected = profile
        expected.rightPreampDB = -6
        expected.rightFilters[0].gainDB = 5
        #expect(controller.draftProfile == expected)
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
                filters: tab.editorBinding($controller.draftProfile[channel: context.channel], in: context).filters,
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
