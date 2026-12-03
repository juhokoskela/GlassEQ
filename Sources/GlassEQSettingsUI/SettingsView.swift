import GlassEQSettingsIPC
import SwiftUI

public struct SettingsView: View {
    @FocusState private var profileSearchFocused: Bool
    @State private var controller: SettingsController

    public init(model: GlassEQSettingsViewModel) {
        controller = SettingsController(model: model)
    }

    public var body: some View {
        @Bindable var controller = controller
        NavigationSplitView {
            ProfileSidebar(controller: controller, searchFocused: $profileSearchFocused)
                .sheet(
                    isPresented: $controller.isNewProfileSheetPresented, onDismiss: controller.newProfileSheetDidDismiss
                ) {
                    NewProfileSheet(
                        onCreate: { controller.perform(.createProfile($0)) },
                        onImport: controller.requestImportFromNewProfileSheet
                    )
                }
                .confirmationDialog(
                    controller.profilePendingDeletion.map { localized("Delete \"\($0.name)\"?") } ?? "",
                    isPresented: $controller.isDeletionConfirmationPresented,
                    titleVisibility: .visible,
                    presenting: controller.profilePendingDeletion
                ) { profile in
                    Button(localized("Delete"), role: .destructive) {
                        controller.perform(.deleteProfile(profile.id))
                    }
                } message: { _ in
                    Text(
                        localized("This also removes any output assignment that uses the profile. It can't be undone."))
                }
        } detail: {
            ProfileDetail(controller: controller)
        }
        .background {
            SettingsWindowFocusBridge()
        }
        .onKeyPress(keys: ["f", "F"], phases: .down) { event in
            guard event.modifiers.subtracting(.capsLock) == .command, !controller.isComparisonInProgress else {
                return .ignored
            }
            profileSearchFocused = true
            return .handled
        }
        .sheet(isPresented: $controller.isImportSheetPresented) {
            ProfileImportSheet(controller: controller)
        }
        .dismissalConfirmationDialog(localized("Discard unapplied changes?"), shouldPresent: controller.hasUnsavedDraft)
        {
            Button(localized("Discard Changes"), role: .destructive) {}
            Button(localized("Keep Editing"), role: .cancel) {}
        }
        .alert(
            localized("GlassEQ Settings"),
            isPresented: Binding(
                get: { controller.model.commandErrorMessage != nil },
                set: { if !$0 { controller.model.commandErrorMessage = nil } }
            )
        ) {
            Button(localized("OK")) {}
        } message: {
            Text(controller.model.commandErrorMessage ?? "")
        }
        .onChange(of: controller.model.profileSnapshotRevision) {
            controller.reconcileWithSnapshot()
        }
        .onAppear {
            if let requestedSection = SettingsWindowFocus.consumePendingSection() {
                controller.show(requestedSection)
            }
            controller.reconcileWithSnapshot()
            controller.startAnalyses()
            controller.updateMetricsPolling()
        }
        .onDisappear {
            controller.stopAnalyses()
            controller.cancelLibraryImport()
            controller.perform(.stopMetricsPolling)
        }
        .onChange(of: controller.analysisSampleRate) {
            controller.refreshAnalyses()
        }
        .onChange(of: controller.tab) {
            controller.updateMetricsPolling()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .glassEQBringSettingsToFront)
        ) { notification in
            if let requestedSection = notification.object as? SettingsSection {
                controller.show(requestedSection)
                _ = SettingsWindowFocus.consumePendingSection()
            }
        }
    }
}
