import GlassEQCore
import SwiftUI
import Testing
@testable import GlassEQSettingsUI

@MainActor
@Suite
struct FilterEditorLimitsTests {
    @Test
    func addingFiltersRespectsEachChannelsLimitAndSelection() {
        let maximum = ProfilePersistence.maxFiltersPerChannel
        let full = (0..<maximum).map { EQFilter(kind: .peak, frequency: Double(100 + $0), isEnabled: $0 != 0) }
        let profile = EQProfile(
            name: "Stereo", mode: .parametric, channelMode: .stereo, filters: [],
            leftFilters: full, rightFilters: Array(full.dropLast()))
        @Bindable var controller = SettingsController(
            model: GlassEQSettingsViewModel(snapshot: profileSnapshot([profile], selected: profile)))
        var selected = full.first?.id
        let selection = Binding(get: { selected }, set: { selected = $0 })
        let left = ParametricFilterEditor(
            filters: $controller.draftProfile[channel: .left].filters, selectedFilterID: selection)
        let right = ParametricFilterEditor(
            filters: $controller.draftProfile[channel: .right].filters, selectedFilterID: selection)

        left.addFilter()
        #expect(controller.draftProfile.leftFilters == full)
        #expect(selected == full.first?.id)
        right.addFilter()
        right.addFilter()
        #expect(controller.draftProfile.rightFilters.count == maximum)
        #expect(selected == controller.draftProfile.rightFilters.last?.id)

        controller.draftProfile.leftFilters.removeLast()
        left.addFilter()
        #expect(controller.draftProfile.leftFilters.count == maximum)
        #expect(selected == controller.draftProfile.leftFilters.last?.id)
        #expect(selected != full.last?.id)
    }

    @Test
    func removingAMagnitudePointMakesRoomForAnother() {
        let maximum = ProfilePersistence.magnitudePointCountRange.upperBound
        let full = (0..<maximum).map { EQMagnitudePoint(frequency: Double(20 + $0), gainDB: 0) }
        var points = full
        let editor = MagnitudeCurveEditor(points: Binding(get: { points }, set: { points = $0 }))

        editor.addPoint()
        #expect(points == full)
        let removed = points.removeLast()
        editor.addPoint()
        editor.addPoint()
        #expect(points.count == maximum)
        #expect(!points.contains(removed))
    }

    @Test
    func lateCurveEditsFollowPointIdentityWhenFrequenciesCoincide() {
        let first = EQMagnitudePoint(frequency: 500, gainDB: 0)
        let second = EQMagnitudePoint(frequency: 500, gainDB: 3)
        let last = EQMagnitudePoint(frequency: 1_000, gainDB: 6)
        var points = [first, second, last]
        let binding = Binding(get: { points }, set: { points = $0 })
        let removed = binding.binding(to: first, at: 0)
        let moved = binding.binding(to: second, at: 1)

        MagnitudeCurveEditor(points: binding).removePoint(first.id)
        removed.frequency.wrappedValue = 400
        moved.gainDB.wrappedValue = 4
        #expect(points == [EQMagnitudePoint(id: second.id, frequency: 500, gainDB: 4), last])
    }

    @Test
    func queuedRemovalsOnlyDeleteTheirOriginalPointsAndKeepTheMinimum() {
        let original = [20.0, 100, 1_000, 20_000].map { EQMagnitudePoint(frequency: $0, gainDB: 0) }
        var points = original
        let editor = MagnitudeCurveEditor(points: Binding(get: { points }, set: { points = $0 }))

        editor.removePoint(original[0].id)
        editor.removePoint(original[0].id)
        #expect(points == Array(original.dropFirst()))
        editor.removePoint(original[1].id)
        editor.removePoint(original[3].id)
        #expect(points == [original[2], original[3]])
    }
}
