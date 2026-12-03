import AppKit
import SwiftUI

@MainActor
private enum OnboardingAppIcon {
    static let image: NSImage =
        Bundle.main.url(forResource: "GlassEQ", withExtension: "icns")
        .flatMap { NSImage(contentsOf: $0) } ?? NSApplication.shared.applicationIconImage
}

struct OnboardingWelcomeStep: View {
    var body: some View {
        VStack(spacing: 20) {
            Image(nsImage: OnboardingAppIcon.image)
                .resizable()
                .frame(width: 96, height: 96)
                .accessibilityHidden(true)
            OnboardingStep.welcome.heading(font: .largeTitle)
            onboardingNote(
                localized(
                    "GlassEQ is a system-wide equalizer. It follows whatever output macOS is using and shapes the sound on the way there."
                ),
                font: .title3
            )

            OnboardingMenuBarHint()
                .padding(.top, 8)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct OnboardingMenuBarHint: View {
    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 14) {
                Spacer()
                Image(systemName: "wifi")
                Image(systemName: "battery.75percent")
                Image(systemName: "slider.horizontal.3")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(6)
                    .background(Color.accentColor.opacity(0.15), in: .rect(cornerRadius: 6))
                Text(verbatim: "9:41")
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: .rect(cornerRadius: 10))
            .accessibilityHidden(true)

            onboardingNote(
                localized(
                    "There is no Dock icon once setup is done. Look for this icon in the menu bar to switch profiles, pause processing, or open Settings."
                )
            )
        }
    }
}

struct OnboardingLicenseStep: View {
    let state: OnboardingLicenseState
    let activate: (String) -> Void
    let removeStoredLicense: () -> Void
    // The key is also the management credential, so it is masked by default and dropped once
    // the step settles.
    @State private var licenseKey = ""
    @State private var keyIsRevealed = false

    private var keyIsBlank: Bool {
        licenseKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        OnboardingPermissionStep(
            step: .license, symbol: "key", state: state,
            explanation: localized(
                "The official build needs a license. Enter the key from your purchase email to activate this Mac. One license covers two Macs at a time."
            )
        ) {
            OnboardingPromiseRow(
                systemName: "number",
                text: localized(
                    "GlassEQ sends the key and a random installation ID. No device names or hardware identifiers."))
            OnboardingPromiseRow(
                systemName: "key.slash",
                text: localized("The key is not kept on this Mac. Save it in your password manager."))
        } status: {
            status
        }
        .onChange(of: state.isSettled) {
            if state.isSettled {
                licenseKey = ""
                keyIsRevealed = false
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch state {
        case .checking:
            OnboardingProgress(text: localized("Checking this Mac's license…"))
        case .awaitingKey(let notice, let failure):
            licenseForm(failure: failure) {
                if let notice {
                    onboardingNote(notice, style: Color.macOSSystemOrange)
                }
                HStack(spacing: 10) {
                    Group {
                        if keyIsRevealed {
                            TextField(localized("License key"), text: $licenseKey, prompt: Text(verbatim: "GEQ1-…"))
                                .autocorrectionDisabled()
                        } else {
                            SecureField(localized("License key"), text: $licenseKey, prompt: Text(verbatim: "GEQ1-…"))
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospaced())
                    .controlSize(.large)
                    .accessibilityLabel(Text(localized("License key")))
                    Button {
                        keyIsRevealed.toggle()
                    } label: {
                        Image(systemName: keyIsRevealed ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(
                        Text(keyIsRevealed ? localized("Hide license key") : localized("Show license key")))
                    Button(localized("Activate")) {
                        activate(licenseKey)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(keyIsBlank)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityHint(Text(localized("Registers this Mac with the licensing service")))
                }
            }
        case .replaceable(let notice, let failure):
            licenseForm(failure: failure) {
                onboardingNote(notice, style: Color.macOSSystemOrange)
                OnboardingLicenseRemovalButton(remove: removeStoredLicense)
            }
        case .unavailable(let message, let failure):
            licenseForm(failure: failure) {
                onboardingNote(message)
            }
        case .working(let text):
            OnboardingProgress(text: text)
        case .activated(let detail):
            VStack(spacing: 6) {
                onboardingStatusLabel(
                    localized("This Mac is activated."), systemImage: "checkmark.circle.fill",
                    color: Color.macOSSystemGreen
                )
                .symbolEffect(.bounce, options: .nonRepeating, value: state)
                onboardingNote(detail)
            }
            .transition(.scale(scale: 0.9).combined(with: .opacity))
        case .expired(let detail, let failure):
            licenseForm(failure: failure) {
                VStack(spacing: 6) {
                    onboardingStatusLabel(
                        localized("This Mac's subscription has ended."), systemImage: "exclamationmark.triangle.fill",
                        color: Color.macOSSystemOrange
                    )
                    onboardingNote(detail)
                }
                // A refunded or replaced license never refreshes back to life, so a different key
                // needs the old record out of the way first.
                OnboardingLicenseRemovalButton(remove: removeStoredLicense)
            }
        }
    }

    private func licenseForm(failure: String?, @ViewBuilder content: () -> some View) -> some View {
        VStack(spacing: 10) {
            content()
            if let failure { onboardingNote(failure, style: Color.macOSSystemOrange) }
        }
    }

}

/// Deliberately not the default action: removal drops local authority and releases the server
/// slot, so it takes a click and a confirmation that names both.
private struct OnboardingLicenseRemovalButton: View {
    let remove: () -> Void
    @State private var isConfirming = false

    var body: some View {
        Button(localized("Remove Stored License"), role: .destructive) {
            isConfirming = true
        }
        .controlSize(.large)
        .confirmationDialog(
            localized("Remove the stored license from this Mac?"),
            isPresented: $isConfirming,
            titleVisibility: .visible
        ) {
            Button(localized("Remove License"), role: .destructive, action: remove)
        } message: {
            Text(
                localized(
                    "This Mac stops being licensed right away, and its place on the license is released so another Mac can use it. You can activate a key again afterwards."
                ))
        }
    }
}

private struct OnboardingProgress: View {
    let text: String

    var body: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text(text)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

struct OnboardingAudioCaptureStep: View {
    let state: OnboardingAudioCaptureState
    let licenseMessage: String?
    let requestAudio: () -> Void
    let openPrivacySettings: () -> Void

    var body: some View {
        OnboardingPermissionStep(
            step: .audioCapture, symbol: "speaker.wave.3", state: state,
            explanation: localized(
                "To equalize your Mac's sound, GlassEQ captures the audio other apps play and writes the corrected version to the same output. macOS asks you to allow that once."
            )
        ) {
            OnboardingPromiseRow(systemName: "mic.slash", text: localized("The microphone is never read."))
            OnboardingPromiseRow(
                systemName: "lock",
                text: localized("Audio stays on this Mac. Nothing is recorded or sent anywhere."))
            OnboardingPromiseRow(
                systemName: "arrow.uturn.backward",
                text: localized("If GlassEQ stops or quits, playback returns to normal by itself."))
        } status: {
            if let licenseMessage {
                VStack(spacing: 10) {
                    onboardingNote(licenseMessage)
                    onboardingNote(localized("Choose Back to return to the license step."))
                }
            } else {
                status
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch state {
        case .idle:
            Button(action: requestAudio) {
                Label(localized("Allow System Audio Capture"), systemImage: "checkmark.shield")
                    .frame(minWidth: 240, minHeight: 28)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .accessibilityHint(Text(localized("Starts GlassEQ and shows the macOS permission prompt")))
        case .pending:
            OnboardingProgress(text: localized("Waiting for macOS…"))
        case .running(let outputName):
            onboardingStatusLabel(
                localized("GlassEQ is processing audio on \(outputName)."), systemImage: "checkmark.circle.fill",
                color: Color.macOSSystemGreen
            )
            .symbolEffect(.bounce, options: .nonRepeating, value: state)
            .transition(.scale(scale: 0.9).combined(with: .opacity))
        case .permissionDenied(let settingsError):
            VStack(spacing: 10) {
                onboardingStatusLabel(
                    localized("GlassEQ was not allowed to capture system audio."),
                    systemImage: "exclamationmark.triangle.fill", color: Color.macOSSystemOrange
                )
                onboardingNote(
                    localized("Turn on GlassEQ under System Audio Recording in Privacy & Security, then try again."))
                if let settingsError {
                    onboardingNote(settingsError, style: Color.macOSSystemOrange)
                }
                HStack(spacing: 10) {
                    Button(localized("Open Privacy Settings"), action: openPrivacySettings)
                    Button(localized("Try Again"), action: requestAudio)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
                .controlSize(.large)
            }
        case .failed(let message), .incompatibleProfile(let message):
            VStack(spacing: 10) {
                onboardingNote(message, style: Color.macOSSystemOrange)
                Button(localized("Try Again"), action: requestAudio)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
            }
        case .bypassed:
            VStack(spacing: 10) {
                Label(localized("Equalizer is off"), systemImage: "pause.circle.fill")
                    .foregroundStyle(.secondary)
                    .font(.body.weight(.medium))
                onboardingNote(localized("Continue setup, then turn processing on from the menu bar or Settings."))
            }
        }
    }
}

struct OnboardingPreferencesStep: View {
    let outputName: String
    let profileName: String
    let openSettings: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            OnboardingStepIcon(systemName: "gearshape", tint: .secondary)
            OnboardingStep.preferences.heading()

            VStack(spacing: 0) {
                LaunchAtLoginRow()
                Divider()
                OnboardingSummaryRow(title: localized("Output"), value: outputName)
                Divider()
                OnboardingSummaryRow(title: localized("Profile"), value: profileName)
            }
            .background(Color.macOSControlBackground, in: .rect(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            }

            onboardingNote(
                localized(
                    "GlassEQ starts with flat profiles. Settings has an AutoEq search that imports a correction for your headphone model."
                )
            )

            Button(localized("Open Settings"), action: openSettings)
                .controlSize(.large)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct LaunchAtLoginRow: View {
    @State private var launchAtLogin = LaunchAtLoginModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        @Bindable var launchAtLogin = launchAtLogin
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: $launchAtLogin.isEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(localized("Open GlassEQ at login"))
                    Text(localized("So your headphones sound right from the first song."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            if launchAtLogin.requiresApproval {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(localized("macOS needs your approval before GlassEQ can open at login."))
                        .font(.caption)
                        .foregroundStyle(Color.macOSSystemOrange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(localized("Open Login Items")) {
                        launchAtLogin.openApprovalSettings()
                    }
                    .controlSize(.small)
                }
            }
            if let errorMessage = launchAtLogin.errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(Color.macOSSystemOrange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .onAppear {
            launchAtLogin.refresh()
        }
        .onChange(of: scenePhase) {
            if scenePhase == .active {
                launchAtLogin.refresh()
            }
        }
    }
}

struct OnboardingDoneStep: View {
    let model: GlassEQAppModel

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: model.isRunning ? "checkmark.circle.fill" : "menubar.rectangle")
                .font(.system(size: 64))
                .foregroundStyle(model.isRunning ? Color.macOSSystemGreen : .secondary)
                .accessibilityHidden(true)
            OnboardingStep.done.heading(font: .largeTitle)
            onboardingNote(model.onboardingCompletionMessage, font: .title3)
            if model.needsMenuRecovery {
                onboardingNote(
                    model.retryPlayback == .muted
                        ? localized(
                            "Playback is muted. Open GlassEQ in the menu bar and choose Retry Audio Engine or Play Without EQ."
                        )
                        : localized("Open GlassEQ in the menu bar and choose Retry Audio Engine.")
                )
            }
            onboardingNote(localized("You can reopen this guide from the Output tab in Settings."), style: .tertiary)
        }
        .frame(maxWidth: .infinity)
    }
}

struct OnboardingStepIndicator: View {
    let step: OnboardingStep
    let steps: [OnboardingStep]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 6) {
            ForEach(steps, id: \.rawValue) { candidate in
                Capsule()
                    .fill(candidate == step ? Color.accentColor : Color.primary.opacity(0.15))
                    .frame(width: candidate == step ? 18 : 6, height: 6)
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: step)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(localized("Step \((steps.firstIndex(of: step) ?? 0) + 1) of \(steps.count)")))
    }
}

private struct OnboardingPermissionStep<State: Equatable, Promises: View, Status: View>: View {
    let step: OnboardingStep
    let symbol: String
    let state: State
    let explanation: String
    @ViewBuilder let promises: Promises
    @ViewBuilder let status: Status
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 18) {
            OnboardingStepIcon(systemName: symbol, tint: .accentColor)
            step.heading()
            onboardingNote(explanation, font: .body)
            VStack(alignment: .leading, spacing: 8) { promises }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.macOSControlBackground, in: .rect(cornerRadius: 12))
            status
                .frame(maxWidth: .infinity)
                .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: state)
        }
        .frame(maxWidth: .infinity)
    }
}

private extension OnboardingStep {
    @MainActor
    func heading(font: Font = .title) -> some View {
        Text(title)
            .font(font.weight(.bold))
            .accessibilityAddTraits(.isHeader)
    }
}

@MainActor
private func onboardingStatusLabel(_ text: String, systemImage: String, color: Color) -> some View {
    Label(text, systemImage: systemImage)
        .foregroundStyle(color)
        .font(.body.weight(.medium))
}

@MainActor
private func onboardingNote(_ text: String, font: Font = .callout, style: some ShapeStyle = .secondary) -> some View {
    Text(text)
        .font(font)
        .foregroundStyle(style)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
}

private struct OnboardingStepIcon: View {
    let systemName: String
    let tint: Color

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 30, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: 72, height: 72)
            .background(tint.opacity(0.12), in: .circle)
            .accessibilityHidden(true)
    }
}

private struct OnboardingPromiseRow: View {
    let systemName: String
    let text: String

    var body: some View {
        Label {
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: systemName)
                .foregroundStyle(Color.accentColor)
                .frame(width: 20)
        }
        .font(.callout)
    }
}

private struct OnboardingSummaryRow: View {
    let title: String
    let value: String

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .accessibilityElement(children: .combine)
    }
}
