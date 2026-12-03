# Unreleased

## Equalizer APO shelf imports

GlassEQ now follows Equalizer APO's frequency convention for shelves with an explicit Q. `LS` and `HS` specify the corner frequency. `LSC` and `HSC` specify the center frequency. Older GlassEQ text exports wrote center frequencies with `LS` or `HS`. When reimporting one of those exports, change the filter type to `LSC` or `HSC` to reproduce the original shelf.

## Source API changes

Programme comparison now always compares the draft with its filters off. `SettingsCommand.startProgrammeComparison` takes only the profile, and `EQProgrammeComparisonReference` has been removed. `EQProgrammeComparisonSnapshot` contains only `isActive`, `isReady`, and `selection`; attenuation-dB reporting has been removed. Swift callers now pass only the draft to `SystemTapAudioEngine.beginProgrammeComparison(profile:)` or its prepared processor to `RealtimeEQTransition.beginProgrammeComparison(equalizedProcessor:)`. The renderer derives Filters Off from the draft’s channel gains. Callers reclaim one retired processor from `EQTransitionRenderResult`. The app and bundled Settings helper must be rebuilt together. Saved profiles are unchanged.

Live DSP state now has single ownership. `EQProcessor`, `RealtimeEQTransition`, and `EQTransitionRenderResult` are noncopyable. Construct independent processors from a shared `EQRenderConfiguration`; its configuration is now read-only. Transition adoption takes `inout EQProcessor?` slots and empties them only when accepted. Move retired processors out of render results with `take()` and release them off the audio thread. Processor construction and configuration updates must also run off that thread.
