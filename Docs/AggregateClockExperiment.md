# Aggregate clock experiment: findings

## Experiment

I tested replacing GlassEQ's separate capture and playback paths with one private Core Audio aggregate containing both the process tap and the physical output.

The aggregate architecture worked remarkably well on normal-rate routes. It survived output switching, Bluetooth switching, sleep and wake, notifications, and both the D10s and Scarlett Solo. Capture and playback callbacks remained small, I observed no underruns, and the release app used roughly 1 to 2 percent CPU.

It also removed a substantial amount of application complexity:

- Separate capture and playback clocks
- Ring-buffer occupancy control
- Drift servo
- Hermite resampler
- Priming and underrun recovery logic

Core Audio's drift compensation handled the tap clock cleanly on those routes. Disabling it did not change the latency of the first aggregate design.

The latency result initially appeared to rule out the architecture. A later change to the tap itself reversed that conclusion.

This file is deliberately a workbook rather than a polished final report. It retains failed hypotheses, superseded implementations, live hardware observations, and the reasoning that connected them. Later sections record changes built on top of the aggregate architecture, especially where they expose another realtime limit.

## What the latency figures measure

The figures below measure tap-to-output latency. The input timestamp marks the first process-tap frame available to GlassEQ, and the output timestamp marks when the first processed frame is scheduled for the physical output.

They do not include latency before the process tap or after the output reaches the hardware. The DAC, amplifier, speaker, and acoustic path are outside the measurement.

## First result: global tap in the combined aggregate

The first combined aggregate used GlassEQ's existing global stereo tap. On the Scarlett Solo at 48 kHz with 64-frame callbacks, it was slower than the reference architecture:

| Measurement | Global-tap combined aggregate | Reference GlassEQ design |
| --- | ---: | ---: |
| Input age when processing begins | 21.114 ms | 22.655 ms |
| Application bridge and reservoir | None | 2.054 ms |
| Output scheduling lead | 22.386 ms | 1.635 ms |
| Total tap-to-output latency | 43.500 ms | 26.345 ms |

The reference design was about 17.2 ms faster. The same 43.5 ms combined-aggregate result appeared on the D10s, which ruled out the Scarlett as the cause.

### Why the first aggregate was slower

The 64-frame callback size controls callback cadence. At 48 kHz, each callback represents 1.333 ms. It does not determine the complete pipeline depth.

Core Audio reported these relevant latency margins:

| Path | Reported margin |
| --- | ---: |
| Global-tap combined aggregate input | 74 frames of input latency plus a 950-frame safety offset, totalling 1,024 frames |
| Global-tap combined aggregate output | 14 frames of output latency plus a 1,010-frame safety offset, totalling 1,024 frames |
| Tap-only aggregate input | 1,024-frame safety offset |
| Physical Scarlett output | 14 frames of output latency |

The callback timestamps aligned with the active safety margin plus one callback block:

- Combined input: `(950 + 64) / 48,000 = 21.125 ms`
- Combined output: `(1,010 + 64) / 48,000 = 22.375 ms`
- Reference capture: `(1,024 + 64) / 48,000 = 22.667 ms`
- Reference output: `(14 + 64) / 48,000 = 1.625 ms`

Core Audio appeared to align both sides of the combined aggregate with the global process tap's 1,024-frame latency budget. On the output side, it preserved the Scarlett's 14-frame device latency and raised the aggregate safety offset to 1,010 frames.

The reference architecture kept the tap in its own aggregate but drove the physical output directly. It still paid the process tap's large capture margin, then crossed into the physical output's much smaller scheduling margin. Its ring buffer, servo, and resampler cost about 2 ms, but they avoided roughly 21 ms of aggregate output lead.

At this point, the reference design's complexity looked justified. That conclusion was correct for a global tap, but the global tap turned out to be the wrong comparison.

## The breakthrough: bind the tap to the output stream

Core Audio can create a process tap for one selected stream on one selected output device. Replacing the global stereo tap with this device-scoped tap changed the timing completely.

On the same Scarlett Solo route, still at 48 kHz with 64-frame callbacks:

| Measurement | Device-scoped combined aggregate | Global-tap combined aggregate | Reference GlassEQ design |
| --- | ---: | ---: | ---: |
| Input age when processing begins | 2.864 ms | 21.114 ms | 22.655 ms |
| Application bridge and reservoir | None | None | 2.054 ms |
| Output scheduling lead | 1.636 ms | 22.386 ms | 1.635 ms |
| Total tap-to-output latency | 4.500 ms | 43.500 ms | 26.345 ms |

The device-scoped aggregate reported 74 input safety frames and 14 output safety frames. With one 64-frame callback on each side, those values predict the measured result closely:

- Input: `(74 + 64) / 48,000 = 2.875 ms`
- Output: `(14 + 64) / 48,000 = 1.625 ms`
- Total: `(74 + 64 + 14 + 64) / 48,000 = 4.500 ms`

The application bridge disappeared, and Core Audio stopped imposing the global tap's 1,024-frame budget on both halves of the aggregate. The combined architecture became about 21.8 ms faster than the reference GlassEQ design and 39 ms faster than the first aggregate.

The physical-output lead remained effectively identical to the reference design, 1.636 ms versus 1.635 ms. The entire gain came from reducing the age of the tapped input and removing the application-managed bridge.

## A 32-frame aggregate can sit on a 512-frame physical device

The first 32-frame experiment exposed an important distinction between the physical output device and the private aggregate.

While the release app was running on the Scarlett, a separate read-only Core Audio query reported:

- Physical Scarlett object: 512 buffer frames
- GlassEQ capture callback peak: 32 frames
- GlassEQ output callback peak: 32 frames
- Tap-to-output latency: 3.17 ms
- Captured and played: 9,154,720 frames each
- Underruns, dropped input, and saturated samples: zero

The callback timing matches the same latency model with 32-frame quanta:

`(74 + 32 + 14 + 32) / 48,000 = 3.167 ms`

This is not a cosmetic 32-frame setting. The aggregate IOProc was receiving and producing 32-frame callbacks even though `kAudioDevicePropertyBufferFrameSize` on the physical Scarlett reported 512 frames to another process.

The Output pane's Buffer field alone does not prove the active callback size. GlassEQ caches that value from the engine's output metadata. The capture and output callback peaks are the direct runtime evidence.

The practical lesson is that the physical subdevice's buffer-frame property is not a reliable proxy for a private aggregate's IOProc quantum. Diagnostics must query the aggregate from its owning process or measure the frames delivered to its callbacks. Private aggregate devices are not visible to an external Core Audio device enumeration.

## The first 16-frame failure was not a 16-frame limit

The first Scarlett run at 16 frames crackled badly and produced a brief high-pitched tone when GlassEQ started and stopped. GlassEQ still reported 16-frame capture and output callbacks, 2.500 ms tap-to-output latency, and zero underruns, dropped input frames, or saturated samples.

Reducing the callback size therefore looked like the cause, but returning to 32 frames did not fix the crackle. That run also reported clean application counters despite audible corruption. The failure was outside the parts of the path those counters observe.

The startup timing in Core Audio's log distinguished the bad and good runs:

- A previously clean 32-frame aggregate began its IO work loop about 36 ms after activation.
- The crackling 32-frame aggregate took about 1.28 seconds and coincided with an audio I/O overload on Music's 512-frame USB route.
- After a verified device-idle reset, a clean 32-frame aggregate started in about 28 ms with no startup overload.

We then repeated the 16-frame test after the same reset. It ran cleanly with 16-frame capture and output callback peaks, fixed 2.500 ms tap-to-output latency, 1,888,608 frames captured and played, and zero application counters. This result strongly suggests that the initial 16-frame run inherited a bad route state. It does not prove that 16 frames will be reliable on every startup or output device.

## The 74-frame term belongs to the output device, not its input topology

The Scarlett result initially suggested that its physical input caused the aggregate's 74-frame input-side margin. A route comparison disproved that hypothesis.

GlassEQ now samples the host clock at callback entry and splits the tap-to-output timestamp interval into input age and output scheduling lead. At 48 kHz with 16-frame aggregate callbacks, the results were:

| Physical output | Physical input streams | Input safety | Output safety | Measured input age | Measured output lead | Tap to output |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| D10s | None | 74 frames | 14 frames | 90.023 frames | 29.978 frames | 120 frames / 2.500 ms |
| Scarlett Solo | 2 channels | 74 frames | 14 frames | 89.938 frames | 30.061 frames | 120 frames / 2.500 ms |
| MacBook Pro Speakers | None | 36 frames | 48 frames | 51.593 frames | 64.407 frames | 116 frames / 2.417 ms |
| LEN Y27q-20 DisplayPort | None | 0 frames | 320 frames | 15.576 frames | 336.423 frames | 352 frames / 7.333 ms |

The physical device and private aggregate reported the same safety offsets on every route. The callback timings followed:

`input safety + one input quantum + output safety + one output quantum`

The separate device-latency properties were not added to this timestamp interval. This is clearest on the built-in speakers, which reported 21 frames of input latency and 60 frames of output latency but measured exactly the safety-offset model.

The D10s is the decisive case. It is an output-only device with no physical input streams, but it still publishes a 74-frame input-scoped safety offset. The private aggregate inherits that value from the D10s as its main subdevice. The Scarlett microphone topology therefore caused the microphone indicator, but it did not cause the 74-frame scheduling term.

Both safety-offset properties were read-only on the D10s and its aggregate. An isolated aggregate-description test also assigned `-74` frames of extra input latency to the D10s subdevice. Core Audio accepted the description but left both the reported offsets and measured 90/30-frame timing unchanged. The earlier negative sub-tap latency test made the aggregate unusable.

There is no supported direct override left to try. Removing the D10s's 74-frame term would require changing which device supplies the aggregate's timing metadata, probably through another clock-master or virtual-device layer. That would reintroduce another clock domain or a custom Core Audio driver to save 1.542 ms, with no evidence that the resulting path would remain stable. The practical floor is therefore device-specific: GlassEQ can minimize its callback quanta, but the main output device supplies the fixed safety margins.

### The deeper 74-frame investigation

The follow-up investigation in [AggregateSafetyOffsetInvestigation.md](AggregateSafetyOffsetInvestigation.md) tested the remaining supported aggregate controls and several useful negative controls.

Three USB audio devices, including two output-only engines, all reported an input safety offset of exactly 74 frames. Their output offsets differed. Built-in and DisplayPort outputs published different input margins, and a third-party aggregate mirrored its main subdevice's values even when another USB subdevice was present. The common 74-frame value is therefore a policy of Apple's USB audio driver family, not a measurement of a microphone path.

The aggregate experiments narrowed the model further:

- Single-subdevice aggregates mirrored the main subdevice.
- Setting `channels-in` to zero did not change the offset. HAL could also restore the physical input channels in the composition readback.
- A stacked aggregate suppressed the phantom Scarlett input channels, but retained the 74-frame input safety offset.
- Adding subdevices never reduced the main device's margin. It could only raise the other scope.
- A TimeSync clock doubled the Scarlett margins from 74/14 to 148/28 and made the physical output a drift-corrected member.
- Negative extra-latency values clamped at zero. Positive values raised the aggregate safety offset exactly.
- Aggregate buffer sizes of 16, 512, and 4,096 frames did not change either safety offset.
- The aggregate safety-offset property was not writable.

The last genuinely supported candidate was `AudioHardwareAggregateDevice.setClockSource(_:)`. Apple permits a device, clock, or tap as the requested clock source, so a device-scoped tap looked like a possible way to retain the physical output stream without importing the whole device's input margin.

It did not work. On both the Scarlett and D10s, asking for the tap before I/O, during I/O, or through the aggregate composition still published the backing physical device as the clock source and retained 74/14. A tap-only aggregate published no clock source but kept the same margins. Neither USB device exposed a separate `AudioHardwareClock` object. The device-scoped tap carries its backing device's timing margins with it.

This closes the supported app-level design space. The aggregate's tap-to-output scheduling cost is:

`input safety offset + one callback + output safety offset + one callback`

GlassEQ controls the callback size. The physical output driver controls both safety offsets. Removing the USB driver's 74 frames would require a custom audio driver or system extension, which would add installation, approval, maintenance, and probably another clock domain to recover 1.542 ms at 48 kHz. That is not a sensible product trade.

## Silent Core Audio clients can prevent a route reset

Stopping GlassEQ and pausing Music did not make the Scarlett idle. `kAudioDevicePropertyDeviceIsRunningSomewhere` remained set for more than 40 seconds.

A query of Core Audio's process objects identified Firefox as a running output client. Firefox was not producing audible sound, but it still claimed the default output route. After Firefox quit, the Scarlett immediately became idle. We held that state for five seconds, then started GlassEQ. Both the 32-frame and subsequent 16-frame runs were clean.

This is useful diagnostic evidence, but it is not an acceptable startup constraint. GlassEQ cannot require users to close browsers, media players, or other silent clients before it starts.

### Aggregate-only buffer tuning fixes the shared-device startup problem

The most suspicious shared-state mutation was GlassEQ's physical-device buffer tuning. The first startup path wrote the preferred frame count to the physical output before creating the aggregate, then applied the resulting size to the private aggregate as well. Changing the physical device could disturb every client using the route.

The Scarlett measurements showed that this coupling was unnecessary. The physical device continued to report a 512-frame buffer while GlassEQ's private aggregate delivered stable 32-frame and 16-frame callbacks.

GlassEQ now leaves the physical device's buffer-frame property alone and requests 16 frames only on its private aggregate. This passed the cases that had previously exposed the bad route state:

- The physical Scarlett remained at 512 frames while the aggregate delivered 16-frame callbacks.
- The physical AirPods route remained at its Core Audio-owned size while the aggregate delivered 16-frame callbacks.
- GlassEQ no longer waits for the physical device to become idle or requires a silent Firefox client to release it.
- Normal playback, restarts, and output switching remained clean.

HAL still owns any internal work needed to connect the aggregate to its subdevice, but GlassEQ no longer mutates shared physical-device state. Waiting for `DeviceIsRunningSomewhere == 0` remains a diagnostic reset procedure, not product behavior.

### Digital silence does not make an active client safe to migrate

Later cold-start testing found a second, distinct Firefox failure. Starting in the separate-clock compatibility backend kept an already-playing YouTube stream clean. Firefox continued to report itself as an active Core Audio output process after the video was paused, however, so the conservative promotion gate did not open.

We tested whether the tapped signal itself could provide a more useful boundary. The compatibility backend required two continuous seconds below a `1e-6` sample threshold, stopped GlassEQ's direct physical-output IOProc while retaining the capture mute guard, waited at least two physical-device cycles, and then constructed the combined aggregate.

The experiment produced a precise negative result on the D10s:

- `17:56:01.785`: GlassEQ's direct D10s IOProc stopped.
- `17:56:01.863`: HAL activated the combined aggregate, 78 ms later.
- `17:56:01.876`: Core Audio attributed a safety violation to `org.mozilla.firefox`, 13 ms after aggregate activation.
- The reported gap was 163 frames, or 3.396 ms at 48 kHz, on Firefox's 512-frame I/O path.
- Resuming the paused video produced the same robotic audio as the original bad startup.

The direct path had ample time to stop, so overlap between GlassEQ's compatibility output and combined output was not the cause. Firefox was digitally silent but still owned a live HAL output client. Attaching the physical device to the aggregate disrupted that client and left its resumed stream in a bad timing state.

The early-quiesce experiment was removed. Digital silence remains an invalid handoff signal: it says nothing about whether the client still owns a running HAL IO context.

### Physical-first live tap attachment avoids the disruption

Follow-up isolation showed that attaching the tap and physical output in one aggregate creation was the disruptive operation on the tested D10s route, not stopping GlassEQ's compatibility output:

- Stopping the compatibility output IOProc without creating an aggregate left Firefox clean and produced no safety violation.
- Creating and destroying a physical-only aggregate, with no IOProc, tap, or start, also left Firefox clean.
- Creating the exact tap-plus-physical aggregate caused a Firefox safety violation before GlassEQ created or started its IOProc. Repeating the test at Firefox's incumbent 512-frame size did not prevent it.
- Starting an aggregate containing the taps installed HAL's muter for Firefox even when GlassEQ disabled every aggregate input stream for that IOProc. Stream usage therefore does not defer tap ownership.

macOS 26 exposes a supported alternative through `AudioHardwareAggregateDevice.setSubtaps(_:)`. GlassEQ now creates a physical-only private aggregate at the incumbent buffer size, starts its output IOProc, attaches the already-created `mutedWhenTapped` taps to the running aggregate, verifies their published order and channel layout, and only then changes the private aggregate from 512 to 16 frames. HAL briefly restarted GlassEQ's aggregate IO context when the taps were attached, but it did not re-anchor the physical device or report a safety violation.

The live composition readback contained only each tap's UID. It contained neither `kAudioSubTapDriftCompensationKey` nor `kAudioSubTapDriftCompensationQualityKey`. Apple's `setSubtaps` contract promises membership, not those settings. GlassEQ therefore does not rewrite the composition after attachment and does not claim high-quality drift compensation for the physical-first path. The complete-composition startup path still requests and validates it.

On macOS 26.6 with Firefox playing through a 48 kHz D10s, this ordering passed a raw passthrough probe, the production EQ runtime in debug and release builds, and the packaged sandboxed release app. It also passed the original paused-client case: Firefox remained `runningOutput=true` while paused, GlassEQ started at 16 frames, and resumed Firefox playback was clean. The release runtime reported zero underruns, dropped frames, saturation, and output timestamp jumps, with 2.5 ms steady tap-to-output latency. Three consecutive packaged-app start/stop cycles produced only a very faint transition crackle and tiny cutover, both considered acceptable for now, and no safety violation, overload, or timeline re-anchor.

This is evidence for the D10s and tested macOS build, not a guarantee for every driver. If live tap attachment or callback qualification fails, GlassEQ retains the separate-clock compatibility backend as a safe fallback. Low-rate Bluetooth headset routes still need that backend while their physical clock settles.

### Route switch with an explicitly routed incumbent

A separate diagnostic client stayed bound directly to the Scarlett while Firefox followed the default output from the D10s to the Scarlett. The first surrogate was invalid: its raw device IOProc had not disabled Scarlett's input stream. It activated the microphone indicator and coincided with severe output latency. After the surrogate set and verified an all-disabled input-stream usage mask, the microphone indicator stayed off and the latency disappeared. The original result therefore cannot be attributed to aggregate ordering.

With the corrected surrogate, both switch orderings passed:

- The normal complete-composition rebuild produced clean Firefox audio, normal subjective latency, no microphone indicator, no HAL safety violation or re-anchor, and 2.500 ms steady tap-to-output latency. GlassEQ recorded one paired 832-frame timestamp jump, but no underrun, dropped input, or audible fault.
- The physical-first rebuild was also clean at 2.500 ms steady latency. It recorded one input-only 992-frame jump and no output or paired jump. One transition observation reached 23.167 ms while the physical-only aggregate changed from 512- to 16-frame callbacks.
- Across both switches, the explicitly routed Scarlett client received 11,621 consecutive 512-frame callbacks with zero sample-time discontinuities.

GlassEQ therefore retains the complete-composition ordering when rebuilding an already-running combined backend. That path publishes and validates high-quality drift compensation, and the requested explicit-route control did not show client disruption. Physical-first ordering remains the default cold-start path. External-client detection gates promotion only after a failed physical-first start has entered compatibility mode.

The packaged release app then passed a broader hardware handoff on the same macOS build. The AirPods output route was stereo at 48 kHz while macOS separately listed the AirPods input side at 24 kHz. With Firefox active, GlassEQ cold-started the 48 kHz AirPods output through physical-first attachment: audio and latency were normal, there was no long dropout or microphone indicator, and HAL logged no safety violation or re-anchor. AirPods-to-Scarlett and Scarlett-to-AirPods switches both remained audibly clean on the normal complete-composition rebuild. The reverse switch logged one skipped GlassEQ cycle during the cutover, but it was inaudible and produced no safety violation or re-anchor.

## AirPods also accept 16-frame aggregate callbacks

We removed the Bluetooth-specific 64-frame preference and started the release app on an active AirPods Pro route at 48 kHz. Core Audio accepted the request rather than clamping it:

- Capture callback peak: 16 frames
- Output callback peak: 16 frames
- Tap-to-output latency: 0.667 ms
- Captured and played: 3,288,864 frames each
- Underruns, dropped input, and saturated samples: zero
- Subjective playback: clean, with no crackle heard

The latency number ends at the Bluetooth output timestamp. It does not include the AirPods codec, radio, or internal playback buffering, so it is not an estimate of acoustic latency. The result does show that GlassEQ can feed the Bluetooth route in 16-frame aggregate callbacks without adding a larger application-visible scheduling quantum.

## Headset mode exposes a combined-aggregate clock failure

Normal 48 kHz AirPods playback remained clean at 16 frames. When a conferencing app switched the same device into its bidirectional 24 kHz headset mode, the combined aggregate produced an audible timing disturbance about every 60 ms.

The failure did not look like ordinary starvation:

- Audio kept playing rather than dropping out completely.
- Capture and output callbacks continued at their expected sizes.
- Underrun, dropped-frame, and saturation counters remained at zero.
- Input and output timestamp-discontinuity counters accumulated together.
- Leaving headset mode immediately restored clean 48 kHz playback without a persistent fault.

Increasing the aggregate target, disabling tap drift compensation, and enabling tap mixdown did not fix the disturbance. Mixdown also carries the severe latency penalty described above. Aggregate-only buffer tuning kept the physical headset route at its Core Audio-owned 480-frame buffer and the private aggregate at 16 frames, but the periodic timestamp jumps remained.

The preserved separate-clock GlassEQ implementation was clean on the same 24 kHz route. In that run it used 64-frame tap capture, a 480-frame physical-output callback, 48-to-24 kHz conversion, about -1.4 ppm of clock correction, and a 2,047-to-2,048-frame reservoir. Its occupancy-derived bridge latency was about 42.65 ms.

This points to a route-specific combined-aggregate timeline problem, not a general inability to run the device or process its low-rate format. The application-managed bridge is slower, but it prevents the aggregate's input and output timestamp jumps from reaching the physical output as audible jitter.

GlassEQ therefore starts Bluetooth routes at 24 kHz or below on the separate-clock backend. Entering headset mode switches to that backend; leaving it restores the normal combined aggregate. The original hybrid release switched both ways without a relaunch, and subjective playback in headset mode was clean.

### Timestamp probe confirms a transitional HAL clock mismatch

A forced-combined diagnostic recorded the raw input and output `AudioTimeStamp` values for every discontinuity. The callback wrote into a preallocated 64-record circular buffer and copied it only after Core Audio stopped.

The first run began on the 48 kHz AirPods route and captured the switch into 24 kHz headset mode. The next run started while the physical device and combined aggregate both reported 24 kHz. During the broken period it recorded:

- 95 input jumps and 95 output jumps, paired in the same callbacks
- A repeating jump cadence of approximately 50 ms, 50 ms, and 60 ms
- 16-frame input and output callbacks throughout
- Zero underruns and dropped frames
- Identical sample-time and host-time errors on input and output
- `mRateScalar` fixed at `1.0`
- `mFlags` fixed at `0x7`, marking sample time, host time, and rate scalar as valid

The raw timestamps exposed the inconsistency. Between jump records, `mSampleTime` advanced at 48,000 units per second even though both devices advertised 24 kHz. At each discontinuity, the callback arrived 11.667 to 18.333 ms later than its 16-frame cadence predicted, and `mSampleTime` skipped the corresponding interval on the same 48 kHz scale. The recurring positive sample-time errors were 576, 736, and 896 frames.

After roughly five seconds, Core Audio issued one large negative sample-time reset of 238,828 frames. The periodic jumps then stopped. A later forced-combined run started only after Teams headset mode had fully settled. Both the physical device and aggregate reported 24 kHz, 239,584 frames passed in ten seconds, and the probe recorded no timestamp discontinuities.

The headset failure is therefore transitional rather than an inherent inability to run a combined aggregate at 24 kHz. HAL can publish the new nominal rate before the aggregate timeline has stopped advancing on the old 48 kHz scale. It reports the timestamps as valid and keeps `mRateScalar` at `1.0`, so the application receives no metadata warning. Since the aggregate presents one input/output callback, the same clock correction reaches both sides and becomes audible.

The separate-clock fallback remains the safe behavior during the transition. The experimental policy now uses it while the headset route settles, verifies the physical device clock, and only then tries the combined aggregate. The clean steady-state test makes that plausible, but repeated hardware transition testing is still required before treating it as proven product behavior.

### Experimental transitional headset promotion

The first implementation keeps the compatibility backend running for six seconds after a low-rate Bluetooth route starts. It then samples the physical device clock for another 500 ms and requires `mSampleTime` to advance within two percent of the advertised sample rate. A valid `mRateScalar` must also remain within two percent of `1.0`.

If the clock agrees, GlassEQ creates the combined aggregate and watches its paired input/output timestamp-discontinuity counter for 750 ms before accepting it. A failed clock check or an immediate aggregate jump restores the already-proven separate-clock backend. GlassEQ makes only one promotion attempt per output transition, so a rejection cannot create a rebuild loop.

After promotion, the normal settled-route timestamp monitor remains active. One qualifying paired input/output discontinuity returns that route to compatibility mode for the rest of the output generation. This failure is deliberately kept out of the ordinary 16-to-32-to-64 aggregate-buffer ladder: the headset fault is a clock-domain transition problem, not evidence that the callback quantum is too small.

This policy avoids maintaining the bridge as the permanent low-rate playback path while retaining it as a bounded transition and recovery mechanism. It is covered by lifecycle and clock-slope tests. A real AirPods and Teams test confirmed that the route can settle in compatibility mode and promote to the combined aggregate. The first handoff caused a small playback jump, but steady combined playback was clean. The refined handoff now prepares the replacement output before quiescing the old backend; the remaining transition artifact stays on the hardware soak checklist.

### Teams can publish its own output route

Teams did not always switch the existing physical device into another format. With the Scarlett active, it exposed a separate `Microsoft Teams Audio` output with UID `MSLoopbackDriverDevice_UID`. Core Audio reported one channel at 48 kHz, GlassEQ obtained 32-frame capture and output callbacks, and tap-to-output measured 1.33 ms with clean counters.

GlassEQ treated it as an ordinary output device and used the fallback profile because it had its own UID. This is the right behavior. Conferencing mode should follow the actual Core Audio route, transport, format, and clock evidence. An application denylist would miss virtual devices like this and would disable working routes for no technical reason.

## The `isMixdown` trap

The device-scoped tap must use the selected hardware stream's native format. Setting `CATapDescription.isMixdown` to `true` looked like a reasonable way to retain support for multichannel streams, but it restored the old 43.500 ms latency on the Scarlett.

Removing `isMixdown` immediately restored 4.500 ms under otherwise identical conditions.

This was the decisive variable. The low latency does not come merely from naming a device in the tap description. It requires all of the following:

- A device-scoped tap
- One selected output stream
- The stream's native format
- No Core Audio tap mixdown

The current implementation therefore accepts native mono and stereo output streams and rejects wider streams. It does not silently fall back to the high-latency mixdown path.

## Scarlett microphone indicator

The combined aggregate exposed the Scarlett's physical input before the process-tap input, even though the aggregate description requested zero physical input channels. Its 74-frame input-side margin happened to match the Scarlett input metadata, which initially made the two look causally related. The output-only D10s later reported and imposed the same 74 frames.

The initial device-scoped experiment caused macOS to show the microphone-use indicator. This was a real input activation, not merely a misleading icon.

GlassEQ now configures `kAudioDevicePropertyIOProcStreamUsage` for its aggregate IOProc. On the Scarlett, the input usage mask is `[0, 1]`: the physical input stream is off and the process-tap stream is on. GlassEQ reads the property back and refuses to start unless Core Audio applied the requested mask.

Disabling the physical stream did not change the 4.500 ms latency. It removed the microphone indicator, retained 64-frame callbacks, and produced null data for the disabled physical-input buffer. The callback skips that buffer and reads the following tap stream.

An audible test also passed. Both test phrases reached the Scarlett output with the physical input disabled.

## Experiments that did not explain the result

Several plausible explanations turned out to be wrong:

- Disabling aggregate drift compensation did not change the original 43.500 ms result.
- The Scarlett's physical input explained the microphone indicator, but not the 74-frame scheduling term. The output-only D10s imposed the same term, and disabling the Scarlett input did not change latency.
- The sub-tap runtime latency property was absent or not writable.
- Adding 64 frames to the aggregate composition's sub-tap latency was retained in metadata but did not change callback timing.
- A negative sub-tap latency made the aggregate unusable. It exposed no valid latency metadata and delivered no callbacks.

The scope and format of the process tap were what mattered.

## Ad hoc builds can lose capture permission until relaunched

The first launch of the hybrid release produced one saturated sample, then complete silence, at the same time macOS displayed a new permission prompt. System Settings showed that the prompt was for System Audio Recording, not microphone access. GlassEQ was enabled there and was absent from the Microphone permission list.

The newly ad hoc-signed bundle had received permission while the process was already running. Its callbacks continued, but the process tap delivered silence. Relaunching the same build after the grant restored clean audio. The saturated sample did not cause the silence.

Development builds have a code-directory-hash designated requirement, so rebuilding an ad hoc app can make macOS treat it as a new capture identity. A stable Developer ID signature should avoid this per-build identity churn. During development, a new system-audio prompt means the running process must be relaunched before audio results are meaningful.

## System alerts need a separate low-latency path

The preference-based scheme in this section was the first working mitigation. The later two-tap experiment superseded it, but the intermediate result remains useful because it established how `systemsoundserverd`, direct I/O, and the Alert volume preference behave.

At 16 frames, a sound played by `systemsoundserverd` could open a second direct I/O context on the physical output. Some of those starts caused a Core Audio safety violation and a paired aggregate timestamp jump. The same registered alert was clean when GlassEQ excluded the daemon's Core Audio process object from its tap. Repeated tests then produced direct system-alert I/O with no aggregate overloads or timestamp discontinuities.

A later screenshot on the D10s advanced the input and output timestamp-jump counters together by one. The screenshot produced no notification sound, and a three-minute unified-log window contained no matching public Core Audio overload or safety-violation message. This still has the signature of one aggregate-timeline discontinuity rather than independent capture and playback faults, but its trigger remains unproven. It is a transient route event, separate from the steady safety offsets measured above.

Excluding the daemon means alerts no longer pass through the profile preamp. That is unsafe with a large negative preamp because a listener may compensate downstream, making an unprocessed notification much louder than the music.

macOS stores the user-facing Alert volume slider in the global `com.apple.sound.beep.volume` preference. A live experiment changed the value from `1.0` to `0.501187`, played the same alert, and observed `systemsoundserverd` use `user vol 0.501187` immediately. No daemon restart was required. The already-open System Settings pane also moved its Alert volume slider from 100 percent to about 31 percent. The slider uses a nonlinear perceptual mapping, while the preference and daemon log use the audio gain scalar. Restoring the preference to `1.0` updated both the next alert and the visible slider.

The experimental build applied the active profile's negative preamp to that Alert volume while the combined aggregate was running:

`adjusted alert volume = original alert volume * 10^(min(preamp dB, 0) / 20)`

Stereo profiles used the more negative channel preamp. Positive preamp never raised the alert volume. The original value was restored on bypass, backend changes, normal stop, sleep, and termination.

The adjustment had its own atomic restoration record. On launch, GlassEQ restored an interrupted session only when the current preference still matched a value GlassEQ wrote. While processing was active, GlassEQ checked the preference twice per second. A value other than the last compensated value had to remain stable for two checks before it became the user's new base volume, so GlassEQ did not fight an in-progress slider drag. GlassEQ then reapplied the current preamp from that base. Stopping restored the newest base rather than the value from before the manual change. If GlassEQ stopped before it observed a manual change, it left the different current value alone. A live owner process also prevented another GlassEQ process from taking over the same setting.

App Sandbox blocked real changes to the global preference unless the signed app had the shared-preference read-write exception for both `.GlobalPreferences` and `kCFPreferencesAnyApplication`. Granting only `.GlobalPreferences` was deceptive: Core Foundation updated its process-local cache and read back the adjusted value, but synchronization returned `false` and the stored preference stayed unchanged. A sandboxed probe with both domains successfully applied and restored a different value. The experimental build therefore required the complete entitlement pair. The final two-tap implementation removes both the preference writer and those exceptions.

This preference key is not a documented app-facing macOS API. The experimental implementation kept it isolated and verified every write by reading the value back. Removing it also removes that compatibility risk.

## Two device-scoped taps remove the preference workaround

The alert-volume experiment solved the immediate loudness mismatch, but it changed a global user preference and covered only sounds that honor `com.apple.sound.beep.volume`. The screenshot sound exposed that limitation.

A read-only Core Audio process trace showed that both the Settings "Boop" alert and the screenshot sound come from `systemsoundserverd`. They do not share the same upstream volume behavior:

- Boop responds to the macOS Alert volume slider.
- The screenshot sound does not respond to that slider.
- `Screen Capture.aif` is also intrinsically quieter than `Tink.aiff`: its measured peak was -13.89 dBFS rather than -8.77 dBFS, and its RMS level was -34.66 dBFS rather than -28.70 dBFS.

One global preference therefore cannot match every system sound to GlassEQ's gain. The daemon itself is the useful boundary.

GlassEQ now creates two private, muted, device-scoped, non-mixdown taps for the selected output stream:

| Tap | Included audio | Processing |
| --- | --- | --- |
| Main tap | Every process except GlassEQ and `systemsoundserverd` | Profile preamp and filters |
| System-sound tap | Only `systemsoundserverd` | Profile preamp only |

Both taps belong to the same private aggregate and arrive in the same IOProc callback. GlassEQ processes the main samples, adds the preamp-adjusted system-sound samples, applies the existing output fade, and writes the result to the physical output. The mix needs no ring buffer, extra callback, or additional scheduling quantum.

This keeps notifications out of the profile filters without allowing them to bypass the profile preamp. Muting the tap removes the daemon's dry system-sound output from the final mix, but it does not prevent `systemsoundserverd` from starting its own physical-output AudioUnit and I/O context. The source still has to render before Core Audio can supply samples to the tap.

The release test passed audibly for both Boop and screenshots. The macOS Alert preference remained at its restored user value, `0.6535`, after GlassEQ launched. The listener also reported that alerts were no longer drowned out in a setup with macOS output and Apple Music both at 100 percent and volume controlled on the amplifier.

The two-tap route did not eliminate every timestamp correction. A screenshot taken after several minutes without a system sound still produced a one-frame input jump and a matching one-frame output jump. Screenshots taken soon afterward did not.

A focused Core Audio trace caught the cold event. `systemsoundserverd` started a fresh D10s I/O context when it began rendering the screenshot sound. Core Audio then reported `SafetyViolationOccurred` against GlassEQ with an I/O buffer size of 16 frames, `lateness: 14`, and a safety-violation time gap of 0.000375 seconds. At 48 kHz, that 0.375 ms gap is about 18 frames and slightly exceeds one 16-frame callback budget. A warm system sound 17 seconds later started the same context without an overload.

This connects the paired one-frame correction to cold Core Audio graph startup, not accumulated clock drift. The tap removes the dry playback, but it cannot stop the source process from opening the physical-output graph it needs in order to render. The exact event produced a diagnostic correction; no audible crack was reported during that test.

### Topology hardening

The first implementation resolved the current Core Audio process object IDs when it built the taps. That leaves a daemon-restart risk because a new `systemsoundserverd` instance may receive a new process object.

macOS 26 adds `CATapDescription.isProcessRestoreEnabled`. Both taps now enable it, allowing Core Audio to restore matching processes by bundle ID when they restart.

A later cold launch exposed a related startup flaw. `systemsoundserverd` was running as a daemon but had not yet published a Core Audio process object, so resolving its transient object ID made the whole audio engine fail. macOS 26 also lets a tap description include or exclude `bundleIDs` directly. GlassEQ now names `systemsoundserverd` that way in both tap descriptions. The system-sound tap can therefore be created while the daemon is dormant, and Core Audio attaches the daemon when its audio process appears. GlassEQ still excludes its own live process object explicitly.

GlassEQ also reads the aggregate composition back before starting I/O. It requires exactly the two expected tap UIDs and their requested drift settings. The returned UID order determines the input channel offsets. If HAL returns the taps in the opposite order, GlassEQ follows that order. If a tap is missing, duplicated, unknown, or has the wrong drift setting, startup fails rather than applying the wrong processing to either stream.

A focused build disabled drift compensation only for the normally dormant system-sound tap while leaving the main tap unchanged. The same cold screenshot still produced one input jump and one output jump. Secondary-tap drift compensation is therefore not the cause of the re-anchor, and both taps retain high-quality drift compensation in the final configuration.

The final mix has one remaining gain-stage risk. Music processed by the main path can already approach full scale before a system sound is added. GlassEQ uses the same smooth saturation curve as the EQ path for samples that overload during this addition and increments the saturated-sample counter. This prevents hard clipping, but repeated saturation can still make a loud notification over loud music sound compressed. It needs deliberate soak testing with hot profiles and positive preamp values.

## Resulting hybrid architecture

The normal-rate fast path uses this design:

1. Find the default output and its preferred stereo pair.
2. Select the native mono or stereo hardware stream containing that pair.
3. Create a private muted main tap bound to the output UID and stream. Exclude GlassEQ itself and `systemsoundserverd`.
4. Create a second private muted tap for only `systemsoundserverd`, bound to the same output UID and stream.
5. Enable process restoration on both taps so Core Audio can follow daemon restarts by bundle ID.
6. Create one private aggregate containing both taps and the physical output.
7. Make the physical output the aggregate's main subdevice and retain high-quality drift compensation for both taps.
8. Read the composition back, validate both tap UIDs and drift settings, and derive their input channel offsets from HAL's returned order.
9. Create one IOProc for the aggregate.
10. Disable every aggregate physical-input stream, enable both process-tap streams, and verify the readback.
11. Apply the full profile to the main tap, apply only the active preamp to the system-sound tap, and mix them in the same callback.
12. Recreate both taps and the aggregate when the selected output UID or stream changes.

There is no application-owned audio queue, clock servo, resampler, or priming state on this path. GlassEQ requests 16 frames only from the private aggregate and does not tune the physical device.

Bluetooth routes at 24 kHz or below start on the separate-clock fallback:

1. Keep the muted process tap in a tap-only private aggregate.
2. Capture at the tap's rate and feed a preallocated stereo ring buffer.
3. Drive the physical output with a separate HAL callback at its device-owned rate and callback size.
4. Use the occupancy servo and realtime PCM conversion to bridge the two clock domains.
5. After the route settles, verify the physical clock slope and attempt promotion to the combined fast path.
6. Return to compatibility mode for the rest of that output generation if validation or a later paired discontinuity fails.

This retains the old complexity only as a transition and recovery path where the combined clock domain has been shown to fail audibly.

## Soak-test results so far

The release implementation has passed the edge cases exercised so far:

- D10s and Scarlett Solo
- Output-device switching
- Bluetooth switching
- Entering and leaving Teams headset mode without a relaunch
- Sleep and wake
- Notifications
- Repeated start and stop
- Verified 64-frame baseline runs on normal-rate routes
- Clean 32-frame and 16-frame Scarlett listening runs, including 16 frames without physical-device buffer tuning
- Clean 16-frame AirPods Pro playback with 0.667 ms tap-to-output scheduling
- Clean AirPods Pro headset-mode playback through the automatic separate-clock fallback
- No observed underruns or dropped input frames
- No microphone indicator with the physical-input stream disabled
- Roughly 1 to 2 percent CPU use in the release app
- Audible Boop and screenshot tests through the dedicated system-sound tap
- No change to the user's Alert volume preference after the two-tap build launched

The verified Scarlett latency results are 4.500 ms at 64 frames, 3.167 ms at 32 frames, and 2.500 ms at 16 frames. Normal 48 kHz AirPods playback measured 0.667 ms to the Bluetooth output timestamp at 16 frames. The unsettled headset interval uses the slower bridge by design; its diagnostic figure is bridge occupancy, not a directly comparable tap-to-output timestamp measurement. A promoted steady headset route returns to the aggregate measurement.

## Remaining constraints

The architecture is much simpler, but it is not universal:

- The fast path currently supports native mono and stereo hardware streams. A multichannel stream would require broader native-stream handling. Core Audio's tap mixdown is not an acceptable fallback because it restored 43.5 ms on the Scarlett.
- A device-scoped tap captures only the selected device and stream. Audio explicitly routed to another device, including a distinct system-alert output, is outside GlassEQ's path.
- Output switching requires rebuilding the muted tap after macOS reports the new route. No dry-audio leak has been observed, but handoff behavior remains part of soak testing.
- Virtual devices, multi-output devices, and unusual stream layouts need explicit hardware testing. GlassEQ fails closed if it cannot isolate the tap from physical inputs.
- The separate-clock headset fallback restores the ring buffer, servo, resampler, priming, and recovery machinery on that route. It also adds roughly 42.65 ms of buffered bridge time in the tested AirPods mode.
- The current fallback policy is intentionally narrow: Bluetooth transport at 24 kHz or below. Other devices that exhibit the same combined-timeline failure will need evidence-based classification.
- The dedicated system-sound path depends on macOS continuing to publish these sounds through `systemsoundserverd`. A future daemon split would need another classification rule.
- A cold `systemsoundserverd` graph start can still cause one paired one-frame timestamp correction at a 16-frame buffer. The captured event was a Core Audio safety violation during physical-output I/O startup, not a drift-compensation failure. Warm sounds did not reproduce it.
- System-sound handling is not yet equivalent in the separate-clock headset backend. That path still captures the full system mix through one global tap and applies the full profile.
- Adding system sounds after the main DSP can exhaust output headroom. The smooth limiter prevents hard clipping, but the saturation counter must remain part of soak testing.
- The second tap's effect on release CPU, safety offsets, and callback timing still needs a recorded before-and-after measurement. The initial listening test proves routing and gain behavior, not long-term timing stability.

## Architecture decision

The criticism of the original separate-clock design was legitimate. Its ring buffer, occupancy controller, servo, resampler, and recovery logic solve real clock-domain problems, but Core Audio can remove those problems when GlassEQ uses the right tap topology on a stable route.

The first aggregate experiment did not prove that a combined aggregate was inherently slow. It proved that a global or mixed-down tap carries a large latency budget into the aggregate.

For the normal-rate native mono and stereo routes tested here, the device-scoped combined aggregate is the preferred architecture. It is simpler than the reference design and reduces measured tap-to-output latency from 26.345 ms to 4.500 ms at 64 frames, 3.167 ms at 32 frames, and 2.500 ms at 16 frames on the Scarlett.

The dedicated `systemsoundserverd` tap closes the largest behavioral gap in that architecture. System sounds now share the aggregate clock and profile preamp without passing through the profile filters or requiring GlassEQ to edit the global Alert volume preference.

The 24 kHz AirPods headset transition is the counterexample. A combined aggregate created before HAL's timeline settles has periodic input and output timestamp jumps that remain audible even with clean application counters. The separate-clock design is slower but clean during that interval. Once the physical sample-time slope agrees with the advertised rate, the combined aggregate can take over again.

The resulting decision is hybrid rather than ideological: use the single-clock aggregate wherever it behaves correctly, and retain the application-managed bridge for low-rate Bluetooth transition and recovery where it has demonstrated a concrete advantage. This preserves the latency and simplicity breakthrough for ordinary playback without accepting broken conferencing audio.

## Adaptive callback-buffer policy

The 16-frame result is real, but it leaves only 0.333 ms between callbacks at 48 kHz. That is smaller than some steady-state delays inside Core Audio. One captured cold system-sound start faulted a `coreaudiod` aggregate-context thread for 0.392 ms while GlassEQ's client I/O thread was waiting. A 32-frame period is 0.667 ms and a 64-frame period is 1.333 ms.

A later run supplied stronger evidence that this is not limited to screenshots. Before a debugger was attached, the runtime probe ring contained 22 paired input/output discontinuity records. The final uncontaminated record advanced both sample timelines by 608 frames at 48 kHz, or 12.667 ms. Both sides delivered 16-frame callbacks, valid sample and host times, and a valid rate scalar of `1.0000057521651913`. Their host-interval errors were 12.664 ms. The same time window contained no public `coreaudiod` or `systemsoundserverd` overload, safety-violation, device-change, or route-change log. Records from sequence 23 onward were discarded because stopping the process in the debugger caused much larger artificial jumps.

GlassEQ therefore treats 16 frames as an optimistic starting point rather than a promise. Automatic mode stores the smallest callback size that has proved reliable for each route fingerprint:

`physical output UID + selected native output stream index + nominal sample rate`

A new fingerprint starts at 16 frames. One qualifying interruption records evidence but does not change the route. A second interruption within five minutes advances that fingerprint from 16 to 32, or from 32 to 64. The evidence window and learned value are persisted, so relaunching cannot either erase one half of a real failure burst or make a single event permanent. Existing Automatic records written by the earlier one-shot policy reset to 16 because they do not contain enough evidence to satisfy the new rule; explicit fixed-size choices remain intact. Changing the native stream or sample rate creates a separate record because the same device can behave differently in another format or transport mode.

The automatic policy does not learn from every diagnostic counter change. It requires all of the following:

- The aggregate has been running for a two-second settling period.
- No start, rebuild, output change, or sample-rate change is in progress.
- The route UID, native stream, and nominal rate still match the fingerprint.
- Both the input and output sample timelines jump in the same callback.
- Both timelines had at least eight consecutive callbacks with valid timestamps, nominal sample-time progression, host-time slope within the callback tolerance, and a sane rate scalar before the jump.

Once the safer aggregate has started successfully, GlassEQ posts a silent notification explaining that it increased this route's audio buffer. Opening the notification selects the Output pane. That pane exposes Automatic and fixed 16-, 32-, and 64-frame modes. A fixed choice disables learning for that route. Automatic also offers **Retry 16 frames**, which clears the learned rung for the current fingerprint without affecting other devices, streams, or rates.

Automatic learning is reversible. A settled aggregate run counts as clean after five uninterrupted minutes without a qualifying discontinuity. Three clean runs lower the persisted value by one rung and rebuild the route at that size for revalidation. Any qualifying interruption resets the clean-run count. A route learned at 64 therefore retries 32 before 16, and any new failure burst moves it back up through the same two-event rule.

Startup now includes a bounded topology warm-up. GlassEQ starts the aggregate muted, lets both tap inputs and the output IOProc run for 32 callbacks, and then fades processing in. The wait is capped at 100 ms so a disconnected route cannot stall startup indefinitely. This warms GlassEQ's own aggregate and callback storage, but it cannot force a dormant source such as `systemsoundserverd` to construct its separate physical-output graph. Arbitrary steady-state Core Audio stalls therefore remain possible, and the adaptive ladder is still required.

This changes the product meaning of the buffer setting. Automatic means “the lowest latency this exact route has demonstrated reliably,” not “always 16 frames.” The user may override that conclusion for experiments. GlassEQ requires a short failure burst before moving up and periodically retries lower rungs after clean use, so neither one cold-path event nor one bad session becomes a permanent verdict.

## Same-device normal-rate transitions need fresh tap state

A packaged build on the built-in speakers exposed a different transition failure. Changing the same physical device from 96 to 44.1 kHz produced a loud recurring pop. The affected 44.1 kHz runtime reported a 512-frame physical buffer and 64-frame aggregate callbacks, 194 callback-start misses with no render overruns, 194 paired input/output discontinuities, and a last paired sample-time correction of 448 frames. Changing volume affected the popping only after a long delay or not at all, which is consistent with stale captured audio rather than a slow DSP callback.

The reverse and adjacent transitions showed the same lifecycle sensitivity. A 44.1-to-96 kHz change popped before compatibility mode took over. A change to 88.2 kHz entered compatibility mode immediately with extreme jitter. A 44.1-to-48 kHz change clicked, entered compatibility mode, and produced silence. In each bad compatibility state, **Retry audio engine** restored clean playback. Returning from the failed 96 kHz state to 44.1 kHz also cleared the symptom.

The unified Core Audio log for the 44.1-to-48 kHz case showed several GlassEQ aggregate IO contexts being created and destroyed during the automatic handoff. One replacement context then received paired timeline re-anchors about every 330 ms, each correcting 15,840 sample frames. Core Audio also reported an Apple Music safety violation of 835 frames, or 18.04 ms, during the churn. The explicit retry created a fresh aggregate and playback recovered. An experimental build that matched the private aggregate to the physical device's 512-frame callback did not prevent the failure and increased the aggregate churn, so that experiment was removed.

Code inspection then found that the automatic combined rebuild reused process taps when the output UID, native stream, and mute policy matched; nominal sample rate was not part of the tap identity. The compatibility backend similarly retained its capture runtime across normal-rate changes and refreshed it only when leaving a route at 24 kHz or below. A second packaged candidate made nominal rate part of combined-tap reuse and recreated compatibility capture whenever a normal-rate output no longer matched the tap runtime.

The hardware run rejected fresh tap identity as a complete fix. The 44.1-to-48 kHz transition remained severely jittery, and the following 88.2 and 96 kHz transitions produced no output. The driver log showed the old combined aggregate still alive while the physical clock changed. HAL stopped and restarted that old IO context several times before GlassEQ's settled rebuild destroyed it. At 88.2 kHz, Apple Music recorded a 3,203-frame, 36.497 ms safety violation during this interval. The replacement aggregate could therefore inherit an already disturbed client or tap state even though GlassEQ later created new process taps.

The next candidate releases the old aggregate and taps as soon as the nominal-rate or stream-format notification arrives, restoring direct playback while the device settles for 650 ms. Only then does it create new process taps. It reads each tap's published format before creating an aggregate, requires both rates to match the physical output, and recreates them on a bounded retry if they are still stale. The compatibility backend remains the failure fallback and the required path for unsettled low-rate Bluetooth routes; it is not the mechanism used to bridge normal-rate transitions.

The packaged candidate passed the same hardware sequence that had failed before: 44.1 to 48 to 88.2 to 96 and back to 44.1 kHz. The severe 48 kHz jitter and silent 88.2 and 96 kHz states did not return. This confirms the tested built-in output and macOS build. Other drivers still need their own transition soak tests.

## Whole-bank transitions and the render watchdog

The aggregate graph no longer needs a rebuild when the profile topology changes. GlassEQ prepares a complete processor bank away from the realtime callback, warms it with live input, and crossfades it into the active bank over 10 ms. Biquad banks receive 20 ms of live history. A convolution bank receives 16,383 frames so every tap of its impulse history is valid before the blend begins.

This matters for more than cosmetic editing. Filter-count changes, channel-mode changes, bypass, and biquad-to-convolution changes can all replace the DSP bank without stopping Core Audio. The old bank continues producing output during warm-up. Only the newest pending edit survives, and retired banks are released outside the callback.

The first bypass test found a real lifecycle bug. Applying a bypassed bank while Music was playing left the output silent until Apple Music stopped and GlassEQ was disabled and re-enabled. After correcting the transition state, the same operation recovered normally and repeated tests no longer lost output.

A separate watchdog observes render progress without touching the callback. One three-second steady-state stall stops and rebuilds the engine once. A second stall within 60 seconds stops processing and restores direct system playback until the user retries. The manual fault-injection test reached the intended final state and reported that rendering had stalled again instead of entering a rebuild loop.

The deadline recovery policy handles shorter bursts. Three missed callbacks within one second trigger remediation. Automatic mode follows its persisted route-specific ladder. A fixed buffer first rebuilds at the user's chosen size, then temporarily climbs through 32 and 64 frames if bursts recur within 60 seconds. It does not overwrite the fixed preference. Another burst at 64 stops processing. This cannot guarantee continuity during arbitrary scheduler stalls, but it can recover from the shorter poisoned states observed during ordinary use.

## Programme-loudness-matched A/B comparison

Ordinary EQ bypass is a poor listening comparison. It removes the filters and often removes the profile preamp too, so the louder branch tends to sound better before the frequency response gets a fair hearing.

GlassEQ's A/B path renders two branches from the same input:

| Branch | Preamp | Filters |
| --- | --- | --- |
| EQ | Active profile preamp | Active biquads or response curve |
| Filters Off | Same linked or per-channel preamp | None |

The comparison is transient render state. It does not mutate or persist the profile. For convolution profiles, Filters Off removes the response curve and switches the reference processor back to the parametric path, but keeps the preamp and keeps bypass disabled.

Both branches run through BS.1770 K-weighting. The matcher stores thirty 100 ms energy segments, forms 400 ms gating blocks, and applies the same absolute and relative programme gate to both branches. Using a shared gate matters because independent gates could compare different passages of the song. The rolling history covers up to three seconds.

GlassEQ attenuates only the louder branch. It never boosts the quieter one, which preserves the headroom already available in the profile. Gain changes settle over 500 ms, while switching between EQ and Filters Off uses the same 10 ms smoothstep blend as other bank transitions. Leaving comparison first returns to the EQ branch, restores any temporary matching attenuation, and then returns to the saved active profile.

The first live attempt exposed a readiness bug: Matched never arrived even with music playing. After fixing publication of the realtime comparison snapshot, the match became ready, switching both ways worked, and returning to normal processing was clean. This confirmed the whole workflow with a real programme rather than only synthetic energy tests.

## Minimum-phase FIR without added tap-to-output latency

Response Curve profiles now compile frequency and gain points into a 16,384-tap minimum-phase impulse. The compiler uses log-frequency interpolation with linear dB gain, clamps below the first point and above the last point, constructs the even log-magnitude spectrum, performs the even-length cepstral lift, exponentiates the resulting complex log spectrum, and transforms it back into a causal impulse. The persisted source contains the curve points and a synthesis version, not the generated samples.

The realtime processor is a hybrid convolver:

- The first 512 taps run as a vectorized direct head and produce tap zero immediately.
- The remaining 15,872 taps form 62 partitions of 256 frames.
- Each partition uses a 512-point real transform.
- Tail work is spread across sample-frame progress and has a 16-frame guard before the inverse transform is due.
- All transform setups, storage, and Accelerate paths are allocated and prewarmed before the bank reaches the callback.

The scheduler uses absolute sample frames rather than callback count. That distinction is necessary because a 480-frame render callback can cross more than one internal 256-frame boundary. Random and deliberately hostile chunk sequences are compared continuously with direct convolution, including seams around taps 510 through 514 and every partition boundary.

Minimum phase does not make a 16,384-tap filter computationally cheap by itself. Partitioned convolution does. Minimum phase places useful impulse energy near time zero and avoids a linear-phase delay, while the direct head makes that first output available in the current callback. The tail is computed before its samples become due. The result adds DSP work but no fixed buffering and no tap-to-output scheduling term.

The live D10s run confirmed that distinction. A Response Curve at 48 kHz with 32-frame aggregate callbacks still reported 3.17 ms tap-to-output, exactly the existing safety-offset and callback model. There was no convolution latency surcharge.

The fixed tap count has a sample-rate trade-off:

| Sample rate | Bin spacing | Impulse support |
| ---: | ---: | ---: |
| 48 kHz | 2.93 Hz | 341 ms |
| 96 kHz | 5.86 Hz | 171 ms |
| 192 kHz | 11.72 Hz | 85 ms |

That is ample for smooth headphone correction but can become coarse for narrow low-frequency room correction at high sample rates. EqualizerAPO `GraphicEQ:` import is implemented and was exercised with a real Sennheiser HD 58X curve. Imported arbitrary impulse responses, starting with REW WAV exports, remain separate work because their supplied samples and phase are the source material and must be preserved.

## Torture testing and the actual realtime limit

A six-minute screen-recorded torture run drove the machine close to zero idle CPU. Slight crackles coincided with timestamp jumps. The same failure pattern occurred with a biquad profile and with convolution, which made it unlikely that the FIR engine itself was poisoning the route.

The useful diagnostic split is:

| Category | Meaning |
| --- | --- |
| Start starvation | The callback was already at least one full period late when GlassEQ entered it. |
| Render overrun | The callback started in time, but GlassEQ's DSP itself consumed at least one full callback period. |
| Paired discontinuity | HAL advanced both input and output timelines across a lost or skipped service interval. |

The categories can overlap. A late callback may still complete in time relative to its delayed start, and one starvation event may or may not force HAL to rebase both timelines.

The final 48 kHz D10s capture at 32 frames provided a clean example:

| Diagnostic | Result |
| --- | ---: |
| Render deadline misses | 2 |
| Start starvations | 2 |
| Render overruns | 0 |
| Paired discontinuities | 1 |
| Captured / played frames | 3,181,984 / 3,181,984 |
| Underrun / dropped / saturated samples | 0 / 0 / 0 |
| Capture / output callback peak | 32 / 32 frames |
| Callback start late, p99.99 / maximum | 116.00 / 10,237.08 us |
| FIR direct head, p99.99 / maximum | 5.00 / 6.75 us |
| FIR scheduled tail, p99.99 / maximum | 16.50 / 42.62 us |
| Total render, p99.99 / maximum | 23.25 / 75.08 us |
| Completion late, p99.99 / maximum | 0.25 / 9,645.50 us |
| Tail completion | 0 frames minimum slack, 0 misses |
| Input / output timestamp jumps | 1 / 1 |

A 32-frame callback at 48 kHz has a 666.67 us period. GlassEQ's worst measured render took 75.08 us, while the worst callback started 10.24 ms late. Both deadline misses were start starvation, only one became a paired HAL discontinuity, there were no render overruns, and the partitioned tail never missed its own due frame. macOS did not schedule GlassEQ in time. The FIR scheduler did not accumulate debt.

The longer torture run also produced operating-system absences on the order of 45 ms. No 16-, 32-, or 64-frame low-latency policy can hide that. Adding 128- or 256-frame rungs only to make an artificial CPU-apocalypse test look cleaner would add product complexity and latency during conditions where the rest of the machine was already visibly unusable.

### Output repair after a paired discontinuity

GlassEQ now remembers the last emitted sample for each channel. When both HAL timelines jump, it smooths from that sample into the resumed programme over 1.333 ms, scaled by sample rate. This de-clicker runs after the DSP, system-sound mix, and output fade. It adds no look-ahead or buffering.

The repair made the crackle less sharp in the manual test, but the interruption remains audible because the source contains an actual gap. A 1.333 ms blend can smooth the reconnection edge. It cannot recreate 10 or 45 ms of missing audio. Hiding those gaps would require carrying a reservoir at least as large as the scheduler stall, which would give back the low-latency result the aggregate architecture was built to obtain.

The current policy is therefore deliberate. Smooth the edge, classify the cause, recover through the buffer ladder when ordinary contention repeats, and stop safely when the operating system disappears for longer than a low-latency engine can cover.

## Current working conclusions

- A device-scoped, native-format, non-mixdown tap is the key to the low-latency aggregate. The first global-tap aggregate measured the wrong architecture.
- The fixed tap-to-output cost is the physical device's input and output safety offsets. USB's 74-frame input value is a driver constant GlassEQ cannot remove through supported aggregate controls.
- Sixteen-frame callbacks are real on the private aggregate, even when the physical device reports a much larger shared buffer. Automatic mode treats 16 as an experiment and learns 32 or 64 per device UID, native stream, and sample rate when steady-state evidence demands it.
- A single aggregate is the normal backend. The separate-clock bridge remains useful for the unsettled part of low-rate Bluetooth headset transitions and for rollback, not as the permanent headset renderer.
- System sounds need their own device-scoped tap so they keep the profile preamp without passing through the EQ filters. Cold `systemsoundserverd` graph startup can still provoke a HAL correction at 16 frames.
- Whole-bank transitions let profile topology change without rebuilding Core Audio. The watchdog and deadline ladder cover stalled or poisoned render sessions without rebuilding the graph.
- Programme-loudness A/B keeps the preamp, compares the same programme windows, and attenuates only the louder branch. It avoids the usual louder-is-better bypass bias.
- The 16,384-tap minimum-phase response curve adds compute but no fixed tap-to-output latency. The head is immediate and the partitioned tail completes against frame deadlines.
- Under severe contention, the measured failure was callback start starvation. Biquads and FIR failed in the same way, FIR render cost stayed far below one callback period, and the tail scheduler recorded no debt.
- No application can make a low-latency stream continuous when macOS fails to schedule it for 10 to 45 ms. GlassEQ can soften the return and recover, but actually concealing the hole requires latency paid in advance.

## macOS 27 AirPods buffer clamp

On 2026-09-15, upgrading a MacBook Pro from macOS 26.6.2 (`25G83`) to macOS 27.0 (`26A428`) changed a successful 32-frame AirPods Pro 2 buffer request into a 256-frame result after music playback. Core Audio returned `OSStatus 0` for the request on both versions. The property readbacks and actual IOProc buffer sizes agreed with each other.

GlassEQ exposed the symptom as “32 selected, 256 frames active.” Its supplied diagnostics showed 256-frame capture and output callbacks with no buffer escalations, deadline misses, or underruns. Standalone probes reproduced the clamp without GlassEQ, process taps, or DSP.

### Reproduction and measurement

The aggregate-only probe creates one private aggregate containing the selected physical output as its main subdevice, with physical input channels disabled in its description and drift compensation disabled for that subdevice. It requires an output-only device and verifies that the aggregate also exposes no input streams. It creates no process taps.

The probe starts a silent output IOProc at the incumbent buffer size, records baseline callbacks, then requests 32 frames through `kAudioDevicePropertyBufferFrameSize` on the running aggregate. It reads physical and aggregate properties immediately and after nominal waits of 100 ms, 500 ms, and one second. After excluding that settlement interval, it records another callback histogram, stops the IOProc, and destroys the aggregate. The wrapper verifies the original physical buffer property and restores it if necessary.

The histogram counts actual output frames by dividing the validated output buffer's `AudioBuffer.mDataByteSize` by the stream format's `mBytesPerFrame`. Storage is preallocated; the callback outputs silence and does not allocate or log. Self-tests cover frame counting, silence, settlement exclusion, and invalid buffers. The observation windows use sleeps, so total callback counts are not precision timing measurements or end-to-end latency measurements.

The playback-state comparison on the first affected macOS 27 MBP was:

1. Disconnect and reconnect AirPods, then run the aggregate-only probe before playing music: 32-frame callbacks were available.
2. Play music, pause, and rerun without reconnecting: the request produced 256-frame callbacks.
3. Quit the player and rerun: the 256-frame result persisted.
4. Disconnect and reconnect AirPods, then test before playback again: 32-frame callbacks returned.

A separate direct physical-output probe also produced 256-frame callbacks after playback and quitting the player, with no aggregate or process tap. It restored and verified the original 512-frame physical property afterward. An earlier direct-output run accepted 32 frames, but its preceding playback history was not recorded. The affected Mac's built-in speakers accepted GlassEQ's selected 32-frame size.

### Same Mac before and after upgrading

The controlled comparison used one MacBook Pro (`Mac17,9`, Apple M5 Pro) and the same AirPods Pro 2 (`A2698`) at 48 kHz, stereo Float32, eight bytes per frame. System Profiler reported AirPods and case firmware `9A348` in both captures. The Mac hardware identity, output UID, capture script, probe executable, probe source, and wrapper matched across the upgrade; archived files and SHA-256 manifests were verified.

Both captures record the tester confirming this sequence: play music for about ten seconds, pause, leave the player open, and keep AirPods connected. GlassEQ was quit. The exact player/version and ANC/Spatial Audio settings were not recorded in the context fields.

| Measurement | macOS 26.6.2 (`25G83`) | macOS 27.0 (`26A428`) |
| --- | ---: | ---: |
| Requested aggregate buffer | 32 frames | 32 frames |
| Request status | 0 | 0 |
| Aggregate property at every post-request readback | 32 frames | 256 frames |
| Actual settled IOProc buffers | 3,521 callbacks of 32 frames | 458 callbacks of 256 frames |
| Invalid buffers | 0 | 0 |
| Physical buffer throughout and after cleanup | 512 frames | 512 frames |
| Advertised physical and aggregate ranges | 15...960 frames | 15...960 frames |

Every capture step exited successfully, and both aggregates were destroyed successfully. The short `coreaudiod` streams captured the corresponding decisions:

```text
macOS 26.6.2, 2026-09-15 19:49:31.939 EEST:
  handle buffer frame size change, old 512 new 32

macOS 27.0, 2026-09-15 20:11:58.490 EEST:
  A2DPAudioDevice::GetCalculateBufferFrameSize with HAL Request : 32
  A2DPAudioDevice::GetCalculateBufferFrameSize returning 256 for HAL Request : 32
macOS 27.0, 2026-09-15 20:11:58.491 EEST:
  handle buffer frame size change, old 512 new 256
```

The upgrade also changed the Mac's firmware:

| Component | Before upgrade | After upgrade |
| --- | --- | --- |
| Mac system firmware | `18000.161.10` | `20457.1.29` |
| Bluetooth controller MAC firmware | `1.544.0.0` | `26.72.12.0` |
| Bluetooth controller PHY firmware | `2.1.527.0` | `3.1.46.0` |

### Scope and status

The same-Mac comparison ties the changed behavior to the upgrade. It does not isolate the OS software, Bluetooth driver, and controller firmware changes from one another, or establish whether Apple intended the new behavior. The direct-output and reconnect comparisons above were performed on the first affected MBP; they have not been repeated on the newly upgraded Mac.

The unchanged advertised range does not establish that macOS will grant 32 frames after playback. A physical property of 512 frames also does not imply 512-frame aggregate callbacks: the before-upgrade run delivered real 32-frame buffers while the physical property stayed at 512. The 32-to-256 clamp is not evidence of an EQ overload, a process-tap requirement, a universal minimum for Bluetooth devices, or a measured increase in end-to-end acoustic latency.

No reliable workaround for sustained playback is established. Reconnecting restored 32-frame callbacks before music playback in the isolation test, but that result does not show that requesting a small buffer before playback preserves it during listening. GlassEQ continues to show the selected and active sizes separately; the reported 256-frame size reflects the observed Core Audio result.

As of 2026-09-15, Apple Feedback **FB24790758** is awaiting a response. Output settings show an inline notice on macOS 27 for Bluetooth and Bluetooth LE routes, describing the possible 256-frame result. The notice uses “may” because the hardware reproduction covers AirPods Pro 2. No application buffer-policy change has been made for this finding.


## 2026-09-20: owned convolution scratch and comparison API removal

The comparison cleanup removes the unused reference-kind API and attenuation-dB reporting. Comparison always auditions the draft against that draft with its filters off. Matching still uses the same linear gains, smoothing, parallel rendering, and exit ramp. The public/IPC changes are recorded in `ReleaseNotes-unreleased.md`.

The remaining ten mutable convolver Arrays and the outer convolver Array have been replaced with exclusive storage. Each convolver owns one 135,168-byte allocation: eight 256-Float regions and two 15,872-Float spectrum histories. The four measured inline buffers remain unchanged. Prepared configurations retain only immutable kernels and their paired DFT setups; each processor allocates, touches, and prewarms its own history before publication. The convolver slot stride is 10,520 bytes, but a processor move transfers its bank pointer, not those slots or their sample storage.

### Ownership and realtime audit

`EQProcessor`, `RealtimeHybridConvolver`, the convolver bank, `RealtimeEQTransition`, and `EQTransitionRenderResult` are noncopyable. Compiler-negative probes rejected explicit copies of all three public owning types. Adoption exchanges optional ownership slots only after validation succeeds. Rejected candidates remain in their publication boxes for off-thread reclamation. Both audio backends take retired processors out of the result before its callback scope ends; the separate-clock backend retains its playback-watermark rule. Completed transitions now require the publication box to exist instead of silently dropping retirement ownership when that invariant is broken.

The optimized release `GlassEQCore.o` was disassembled with `llvm-objdump`. Its convolution channel loop (including the inlined direct head and tail accumulation), `accumulateTailPartition`, `beginTailJob`, and `finishTailJob` have no retain/release, uniqueness, Array-copy, malloc, or memcpy calls. Tail accumulation calls `vDSP_zvma`; forward/inverse transforms call the prewarmed `vDSP_DFT_Execute`. Accumulator clearing remains bounded in-place zeroing. `reset()` uses three in-place `bzero` calls and scalar stores, with a 16-byte stack frame and no large temporary. Both adoption entry points contain no calls after changing slot assignment to `swap`.

The audit caught a 10,520-byte temporary memcpy when testing an optional convolver through the bank's borrowing subscript. Checking presence directly inside the bank removes that temporary. Swift 6.4 also emitted a reference to private bank metadata in optimized client destruction code, causing a release link failure. Giving the internal bank `@usableFromInline` visibility fixes that compiler boundary without exposing a public storage API.

The transition's private alternate-sample Array and the biquad state Array still have compiler-generated uniqueness checks. They are constructed independently, never exposed, and now sit inside noncopyable owners, so no operation can share their mutable storage. This is distinct from claiming that every generated CoW branch disappeared. The new scratch and convolver slot storage have no CoW mechanism at all.

A separate optimized offline lifetime harness interposed `malloc`, `calloc`, `realloc`, `free`, `posix_memalign`, `malloc_zone_malloc`, and `malloc_zone_free`, with positive allocation/free controls. Across 4,000 render calls with chunks `[1, 7, 16, 63, 128, 255, 256, 257, 480, 511]`, it observed **zero allocations and zero frees** in marked callback intervals. Those intervals included comparison entry, selection, exit, successful retirement transfers, and wrong-rate/busy adoption rejection. All three retired processors were released outside the marked intervals. This is an offline DSP/handoff check, not a HAL or physical-route trial.

### Release measurements

Measured on Mac17,9 / Apple M5 Pro, macOS 27.0 `26A428`, Apple Swift 6.4 `swiftlang-6.4.0.34.1`, targeting arm64 macOS 26. Baseline: `94580ef`. Candidate includes comparison cleanup `e1b3db5` and the owned-storage change. Both standalone offline executables link their corresponding optimized release `GlassEQCore.o` and use the same harness compiled with `-O -whole-module-optimization -swift-version 6 -target arm64-apple-macos26.0`. These numbers describe those executables, not an installed app or acoustic latency. No process tap was created.

An initial seven-pair series used 20,000 short-block or 4,000 large-block iterations and showed substantial run-to-run noise. A second series used five alternating baseline/candidate pairs, 200,000 short-block or 12,000 large-block iterations, and at least 8,192 warm-up calls. Each sample times DSP only; buffer refill is outside the interval. Inputs are stereo; FIR cases use a 16,384-tap magnitude-curve kernel. All checksums matched exactly. Comparison cases include both changes, so their timing cannot be attributed solely to scratch storage.

| Case | Baseline median mean (ns/call) | Candidate median mean (ns/call) | Mean paired change, 95% bootstrap interval |
| --- | ---: | ---: | ---: |
| `graphic31-16f-48k` | 3,945 | 3,929 | -6.8% [-21.0%, +1.7%] |
| `graphic31-16f-192k` | 3,832 | 3,728 | -10.7% [-28.3%, -1.1%] |
| `graphic31-blend-16f` | 8,740 | 8,643 | -6.7% [-19.3%, +1.5%] |
| `graphic31-comparison-16f` | 4,710 | 4,591 | -1.9% [-7.0%, +1.4%] |
| `fir-16f-48k` | 1,485 | 1,346 | -8.8% [-20.0%, -0.9%] |
| `fir-16f-192k` | 1,500 | 1,397 | -7.5% [-15.4%, -1.4%] |
| `fir-480f-48k` | 44,179 | 41,386 | -6.8% [-7.9%, -5.8%] |
| `fir-irregular` | 18,204 | 17,329 | -3.6% [-9.1%, +2.5%] |
| `fir-blend-16f` | 3,151 | 3,166 | -2.4% [-6.8%, +3.5%] |
| `fir-comparison-16f` | 1,829 | 1,758 | -5.5% [-9.1%, -1.9%] |

Negative changes mean less elapsed time. The clearest repeated steady-state result is the 480-frame FIR case, about 6.8% faster in the longer series. The 16-frame FIR results favor the change, but their intervals are wide. Irregular and blending results are inconclusive in the longer series. The untouched graphic-31 controls also moved: the 192 kHz control's paired estimate was -10.7% despite a much smaller median shift. Scheduling/frequency variation and code layout remain confounders; a bootstrap interval does not remove them. Sub-2% differences remain non-evidence, and this run does not justify precise small-effect claims even above that threshold. The adoption decision rests on eliminating shareable mutable scratch and its render-time allocation paths, with no observed output change.

Exact measured SHA-256 values:

| Artifact | SHA-256 |
| --- | --- |
| `baseline/bench-long` | `6af74a5e1c7bdd6b67755e534b979bdd8f1d00816b69d7ba0af59a6162eed17a` |
| `candidate/bench-long` | `a89ff30ab8035d8d5c2b52ed65ae2f8b7d62abc31049f38d398d5ca80bb0cb0b` |
| `baseline/GlassEQCore.o` | `2bd7532444d5f0de64aba8027fa79c763b984874b28e2237863fd018d00a1e8b` |
| `candidate/GlassEQCore.o` | `70a33e0581d3afda47f36080a303c9644258afabc421da1907f9d959908610e9` |
| `Bench-long.swift` | `96db1843c4ad83d0b3aa967b5b43883a68f3a817e376986176187db75c6d717d` |

Raw series, harness sources, allocator audit, compiler-negative probes, disassembly, and summaries are retained locally under `/tmp/glasseq-owned-dsp/`.

### Regression coverage

The full suite passed 763 tests across 33 suites. Address Sanitizer passed the 157 core tests, including independent channel/processor histories from one prepared kernel, reset after filling the complete spectrum ring, boundary impulses, irregular render chunks, and comparison transitions. The ownership regression checks wrong-rate and busy rejection, successful consumption of both comparison slots, and transfer of the retired processor. Physical playback and route-transition validation were not performed for this change.

## September 20, 2026: playback-owned ring stall experiment

The single-producer/single-consumer ring on `b118a1fc92b09ea07e5daac6d33e82fffef5130d` recovered from synthetic stalls without stuck playback or transitions, but retaining queued audio during overflow exposed a freshness failure. After the source had been silent for 400 ms, resumed playback emitted another 64–65.7 ms of old signal. The simpler ownership model removes the spin gate; it does not by itself provide acceptable freshness after overflow.

### Method and boundary

`Tests/GlassEQAudioTests/SeparateClockStallExperimentTests.swift` drives the real `SeparateClockAudioBackend.AudioRuntime`, including DSP, ring, occupancy servo, Hermite resampler, and Core Audio PCM converter. It does not create a device, process tap, or live audio callback. The app's control loop, watchdog, route rebuilding, adaptive target escalation, and HAL scheduling are outside this experiment.

Each synthetic tick advances 20 ms of source and device time. Capture supplies 960 stereo frames at 48 kHz. Playback requests 960, 480, or 320 frames at 48, 24, or 16 kHz respectively. The ring uses its production capacity of 81,920 frames; this fixture selects a 3,072-frame priming reservoir and 1,024-frame DSP scratch buffer. These selected callback sizes and reservoir are not measurements of the connected AirPods configuration.

The left input is `0.1 + sourceFrame / 1_000_000`; the right is its negative. The harness checks finite output and stereo agreement. During unity-gain playback, it decodes each output block's midpoint to estimate source-sample age relative to the end of that tick's capture horizon. This is a synthetic sample-age measurement, not acoustic latency or callback execution time. Baseline midpoint age was 54.0 ms at 48 kHz and approximately 55.0 ms with rate conversion.

A stall omits one side's callback while advancing both timelines. Playback resumption therefore also exercises the timestamp-discontinuity path. There are no sleeps or scheduler-priority manipulations. Each case has 32 baseline ticks, injected faults, and 64 recovery ticks (1.28 seconds). The experiment ran on macOS 27.0 `26A428`, Apple Swift 6.4 `swiftlang-6.4.0.34.1`, arm64.

### Results

All 27 parameter cases produced identical JSON reports in debug and optimized builds.

| Fault | Observed recovery across 48/24/16 kHz output |
| --- | --- |
| Playback withheld for 500 ms, without filling the ring | Playback trimmed 23,999 buffered frames. The first resumed midpoint was back at baseline age. No input loss or underrun. |
| Playback withheld for 2 seconds, filling the ring | First resumed midpoint was 411.3–412.3 ms old. Midpoint age returned to baseline on callback 4. Rejected input totaled 17,151 frames, including the first recovery capture; playback trimmed 78,848 frames. |
| Playback withheld for 2.4 seconds | First resumed midpoint was 811.3–812.3 ms old. Midpoint age returned to baseline on callback 4. Rejected input totaled 36,351 frames; playback trimmed 78,848 frames. |
| Capture withheld for 500 ms | One underrun, followed by silence during priming. Non-silent output at baseline age resumed on callback 4. |
| Six alternating capture/playback stalls | Each cycle withheld capture for 160 ms, restored both sides for 240 ms, withheld playback for either 240 ms or 2 seconds, then restored both for 240 ms. Both variants produced six underruns and six timestamp discontinuities. After the last cycle, no additional drops, trims, or underruns occurred during the final 1.28 seconds. |
| Source becomes silent after the ring fills | After 2 seconds without playback, the source supplied silence for another 400 ms while playback remained withheld. Resumption emitted old nonzero signal for 64.0 ms at 48 kHz, 65.625 ms at 24 kHz, and 65.6875 ms at 16 kHz. |
| Bypass or FIR transition while the ring is full | The complete fade was dropped. Completion stayed pending while writes were rejected, then completed on resumed callback 4. Settled output also decoded to recent unity-gain samples. The FIR destination was a full-length identity impulse. |

Callback 4 covers the 60–80 ms interval after resumption in this fixture. The stale-signal duration uses an absolute sample threshold of `0.0001`. Its roughly 64 ms duration follows the selected 3,072-frame reservoir; other targets can produce different durations.

Every case ended with 2,111 frames buffered after each of the final 16 playback calls. No adaptive render failures, nonfinite samples, or stereo mismatches were observed. The source-silence freshness assertion deliberately remains an expected failure at all three rates: it requires silence after the first resumed callback, allowing one callback for existing converter history. Passing recovery assertions must not be interpreted as passing this freshness requirement.

### Interpretation and verification

Playback trims to the newest frames still present in the ring. Once capture has rejected newer input, those retained frames can already be old. Trimming restores the occupancy target but cannot restore missing freshness. In the source-silence case, the old fragment was emitted without an underrun or render failure, so those counters alone would miss the problem.

Keep the single-owner cursor design as the basis for the next experiment. A narrow producer-to-consumer overflow notification could let playback discard stale queued audio and re-prime from subsequent input. That would trade the stale fragment for silence during priming, without allowing capture to modify the read cursor. It has not been implemented or verified here; converter history also needs to be checked with the same signal.

Run the fixture with:

```sh
swift test --filter SeparateClockStallExperimentTests
```

The full debug suite completed 770 tests with three recorded known issues, all from the source-silence assertion. The normal `swift test -c release --filter SeparateClockStallExperimentTests` command failed while linking the existing `GlassEQCoreTests` target, with a missing private `ConvolutionScratch` metadata symbol. Optimized validation instead used a temporary Swift package containing byte-for-byte copies of `Sources/GlassEQCore`, `Sources/GlassEQAudio`, and this test file. It linked Accelerate, CoreAudio, and AudioToolbox and ran only this fixture with `swift test -c release`. Its 27 cases completed with the same three known issues. Production sources were not changed during this experiment.

Local evidence is retained in `.build/stall-experiment/debug-results.json`, `release-results.json`, `debug.log`, and `release.log`. The isolated package is `/var/folders/32/jftc5wb534g1pzhpzhsf35340000gn/T/glasseq-stall-release-8xk0x7gk`. The optimized test executable at `.build/out/Products/Release/GlassEQAudioTests.xctest/Contents/MacOS/GlassEQAudioTests` under that package has SHA-256 `cb97c95cd7609a8ada949b874f9d8a34782edc165aab3b68c7649393ec4ca62d`. The harness SHA-256 is `738f2eea8f99a67916b7a37a087a783ac3051df00275b21ec5d99db57bfbfba1`.

Separately, Juho reported successful AirPods Pro headset-mode entry and exit with the experimental app. That is user-reported hardware evidence for route transitions; it does not establish behavior during a full-ring stall. This automated run did not alter the connected route or play audio through the AirPods.

## September 20, 2026: playback flush after capture overflow

The follow-up to `6d779f9` removes the stale fragment in the same offline fixture. Capture now requests a playback reset after rejecting input. Playback remains the only owner of the read cursor: it discards queued frames and re-primes from subsequent capture. This reuses the existing atomic reset flag, so repeated overflows coalesce without a queue, gate, or retry loop.

Resetting only the ring and Hermite history was insufficient. Direct 48 kHz playback became silent, but the Core Audio converter still emitted approximately 1.6–1.7 ms of retained signal at 24 and 16 kHz when playback resumed after priming. The final candidate feeds zeros through `AudioConverterFillComplexBufferRealtimeSafe` and discards its output before allowing captured audio through. Setup computes the drain length from the reported leading and trailing prime frames, converted to output frames and rounded up with one additional phase frame. Each callback drains at most its requested output frame count. This avoids calling `AudioConverterReset`, which lacks the fill API's explicit realtime contract.

### Observed recovery

The original 27 stall cases and three added small-callback cases pass without known issues. Debug and optimized builds produce identical reports for all 30 cases.

| Fault | Candidate result across 48/24/16 kHz output |
| --- | --- |
| Playback withheld for 2 or 2.4 seconds | First four resumed callbacks are silent. Fresh output starts on callback 5, at 80 ms in this 20 ms fixture, with midpoint age within 2 ms of baseline. No stale midpoint precedes it. |
| Source silent for 400 ms while the ring remains full | Every recovery callback is silent at the fixture's absolute `0.0001` threshold. The previous 64–65.7 ms fragment is absent. |
| Small callbacks, source stops during overflow | Capture uses 48 frames and playback uses 48/24/16 frames per 1 ms tick, with a 192-frame priming target. After 1.8 seconds of withheld playback and another 320 ms of silent capture, all 128 recovery callbacks are silent. Playback makes progress, and a later signal resumes at baseline age. The converted paths drain history across multiple callbacks. |
| Bypass or FIR transition during overflow | Completion remains pending during rejected capture and completes on callback 5, when non-silent playback resumes. A separate regression covers fades with zero, 128, or 512 accepted tail frames, including a completion watermark discarded by the reset. |
| Short playback stall, capture starvation, repeated alternating stalls | Existing recovery assertions still pass. Settled sample age and occupancy match the previous experiment, with no continuing drops or added underruns after settling. |

The full-ring 20 ms cases discard 82,688 buffered frames: the reset removes the 81,920-frame ring, and priming later trims 768 frames. This deliberately trades retained audio for silence while fresh input accumulates. The 80 ms recovery interval depends on this fixture's reservoir and scheduling; it is not a device-latency guarantee. If capture remains stopped, priming continues to return silence.

### Ownership and realtime audit

The producer publishes the reset after its partial write. Playback acquires and clears the request before resetting the ring. An overflow concurrent with playback can be handled on the next callback; capture never moves the read cursor or overwrites unread storage. Converter drain progress is playback-owned and is initialized during configuration while playback is stopped.

The new callback path uses existing input/output scratch, stack buffer descriptors, bounded zeroing, and at most one conversion fill per playback callback. It performs no property lookup, converter replacement, allocation, logging, lock acquisition, or wait in the added Swift code. In the optimized test executable, the drain helper has an 80-byte stack frame and calls only the realtime-safe fill API on its normal path; the zero-input branch calls `bzero`. Neither adds retain/release or allocation calls. This inspection does not measure the converter's internal allocations or prove hardware deadline compliance.

`swift build` and the full debug suite passed (771 tests, no known issues). The isolated optimized package ran 35 parameter cases across the stall and DSP-transition fixtures. As in the preceding experiment, isolation avoids the existing full-package release-test linker failure; production Core and Audio sources were copied byte-for-byte and verified against the checkout.

Evidence is retained under `.build/overflow-recovery-experiment/`: debug and release logs, sorted JSON reports, full debug-suite output, optimized disassembly, and indirect-symbol mappings. The isolated package is `/var/folders/32/jftc5wb534g1pzhpzhsf35340000gn/T/glasseq-overflow-release-lg3u_myk`. Its optimized test executable has SHA-256 `9cb68e34b8e121cb79314fc79c6404ad95b3d5adaa8a1c2a27760902700e427f`; the stall fixture has SHA-256 `5492e88ff017cf8914f28a27b5437370fa67d9f33c09f90edc987591ff7bfb22`.

These runs created no tap and did not change or use the connected AirPods route. HAL scheduling, acoustic recovery, and headset entry/exit with this follow-up candidate remain separate hardware checks.

## September 20, 2026: review fixes and regression cleanup

The review of `9e8984b` identified a recovery-policy gap: a converter flush that keeps failing could remain silent indefinitely when buffer adaptation was disabled. A single error did not permanently wedge the flush, because the next callback retried it. Decrementing the drain budget on every failed call would nevertheless be incorrect: the converter may have consumed no frames.

The existing 250 ms control timer now monitors playback health on every running compatibility output. Buffer adaptation still obeys the device-settings policy. An active render failure uses the existing bounded recovery path, retaining the current settings policy across the restart; another failure before healthy progress stops processing and releases the tap. Successful flush work clears the failure latch and advances health even when capture has not yet refilled the ring. Stale failure events do not request another recovery after success.

Two debug-only fault-injection regressions exercise both settings policies. One failed fill consumes no input, retries successfully, clears its failure state while capture remains stopped, and never emits the old signal when silent capture resumes. Sixteen consecutive failures keep output silent and request recovery under both policies. Replacing the converter through the runtime's configuration path then restores fresh output. These tests exercise the real flush and control-action selection; they do not invoke a HAL restart or prove its timing. The existing recovery-policy test still enforces one restart before terminal failure.

The reported converter/scratch lifetime race was not present in the traced handoff. `prepareOutputRebuildLocked` stops and destroys the old output IOProc and requires cleanup to complete before `prepareOutputHandoffLocked` configures the replacement. The mute flag is not the lifetime barrier. Configuration now states that precondition locally; no redundant cached converter property was added.

The ring publishes its write sequence before its cursor exposes the samples. Concurrent tests now check that the consumer's read sequence does not overtake the subsequently observed write sequence. Separate counter reads remain unsuitable as an atomic occupancy snapshot. Full-ring writes return without republishing cursors, copy helpers have explicit directions, and unused public and single-frame production APIs are removed. Consumer discards require callers to handle the returned count.

Converter rendering and flushing share one buffer/fill helper. Diagnostics separate capture frames dropped from buffered frames discarded, with a note that buffered discards include priming and recovery. Fade tests inspect destination-bank output on the callback reporting completion. The stall harness reuses sample arrays and stack buffer descriptors, shares settled-state assertions, and no longer emits investigation JSON. Earlier reports remain under `.build/overflow-recovery-experiment/`, together with the preserved reporting fixture `ReportingStallExperiment.swift`; commit `9e8984b` also retains that fixture. The redundant fixed-block overflow test was removed in favor of the irregular-block test with exact accepted-frame reconciliation.

### Verification

`swift build` and the full debug suite passed: 772 tests, no known issues. The focused ring, stall, and transition run passed 25 tests, including four debug fault-injection parameter cases. The new `Scripts/test-audio-ring-tsan.sh` passed all 15 ring tests and is wired into CI. It copies the actual source and tests into a temporary package, avoiding the unrelated Swift 6.4 `EQProcessor` sanitizer compiler failure. This is ring sanitizer evidence, not whole-backend sanitizer coverage.

The isolated optimized package passed 23 tests covering 51 parameter cases across the ring, stall, and transition suites. Production Core and Audio sources matched the checkout byte-for-byte. Its executable has SHA-256 `f20fcd3e1d0b5550b7ff273bde794bf5dcb6f88773c9b339ccf07eadaee4af4f`. Optimized disassembly shows bounded `memmove` calls in the directional copies, the realtime-safe fill call in the shared converter helper, and `bzero` in its silent-input branch, with no added allocation or retain/release calls in those paths. Converter internals and hardware deadlines were not profiled.

Logs, the isolated package path, and disassembly are retained in `.build/ring-review-validation/`. No physical audio, AirPods transition, or HAL failure-recovery trial was performed during this follow-up.

The temporary converter fault-injection hooks and their two debug-only tests were subsequently removed. The retained stall and overflow regressions are now named `SeparateClockPlaybackRecoveryTests`, with no experiment reporting or converter error injection in production sources.

### Guard lifetime and a single playback renderer

A sandboxed prototype at `03ea7fc` kept a silent global tap active while replacing the combined renderer. A UMIK-1 at one AirPod measured a 1.5 kHz pilot with a −12 dB preamp. On a Scarlett-to-48 kHz AirPods return, the first sustained protected level arrived at 690 ms. Direct-level playback was not detected. Rejecting a qualified startup left the pilot at the noise floor through a 2.12 s wait for retry. This run used identical preamps on both outputs and measured the AirPod only.

On an M5 Pro, four paired eight-second silent observations with the combined renderer active measured an extra 0.059 percentage points of app CPU, 0.81 MiB of physical footprint and 94 context switches per second with the guard. A continuous player and seven alternating guard states produced 65 measurable acoustic pulses. The three paired shifts were within 0.44 ms in either direction, below the 2 ms meter window. HAL reported 10.667 ms tap-to-output timing in both states. These prototype observations do not qualify the packaged app, establish battery life or bound peak gain.

### Packaged single-renderer acceptance, 18 November 2026

Juho reported that all three manual hardware checks passed with the sandboxed Apple Silicon debug build based on `03ea7fc`. The delivered `GlassEQ-Protected-Debug.zip` had SHA-256 `63dcd2b19a60e13decc9c8786ec30921fb31c67ca7bd23d259cb3b6d9a707577`.

| Check | Sequence covered |
| --- | --- |
| Destination preamp | Switch between Scarlett Solo USB at −6 dB and AirPods at −18 dB with audio playing, then reverse during a rebuild. |
| Cold enable with Firefox | Open GlassEQ with Firefox playing through the Scarlett, repeat with Firefox paused, check the microphone indicator and disable processing to return to ordinary playback. |
| Headset reversal and rejected startup | Leave a call while the AirPods route settles. Force startup rejection, exercise retry while muted, then recover by clearing the fault and retrying or by disabling processing. |

This sign-off qualifies the three sequences on Juho’s setup. The packaged run supplied a pass result for each check. The numerical timing and level traces above came from the earlier instrumented prototype.

Following that qualification, GlassEQ retired the separate-clock backend. The clock, bridge, and ring measurements above describe the earlier implementation.

### Offline DSP timing under load, 18 November 2026

The benchmark at `e6b877b` ran 20,000 renders per workload after 1,000 warm-up renders. A temporary arm64 executable linked the release GlassEQCore object and the diagnostic benchmark source with Swift 6.4.2 and `-O -whole-module-optimization`. Its SHA-256 was `375394a350b08ddad6cf2c994be8211fd75bed25c626dab906fc9d08c6dfb373`. It used an ordinary thread, synthetic stereo input and no audio device. Other build and VM activity was present on the Mac17,9 running macOS 27.2.1 (26B131).

| Workload | Rate | Frames | Mean µs | p99.99 µs | Maximum µs | Renders over period |
| --- | ---: | --- | ---: | ---: | ---: | ---: |
| 128 biquads/channel | 192 kHz | 16 | 31.03 | 7,602.00 | 15,732.25 | 284 |
| Same bank, repeated live preamp edits | 192 kHz | 16 | 53.20 | 4,521.50 | 17,327.38 | 514 |
| 16,384-tap FIR | 48 kHz | 17/255/1/257/480 | 30.33 | 2,444.83 | 4,846.75 | 2 |
| Same FIR, repeated live preamp edits | 48 kHz | 17/255/1/257/480 | 55.75 | 1,524.79 | 4,018.17 | 2 |
| Same FIR, Filters Off comparison | 48 kHz | 17/255/1/257/480 | 32.10 | 777.75 | 1,090.08 | 3 |

The 128-section edit exceeded the optional 50% mean budget, using 63.84% of the 83.33 µs period. All FIR cases completed every scheduled tail job by its due frame. Wall-clock render duration includes any descheduling between the two reads of the clock. To qualify 128-section edits on hardware, use a packaged build on a 192 kHz stereo route that actually grants 16 frames. Repeat the edits and read callback-start lateness, total render time, completion lateness and deadline misses separately.

### Alert input and profile Apply, 18 November 2026

Two standalone arm64 executables exercised the combined callback with synthetic buffers on the same Mac. Both used the Core module from `7d9e728` and Apple Swift 6.4.2 with `-O -whole-module-optimization` targeting macOS 26. The baseline SHA-256 was `1b3399fd8773eaae6c0dea8f99d8fc348f6c57deea31be06ee415d067f4464e9`. The candidate, with only the programme copy and alert mix changed, was `b7285645998738c9655454cd4d62194efdc9662f26a9ed74d06285ae72103903`. Nine workloads produced identical output and counters. No HAL device participated.

For stereo 48 kHz programme audio, flat graphic EQ, a duplex layout with no physical input, no alert samples and 480 frames, three alternating trials of 12,000 calls per build gave the following results. The rerun started after Swift compilation paused. Other desktop activity continued.

| Callback duration | Baseline | Candidate |
| --- | ---: | ---: |
| Median of run medians | 92.17 µs | 21.83 µs |
| Median of run p99.99 | 1.577 ms | 0.151 ms |
| Largest observation | 39.489 ms | 0.865 ms |
| Calls longer than the 10 ms period | 16 / 36,000 | 0 / 36,000 |

The result supports skipping absent channels. Tail timing varied by workload and run. With stereo 128-section EQ at 192 kHz and 16 frames, 344 baseline and 534 candidate calls exceeded the 83.33 µs period in 126,000 calls per build. Device callback-start and completion lateness still require a packaged trial.

A separate optimized Core executable (`5861bb0b4ad115853826d865e44226387668655ec249d1d4cf9539db8729bfe0`) measured preparation of a 5,136,962-byte library with thirteen linked 16,384-frame impulse responses at 48 kHz. Across 17 alternating pairs the median fell from 34.75 ms for two synchronous validations and encodes to 17.58 ms for a single preparation. The saved bytes matched the reference. This timed only preparation, with disk I/O and IPC outside the interval.

### Settings window memory, 18 November 2026

A single release-optimized arm64 fixture opened the real Settings editor ten times through the bundled helper, then ten times in the fallback in a fresh parent. It used an isolated identity, disabled processing, a synthetic stereo 48 kHz route with a nominal 256-frame buffer and thirteen linked 16,384-sample IRs. Both hosts displayed the same editor at the same size. The measured source included the window-lifetime changes in `aedf851` and preceded the ready-acknowledgment ordering change in `7eb1bce`.

The trial used Mac17,9, macOS 27.2.1 (26B131), Apple Swift 6.4.2 and ad hoc signing. The SHA-256 hashes of the parent and helper executables were `e03fcdbd8532e773598b8d9549fecd53ec2c8ee05cfccd1c62181201a2f855ce` and `503d5af9944105751c4397a29fa2cb29459ca1b411381e4da1bad8ae40d60d0b`. Each footprint used the median of three per-process readings from `proc_pid_rusage`. Open readings followed completion of all thirteen analyses by one second. Closed readings followed dismissal by ten seconds. Each helper had exited before the closed reading.

| Physical footprint (MiB) | Helper-hosted | In-process fallback |
| --- | ---: | ---: |
| Parent at cold start | 20.56 | 21.06 |
| Median total with Settings open | 136.66 | 91.64 |
| Parent after first close | 31.88 | 82.47 |
| Parent after tenth close | 39.53 | 89.00 |

The helper consumed more memory while the window was open. After ten closes its parent retained 49.47 MiB less. This comparison supports the bundled helper as the default host. It measured one fresh parent per arm and did not exercise listening or licensing.

### Physical-first tap stream publication on idle built-in speakers, 25 November 2026

On macOS 27.2.1 (`26B131`), the packaged app from `1c115e1` failed physical-first cold startup on idle MacBook Pro Speakers (`BuiltInSpeakerDevice`) after disconnecting USB audio devices and again on manual retry, leaving the processing mute guard active.

In both failures, `AudioHardwareAggregateDevice.setSubtaps(_:)` updated `aggregate.subtaps` and `kAudioAggregateDevicePropertyComposition` before HAL finished its asynchronous `PauseIO` cycle and registered the tap streams on the aggregate IO context:

- With no other client using `BuiltInSpeakerDevice`, stopping speaker hardware (`BuiltInSpeakerDSPDevice PerformStopIO`) held `HALC_ProxyIOContext::PauseIO` for 35–38 ms (`20:32:48.659`–`.696` and `21:37:00.075`–`.113`).
- `HALS_MultiTap_Engine::RegisterIOContext` did not publish the tap input streams until after `PauseIO` completed (`20:32:48.697` and `21:37:00.114`).
- `preparePhysicalFirstCombinedAggregate` read `kAudioDevicePropertyStreamConfiguration` (`kAudioDevicePropertyScopeInput`) once immediately after checking `subtaps` and composition, observed 0 input channels instead of 4, and tore down the aggregate 1 ms before `RegisterIOContext` ran.
- Earlier in the same session (`14:46:57`), physical-first startup on `BuiltInSpeakerDevice` succeeded because Apple Music already held the speaker device active (`count: 2 -> 1`), so `PauseIO` did not stop speaker hardware and finished in 2 ms.

`prepareCombinedAggregate(physicalFirst: true)` (formerly `preparePhysicalFirstCombinedAggregate` when tested on `5dea0f2`) now waits for `kAudioDevicePropertyStreamConfiguration` (`kAudioDevicePropertyScopeInput`) to publish an isolatable input stream-usage mask matching the prepared tap offsets (3 s bound, 1 ms poll, cancellation-aware) before applying input stream usage.

On the same machine and OS build with `BuiltInSpeakerDevice` idle:

- Four consecutive `GlassEQDiagnostics` runs (one 2 s run plus three 0.5 s runs separated by 2 s) started through the 36.3 ms `PauseIO` window, published `[2, 2]` input streams, stepped to 16-frame callbacks, and completed with zero underruns, zero dropped input frames, and zero saturated samples.
- One launch of the sandboxed, ad-hoc signed `.build/debug-app/GlassEQ.app` (`com.glasseq.app.debug`) cleared a 37.3 ms `PauseIO` window, reached running input/output at 16 frames (`isRunningInput=1`, `isRunningOutput=1`), and released both aggregates cleanly on quit.

This trial verified idle cold starts on `BuiltInSpeakerDevice` only. It did not run `./Scripts/build-release-app.sh` (which requires a clean Git checkout), reinstall `/Applications/GlassEQ.app`, or test live audible playback and USB/Bluetooth route switches.

### Four-frame biquad rendering, 2 December 2026

The renderer now processes up to four consecutive frames before storing each biquad's feedback state. A stereo edit with 128 active filters per channel exercises two banks during the crossfade. At 192 kHz and 16 frames, the render period is 83.33 µs.

An offline driver linked the arm64 release `GlassEQCore.o` from `204b4be` and `6e3d942` on an Apple M5 Pro running macOS 27.2.1, with Swift 6.4.2. It played the same stereo signal and started the next preamp edit after each transition completed. Eight paired runs reversed the order on alternate pairs. Each run warmed up for 1,000 calls and timed the next 20,000. The table gives the median of the eight run percentiles and the total overruns for each revision.

| Dense stereo edit | `204b4be` | `6e3d942` |
|---|---:|---:|
| Median elapsed time | 27.83 µs | 14.81 µs |
| 99.99th percentile elapsed time | 93.65 µs | 57.38 µs |
| Calls over the period by elapsed time | 72 / 160,000 | 5 / 160,000 |
| Calls over the period by thread CPU time | 65 / 160,000 | 4 / 160,000 |

Across 3,373,008 samples, outputs matched bit for bit and all 3,240 per-call diagnostic counts matched. Inputs included irregular buffer lengths, asymmetric channels and nonfinite samples. In a separate sparse one-frame workload, the new loop cost about 7 ns more per call on average. Physical callback-start and completion lateness still need a 192 kHz output that grants 16-frame callbacks.

### Short impulse rendering and callback boundaries, 2 December 2026

The HD 58X impulse in this repository has 3,000 frames. Its renderer previously prepared 62 tail partitions. Ten partitions cover every nonzero sample. The built-in one-tap convolution profile needs only the direct head.

An offline stereo driver compared the arm64 release objects from `7d9462a` and `f385bcb` on an Apple M5 Pro, macOS 27.2.1, Swift 6.4.2. Eight pairs reversed order on alternate runs. The 48 kHz playback and edit cases used 16-frame buffers and one million frames per run. The edit case prepared its next preamp change outside the timer. The table gives the median of the run means.

| Render workload | `7d9462a` | `f385bcb` |
|---|---:|---:|
| HD 58X impulse playback | 74.55 ns/stereo frame | 55.76 ns/stereo frame |
| HD 58X impulse, repeated edits | 155.80 ns/stereo frame | 114.59 ns/stereo frame |
| Built-in convolution profile | 75.01 ns/stereo frame | 7.32 ns/stereo frame |
| Full 16,384-tap GraphicEQ playback | 75.11 ns/stereo frame | 77.05 ns/stereo frame |
| Full 16,384-tap GraphicEQ, repeated edits | 156.29 ns/stereo frame | 160.01 ns/stereo frame |

All full-length coefficients still contribute. The full-length cases took about 2–3% longer in this comparison.

The 480-frame fade measurements cover the separate transition change in `60f82a5` (PR #52). It finishes each A/B and bypass transition at its sample boundary, then renders the rest of the callback with the new state. With only three fade frames left in a 480-frame callback, switching a 31-band stereo profile to bypass fell from 52.82 to 0.57 µs. Switching back fell from 52.64 to 39.98 µs. Each fade measurement covered 400 completions per run.

A direct double-precision convolution reference covered 27 kernels and 180,276 frames. The largest absolute sample error was 8.40 × 10⁻⁸. All 515 observed tail jobs met their frame deadline. Single-frame and irregular strided renders agreed bit for bit. A calibrated allocator probe counted zero render-thread allocation events for 1, 511, 512, 513, 769 and 16,384 taps, including the first call after prewarm.

One-frame callbacks still exceeded their 20.83 µs period in offline stress tests. An initial run of repeated 513-tap edits gave a worse wall-clock 99.99th percentile. Nine paired runs of one million such callbacks then measured 1.22 versus 1.13 µs at the 99.99th percentile of thread user CPU time. In the revised counter-instrumented runs, kernel time dominated all 1,040 wall-clock overruns, and 962 of them occurred in frames with no tail work. These counters do not identify the kernel activity or establish physical-device callback deadlines.

#### Timing the complete renderer change, 3 December 2026

The offline drivers linked the `GlassEQCore.o` objects from release app builds of `cd716b1` and `8e9e734`, the base and head of PR #51. An Apple M5 Pro ran macOS 27.2.1 and Swift 6.4.2. Other builds were active during this comparison.

At 192 kHz and 16 frames, the driver repeatedly edited a stereo profile with 128 active biquads per channel. Across 200 matched pairs of 5,000 renders in balanced, randomized order, median elapsed time fell from 38.92 to 15.88 µs. Elapsed time exceeded the 83.33 µs period in 4,192 versus 588 calls per million. Thread CPU time exceeded the same period in 594 versus 99 calls. Resampling pairs in consecutive groups of two gave a 95% bootstrap interval of 2,742 to 4,656 fewer elapsed overruns per million. Physical callback scheduling remains unmeasured.

At 48 kHz and 16 frames, eight pairs alternated the order for one million stereo frames per run. Full-length GraphicEQ playback rose from 79.61 to 82.67 ns per stereo frame, and repeated edits rose from 164.89 to 168.64 ns. Output checksums matched across revisions for both workloads. The FIR scheduler recorded zero missed partition deadlines.

A separate replay sent one maximum finite Float sample through a 100 Hz, Q 5, +12 dB peak filter at 48 kHz, followed by two seconds of silence. At `8e9e734`, the overflowed sample was silenced, but all 95,999 following frames reached full scale. At `78651fd`, resetting the affected section on Float overflow left all 95,999 frames silent. An independent one-second replay at 384 kHz with the 20 Hz, Q 10, +9 dB filter gave the same result for all 383,999 following frames. The drivers used the release app core objects and irregular callback sizes.

Repeating the million-call dense stereo edit workload with `8e9e734` and `78651fd` gave identical audio checksums and edit counts in every pair. Median elapsed time changed from 14.04 to 12.88 µs. Elapsed overruns changed from 291 to 237 per million and thread CPU overruns from 89 to 59. The paired 95% intervals spanned 171 fewer to 56 more elapsed overruns and 74 fewer to 16 more thread CPU overruns per million.

### Narrow bass filters at high sample rates, 2 December 2026

Rounding biquad coefficients to Float moved narrow resonances on high-rate outputs. A 20 Hz, Q 10 cut became a boost at 192 and 384 kHz. The renderer now uses Double coefficients and feedback and passes a Float sample between sections.

An offline driver played four seconds of a sine at 0.02 peak amplitude in irregular chunks and measured the fundamental over the last second. Each pair below gives the measured gain for a requested +9 dB boost and −9 dB cut.

| Output rate | 32 Hz, Q 5 before | 20 Hz, Q 10 before | Both filters after |
|---|---:|---:|---:|
| 44.1 kHz | +9.00 / −9.00 dB | +8.96 / −8.96 dB | +9.00 / −9.00 dB |
| 48 kHz | +9.00 / −9.00 dB | +8.87 / −8.92 dB | +9.00 / −9.00 dB |
| 96 kHz | +9.01 / −8.99 dB | +8.29 / −7.45 dB | +9.00 / −9.00 dB |
| 192 kHz | +8.72 / −8.87 dB | +2.46 / +0.24 dB | +9.00 / −9.00 dB |
| 384 kHz | +2.86 / −7.37 dB | −5.43 / +10.59 dB | +9.00 / −9.00 dB |

An independent double-precision direct-form I reference covered all five filter types, asymmetric stereo impulses and noise, irregular chunks, and filters at the route ceiling. The largest absolute difference across 15,728,640 samples at 12 rates from 8 to 768 kHz was 2.98 × 10⁻⁸.

Two batches isolated the precision change by comparing the `4526fff` and revised arm64 core objects. Both already contained the earlier render optimizations. They were built with Swift 6.4.2 whole-module optimization on an Apple M5 Pro running macOS 27.2.1. Each batch alternated order across ten pairs, warmed up each case for 1,000 calls and timed 20,000. With 128 sections per channel and repeated edits at 192 kHz/16 frames, the 99.99th percentile of thread CPU time fell from 72.92 to 53.96 µs in the first batch and from 62.40 to 53.23 µs in the second. Elapsed times at that percentile were 86.98 and 68.33 µs in the first batch and 98.15 and 99.08 µs in the second. For ten sections at 48 kHz/128 frames, edits cost an additional 0.63 to 0.98 µs at the median. No edit in that case exceeded its 2.67 ms period. These measurements cover an offline thread. Physical callback scheduling and audible output remain unmeasured.

The arm64 objects linked into the two release packages gave more variable results in the dense edit case. In ten pairs of 20,000 renders, elapsed time exceeded the 83.33 µs period 15 times before and 96 times after. One run accounted for 71 of the latter. We repeated the test in 200 matched pairs of 5,000 calls with balanced, randomized order. Median elapsed time changed from 14.33 to 14.13 µs and the 99.99th percentile from 80.92 to 83.96 µs. The two versions missed 88 and 107 deadlines in one million renders each. Thread CPU time at the 99.99th percentile rose from 67.25 to 77.29 µs, with 46 versus 84 calls over the period. Of those, 10 and 37 occurred during the fade. A paired bootstrap resampling two consecutive pairs at a time gave 95% intervals of 31 fewer to 72 more elapsed misses and 6 fewer to 85 more thread CPU misses per million.

### Returning from a volume-matched comparison, 2 December 2026

A stereo 1 kHz sine with a 0.1 peak played through a flat saved profile. The audition added a +12 dB peak filter at 1 kHz, Q 1. After five seconds both comparison branches were within 0.006 dB of flat. On `97c789b`, ending the comparison removed the matching attenuation before the saved bank finished warming up. Playback reached 0.398 peak before returning to 0.1.

The offline driver called the arm64 release-optimized audio runtime with silent system alerts at 48 kHz. It measured consecutive 1 ms RMS windows with 16-, 32-, 64- and 128-frame callbacks, then repeated the test with 17, 255, 1, 257 and 480 frames. The results agreed across callback sizes and both branch selections.

| Saved profile | Old peak level above flat | Old time above +6 dB | Revised peak level above flat | Revised time above +6 dB |
|---|---:|---:|---:|---:|
| Flat parametric | 12.000 dB | 32 ms | <0.006 dB | 0 ms |
| One-tap identity WAV | 12.000 dB | 353 ms | <0.006 dB | 0 ms |

The renderer now holds the audible A/B mix through warm-up and fades directly to the destination bank. An Apply test with a +12 dB draft reached its full gain during that fade. These measurements cover rendered samples in memory. A physical listening trial remains open.

Two timing tests covered actions before an audition finished fading in. The first sent the return command used by Settings 2,560 frames into the warm-up of a +12 dB impulse response. The cancelled audition used to reach full level. After the fix, the saved profile continued playing at its original level across all five callback schedules above.

For the second test, the programme was a 400 Hz tone with a 0.20 peak. A new comparison had a 4 kHz high-pass filter, and the listener selected Filters off while it warmed up. On `97c789b`, replacing an existing comparison took the signal 41.88 dB below its original level in a 2.5 ms RMS window. It spent 39.625 ms below −6 dB. Fading directly to Filters off reproduced the input samples exactly for both a fresh and a replacement comparison. Separate stereo tests included system alerts and a delayed FIR tap at frame 16,383.

A third test pressed Done five milliseconds into the fade to a +12 dB WAV. The last 1 ms window before Done was already 7.21 dB above the saved level. With an identity WAV as the saved profile, `d335490` continued to +12 dB and spent 352–353 ms above +6 dB after Done. Reversing the fade at its current position limited the highest subsequent window to +7.05 dB, with 1 ms above +6 dB across all five callback schedules. Pressing Apply at the same instant continued to +12 dB. A separate high-pass test queued another audition and selected Filters off before returning to the applied profile. Tying the selection to its audition kept the maximum sample error below 1.5 × 10⁻⁸ across the 24 command and callback schedules.

### Closing or applying a WAV audition during warm-up, 3 December 2026

An offline test fed a stereo 1 kHz tone to the optimized arm64 audio runtime at 48 kHz. The WAV contained a single tap with gain 4 (+12.04 dB). The test selected Filters off and closed the comparison 4,800 frames into warm-up. With the same WAV already active, `a211ffd` fell below +6 dB for 349–351 ms after Done. Carrying the restore request in the prepared slot held the output at +12.04 dB throughout. With a flat saved profile, Apply crossed +6 dB after 596–598 ms on `a211ffd`. Reusing the incoming FIR history brought that to 245 ms for fixed 16- and 128-frame callbacks and the irregular 17/255/1/257/480 sequence.

A separate replay switched to a full-length FIR comparison, selected Filters off, and reversed a second comparison eight samples into its fade. Keeping the fully selected Filters off branch frozen skipped two inaudible FIR tail completions in the next 480 samples. Both single-sample and 480-frame callbacks reproduced the reference signal exactly. Normal Filters off playback continued to run the FIR for loudness matching. These drivers used memory buffers. Physical callback timing remains unmeasured.

### Volume-match status during changes in programme level, 3 December 2026

An offline driver compared a flat profile with a +9 dB low shelf at 100 Hz, Q 0.7. It played a 1 kHz stereo tone at 0.05 peak with 60 Hz bass hits at 120 beats per minute. Each hit used an exponential envelope with an initial amplitude of 0.3 and a 60 ms time constant. At 48 kHz the driver rendered 480 frames per callback and polled the comparison every 100 ms. The final replay linked the arm64 SwiftPM Release `GlassEQCore.o` from `a1ba262` (SHA-256 prefix `bc8d7103081c`, Apple Swift 6.4.2, macOS 27.2.1).

With bass hits for four bars followed by two bars without hits, the measured level difference stayed above 0.5 dB for stretches of 2.0 and 2.4 seconds. At `a211ffd` the label switched 20 times and showed **Volume matched** on 381 of 601 polls between 5 and 65 seconds. Replaying those polls with a 500 ms hold still gave 20 switches and 421 matched polls. The 2.5 s hold in `a1ba262` gave 601 matched polls and zero switches. With hits in every bar both revisions gave 601 matched polls. Summing the same left-channel sample from each callback gave identical checksums across revisions, −154.576640 on the alternating sections and −130.636966 with hits in every bar.

A second replay fed identical 1 kHz tones to both branches and raised their peak from 0.008 to 0.4 for one 100 ms segment. Both gains stayed at unity. The first replay observed the spike and the next eight 100 ms polls. At `b61f980` the spike raised the relative gate and cleared the label for the first three polls. At `a1ba262` the label stayed matched for all nine.

A longer replay kept the quiet tone playing for 35 polls after the spike, long enough for it to leave the three-second window. An optimized build of the `b61f980` matcher cleared the label on polls 1–3 and again on polls 28–30, counting the spike as poll 1. The `0f370ef` matcher stayed matched on all 36 polls at eight sample rates from 8 to 768 kHz. After the signal stopped, fewer than four blocks passed the absolute gate and the label cleared at 2.7 seconds. A separate sustained +12.04 dB step in one branch cleared the label at 2.5 seconds and regained a match at 3.2 seconds. The tests `sharedLevelSpikeKeepsASettledVolumeMatch` and `matchedProgrammeHoldsBriefExcursionsAndClearsAfterSustainedMismatch` cover both cases.
