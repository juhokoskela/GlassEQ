import GlassEQCore
import Testing
@testable import GlassEQSettingsUI

@Suite
struct EditorProfileConversionTests {
    @Test
    func splittingChannelsCopiesTheLinkedSettingsToBothSides() {
        var linked = EQProfile.flatParametric
        linked.filters = [EQFilter(kind: .peak, frequency: 200, gainDB: -3, q: 1)]
        linked.preampDB = -2.5

        let stereo = linked.convertedToChannelMode(.stereo, editedChannel: .left)
        #expect(stereo.channelMode == .stereo)
        #expect(stereo.leftFilters == linked.filters)
        #expect(stereo.rightFilters == linked.filters)
        #expect(stereo.leftPreampDB == -2.5)
        #expect(stereo.rightPreampDB == -2.5)
    }

    @Test
    func linkingChannelsKeepsTheChannelBeingEdited() {
        var stereo = EQProfile.flatParametric
        stereo.channelMode = .stereo
        stereo.leftFilters = [EQFilter(kind: .peak, frequency: 100, gainDB: 1, q: 1)]
        stereo.rightFilters = [EQFilter(kind: .peak, frequency: 5_000, gainDB: -4, q: 2)]
        stereo.leftPreampDB = -1
        stereo.rightPreampDB = -6

        let fromRight = stereo.convertedToChannelMode(.linked, editedChannel: .right)
        #expect(fromRight.channelMode == .linked)
        #expect(fromRight.filters == stereo.rightFilters)
        #expect(fromRight.preampDB == -6)

        let fromLeft = stereo.convertedToChannelMode(.linked, editedChannel: .left)
        #expect(fromLeft.filters == stereo.leftFilters)
        #expect(fromLeft.preampDB == -1)
    }

    @Test(arguments: EQMode.allCases)
    @MainActor
    func returningToLinkedChannelsKeepsTheSavedProfileClean(_ mode: EQMode) {
        var saved: EQProfile =
            switch mode {
            case .parametric: .flatParametric
            case .graphic10: .flatGraphic10
            case .graphic31: .flatGraphic31
            case .convolution: .flatConvolution
            }
        saved.preampDB = -4
        let other = EQProfile(name: "Other", mode: .parametric, filters: [])
        var initial = profileSnapshot([saved, other], selected: saved)
        initial.activeProfileID = saved.id
        initial.activeProfileMatchesLibrary = true
        let controller = SettingsController(model: GlassEQSettingsViewModel(snapshot: initial))

        controller.draftChannelMode = .stereo
        #expect(controller.hasUnsavedDraft)
        controller.draftChannelMode = .linked

        #expect(controller.draftProfile[channel: .linked] == saved[channel: .linked])
        #expect(!controller.hasUnsavedDraft)
        #expect(!controller.canApplyDraft)
        controller.requestSelection(other.id)
        #expect(controller.selectedProfileID == other.id)
    }

    @Test
    @MainActor
    func returningToLinkedChannelsKeepsOtherDraftEditsAndTheChosenChannel() {
        var saved = EQProfile.flatParametric
        saved.filters = [EQFilter(kind: .highShelf, frequency: 2_500, gainDB: -2)]
        let controller = SettingsController(
            model: GlassEQSettingsViewModel(
                snapshot: profileSnapshot([saved], selected: saved)))
        controller.draftName = "Evening"
        controller.draftProfile.preampDB = -3
        controller.draftChannelMode = .stereo
        controller.draftProfile.leftFilters.removeAll()
        controller.editChannel = .right
        controller.draftProfile.rightFilters[0].gainDB = -6
        let chosenChannel = controller.draftProfile[channel: .right]
        controller.draftChannelMode = .linked

        #expect(controller.draftProfile.name == "Evening")
        #expect(controller.draftProfile[channel: .linked] == chosenChannel)
        #expect(controller.hasUnsavedDraft)
        controller.revertDraft()
        #expect(controller.draftProfile == saved)
    }

    @Test(arguments: [false, true])
    @MainActor
    func aRolledBackStereoSaveKeepsOnlyLaterLinkedEdits(editAfterRelinking: Bool) {
        var saved = EQProfile.flatParametric
        saved.preampDB = -4
        let initial = profileSnapshot([saved], selected: saved)
        let model = GlassEQSettingsViewModel(snapshot: initial)
        let controller = SettingsController(model: model)

        controller.draftChannelMode = .stereo
        let stereo = controller.draftProfile
        model.accept(snapshot: profileSnapshot([stereo], selected: stereo))
        controller.reconcileWithSnapshot()
        controller.draftChannelMode = .linked
        if editAfterRelinking { controller.draftProfile.preampDB = -5 }
        model.accept(snapshot: initial)
        controller.reconcileWithSnapshot()

        #expect(controller.draftProfile.preampDB == (editAfterRelinking ? -5 : -4))
        #expect(controller.hasUnsavedDraft == editAfterRelinking)
    }

    @Test(arguments: [FilterKind.highPass, .lowPass])
    func enabledCutoffFiltersAreNotNeutral(_ kind: FilterKind) {
        var profile = EQProfile.flatParametric
        profile.filters = [EQFilter(kind: kind, frequency: 100)]

        #expect(!profile.isNeutral)

        profile.filters[0].isEnabled = false
        #expect(profile.isNeutral)
    }

    @Test
    func neutralCheckIgnoresInactiveChannelStorage() {
        var profile = EQProfile.flatParametric
        profile.leftPreampDB = -3
        profile.rightFilters = [EQFilter(kind: .highPass, frequency: 100)]

        #expect(profile.channelMode == .linked)
        #expect(profile.isNeutral)
    }

    @Test
    func neutralCheckUsesOnlyTheActiveProfileMode() {
        let profile = EQProfile(
            name: "Flat response curve",
            mode: .convolution,
            filters: [EQFilter(kind: .highPass, frequency: 100)],
            convolution: .magnitudeCurve(
                MagnitudeCurveSource(points: [
                    EQMagnitudePoint(frequency: 20, gainDB: 0),
                    EQMagnitudePoint(frequency: 20_000, gainDB: 0),
                ]))
        )

        #expect(profile.isNeutral)
    }
}
