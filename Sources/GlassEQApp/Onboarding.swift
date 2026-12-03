import Foundation
import ServiceManagement
import SwiftUI

enum OnboardingState {
    private static let completedVersionKey = "onboarding.completedVersion"
    private static let currentVersion = 1

    static var isComplete: Bool {
        UserDefaults.standard.integer(forKey: completedVersionKey) >= currentVersion
    }

    static func markComplete() {
        UserDefaults.standard.set(currentVersion, forKey: completedVersionKey)
    }
}

@MainActor
@Observable
final class LaunchAtLoginModel {
    typealias StatusProvider = @MainActor () -> SMAppService.Status
    typealias ServiceAction = @MainActor () throws -> Void
    typealias SettingsAction = @MainActor () -> Void

    private(set) var errorMessage: String?
    private(set) var status: SMAppService.Status
    @ObservationIgnored private let statusProvider: StatusProvider
    @ObservationIgnored private let register: ServiceAction
    @ObservationIgnored private let unregister: ServiceAction
    @ObservationIgnored private let openLoginItemsSettings: SettingsAction

    init(
        status: @escaping StatusProvider = { SMAppService.mainApp.status },
        register: @escaping ServiceAction = { try SMAppService.mainApp.register() },
        unregister: @escaping ServiceAction = { try SMAppService.mainApp.unregister() },
        openLoginItemsSettings: @escaping SettingsAction = {
            SMAppService.openSystemSettingsLoginItems()
        }
    ) {
        self.statusProvider = status
        self.register = register
        self.unregister = unregister
        self.openLoginItemsSettings = openLoginItemsSettings
        self.status = status()
    }

    var isEnabled: Bool {
        get {
            status == .enabled || status == .requiresApproval
        }
        set {
            guard newValue != isEnabled else {
                return
            }
            do {
                if newValue {
                    try register()
                } else {
                    try unregister()
                }
                errorMessage = nil
            } catch {
                errorMessage = localized("macOS did not accept the change: \(error.localizedDescription)")
            }
            refresh()
        }
    }

    var requiresApproval: Bool {
        status == .requiresApproval
    }

    func refresh() {
        status = statusProvider()
    }

    func openApprovalSettings() {
        openLoginItemsSettings()
    }
}

enum OnboardingStep: Int, CaseIterable {
    case welcome
    case license
    case audioCapture
    case preferences
    case done

    /// Source builds have no licensing, so they skip the activation step. Everything else keeps
    /// its order.
    static func sequence(includingLicense: Bool) -> [OnboardingStep] {
        allCases.filter { includingLicense || $0 != .license }
    }

    var title: String {
        switch self {
        case .welcome:
            localized("Welcome to GlassEQ")
        case .license:
            localized("Activate GlassEQ")
        case .audioCapture:
            localized("Let GlassEQ hear what you hear")
        case .preferences:
            localized("A couple of choices")
        case .done:
            localized("Finish setup")
        }
    }

    func previous(in steps: [OnboardingStep]) -> OnboardingStep {
        guard let index = steps.firstIndex(of: self), index > 0 else {
            return self
        }
        return steps[index - 1]
    }

    func next(in steps: [OnboardingStep]) -> OnboardingStep {
        guard let index = steps.firstIndex(of: self), index < steps.count - 1 else {
            return self
        }
        return steps[index + 1]
    }
}

enum OnboardingAudioCaptureState: Equatable {
    case idle
    case pending
    case running(outputName: String)
    case permissionDenied(settingsError: String?)
    case failed(message: String)
    case incompatibleProfile(message: String)
    case bypassed

    var isFailure: Bool {
        switch self {
        case .permissionDenied, .failed, .incompatibleProfile: true
        default: false
        }
    }
}

struct OnboardingView: View {
    let model: GlassEQAppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var step = OnboardingStep.welcome
    @State private var isAdvancing = true

    static let width: CGFloat = 560
    static let stepHeight: CGFloat = 440

    private var steps: [OnboardingStep] {
        OnboardingStep.sequence(includingLicense: model.onboardingLicenseState != nil)
    }

    private var audioCaptureState: OnboardingAudioCaptureState {
        let state = model.onboardingAudioCaptureState
        return model.isGloballyBypassed && state == .idle ? .bypassed : state
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                ScrollView {
                    content(for: step)
                        .padding(36)
                        .frame(width: Self.width, alignment: .top)
                }
                .id(step)
                .transition(.push(from: isAdvancing ? .trailing : .leading))
            }
            .frame(height: Self.stepHeight, alignment: .top)
            .clipped()

            footer
        }
        .frame(width: Self.width)
        .background(Color.macOSWindowBackground)
    }

    private var footer: some View {
        VStack(spacing: 14) {
            OnboardingStepIndicator(step: step, steps: steps)
            HStack {
                if step != .welcome {
                    Button(localized("Back")) { move(to: step.previous(in: steps)) }
                }
                Spacer()
                if canSkipStep {
                    Button(localized("Skip for Now")) { move(to: step.next(in: steps)) }
                } else {
                    Button(step == .done ? localized("Finish") : localized("Continue")) {
                        if step == .done { dismiss() } else { move(to: step.next(in: steps)) }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .controlSize(.large)
        }
        .padding(20)
    }

    private var canSkipStep: Bool {
        switch step {
        case .license: model.onboardingLicenseState?.isSettled == false
        case .audioCapture:
            model.onboardingCaptureLicenseMessage == nil && (audioCaptureState == .idle || audioCaptureState.isFailure)
        default: false
        }
    }

    private func move(to next: OnboardingStep) {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) {
            isAdvancing = next.rawValue > step.rawValue
            step = next
        }
    }

    @ViewBuilder
    private func content(for candidate: OnboardingStep) -> some View {
        switch candidate {
        case .welcome:
            OnboardingWelcomeStep()
        case .license:
            if let state = model.onboardingLicenseState {
                OnboardingLicenseStep(
                    state: state,
                    activate: { model.activateLicense(key: $0) },
                    removeStoredLicense: { model.removeStoredLicense() }
                )
            }
        case .audioCapture:
            OnboardingAudioCaptureStep(
                state: audioCaptureState,
                licenseMessage: model.onboardingCaptureLicenseMessage,
                requestAudio: { model.startAudioForOnboarding() },
                openPrivacySettings: { model.openPrivacySettingsForOnboarding() }
            )
        case .preferences:
            OnboardingPreferencesStep(
                outputName: model.currentOutputName,
                profileName: model.activeProfileName,
                openSettings: { model.openSettings() }
            )
        case .done:
            OnboardingDoneStep(model: model)
        }
    }
}
