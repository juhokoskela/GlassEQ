import GlassEQCore
import GlassEQSettingsIPC
import Testing
@testable import GlassEQSettingsUI

@MainActor
struct ImpulseResponseCompatibilityTests {
    private func impulse(at rate: Double) -> EQConvolutionSource {
        .impulseResponse(ImpulseResponseSource(sampleRate: rate, samples: [1]))
    }

    @Test
    func editorChecksThePlayingChannelsAtTheDSPRate() {
        let profile = EQProfile(
            name: "Stereo IR", mode: .convolution, channelMode: .stereo, filters: [],
            convolution: impulse(at: 96_000), leftConvolution: impulse(at: 48_000),
            rightConvolution: impulse(at: 44_100))
        var snapshot = profileSnapshot([.flatParametric, profile], selected: profile)
        snapshot.activeProfileID = EQProfile.flatParametric.id
        snapshot.currentOutputSampleRate = 44_100
        snapshot.currentProcessingSampleRate = 48_000
        snapshot.currentOutputChannelCount = 2
        snapshot.equalizer = .on
        snapshot.isRunning = true
        let model = GlassEQSettingsViewModel(snapshot: snapshot)
        let controller = SettingsController(model: model)

        #expect(controller.draftImpulseRateMismatch?.channel == .right)
        #expect(controller.draftImpulseRateMismatch?.sourceRate == 44_100)
        #expect(!controller.canApplyDraft)
        controller.startProgrammeComparison()
        #expect(!controller.isStartingProgrammeComparison)

        var runtime = snapshot.runtime
        runtime.currentOutputChannelCount = 1
        model.accept(runtimeState: runtime)
        #expect(controller.draftImpulseRateMismatch == nil)
        #expect(controller.canApplyDraft)

        runtime.currentOutputChannelCount = 4
        model.accept(runtimeState: runtime)
        controller.draftProfile.rightConvolution = impulse(at: 48_000)
        #expect(controller.draftImpulseRateMismatch?.channel == .linked)
        #expect(controller.draftImpulseRateMismatch?.sourceRate == 96_000)
        #expect(model.snapshot.profiles == snapshot.profiles)
    }

    @Test
    func rateChangesRespectTheRendererToleranceAndLeaveOfflineProfilesUsable() {
        let profile = EQProfile(name: "Room IR", mode: .convolution, filters: [], convolution: impulse(at: 48_000))
        var snapshot = profileSnapshot([.flatParametric, profile], selected: profile)
        snapshot.activeProfileID = EQProfile.flatParametric.id
        snapshot.currentOutputSampleRate = 48_000
        snapshot.currentProcessingSampleRate = 48_000.5
        snapshot.currentOutputChannelCount = 2
        snapshot.equalizer = .on
        snapshot.isRunning = true
        let model = GlassEQSettingsViewModel(snapshot: snapshot)
        let controller = SettingsController(model: model)
        #expect(!controller.canApplyDraft)

        for rate in [48_000.499, 0] {
            var runtime = snapshot.runtime
            runtime.currentProcessingSampleRate = rate
            model.accept(runtimeState: runtime)
            #expect(controller.draftImpulseRateMismatch == nil)
            #expect(controller.canApplyDraft)
        }

        var stopped = snapshot.runtime
        stopped.isRunning = false
        for (state, canApply) in [
            (SettingsEqualizerState.needsRecovery, false), (.permissionDenied, false), (.off, true),
            (.unavailable, true),
        ] {
            stopped.equalizer = state
            model.accept(runtimeState: stopped)
            #expect((controller.draftImpulseRateMismatch == nil) == canApply)
            #expect(controller.canApplyDraft == canApply)
            #expect(controller.draftProfile == profile)
        }
    }
}
