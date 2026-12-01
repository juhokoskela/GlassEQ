import AppKit
import CoreServices
import Darwin
import Foundation
import GlassEQSettingsIPC
import GlassEQSettingsUI
import SwiftUI

private func localized(_ value: String.LocalizationValue) -> String {
    String(localized: value, bundle: SettingsUIResources.bundle)
}

@main
struct GlassEQSettingsApp: App {
    @NSApplicationDelegateAdaptor(SettingsAppDelegate.self) private var appDelegate

    var body: some Scene {
        Window(localized("Configure GlassEQ"), id: "settings") {
            SettingsView(model: appDelegate.model)
                .frame(minWidth: 760, minHeight: 500)
        }
        .defaultSize(width: 1180, height: 720)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)
        // The helper has no About content of its own; GlassEQ opens its About window instead.
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button(localized("About GlassEQ")) {
                    let model = appDelegate.model
                    Task { @MainActor in
                        await model.perform(.showAbout)
                    }
                }
            }
        }
    }
}

@MainActor
final class SettingsAppDelegate: NSObject, NSApplicationDelegate {
    let model: GlassEQSettingsViewModel
    private let launchCoordinator: SettingsLaunchCoordinator

    override init() {
        let model = GlassEQSettingsViewModel()
        self.model = model
        launchCoordinator = SettingsLaunchCoordinator(model: model)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // GlassEQ spawns this helper by path, so Launch Services may not know its bundle. Without
        // registration the Dock and Cmd-Tab fall back to the executable name.
        LSRegisterURL(Bundle.main.bundleURL as CFURL, false)
        // Promote from the LSUIElement/agent launch state to a regular app so the Settings window
        // appears in the Cmd-Tab task switcher (and the Dock) while it's open. The helper
        // terminates when the window closes, so both go away with it.
        NSApplication.shared.setActivationPolicy(.regular)
        // Use the icon exactly as the system draws it for GlassEQ.app. Loading the icns directly
        // skips the standard icon margins, which made the Dock tile oversized.
        NSApplication.shared.applicationIconImage = NSWorkspace.shared.icon(forFile: Self.iconSourceBundleURL.path)
        NSApplication.shared.activate(ignoringOtherApps: true)
        launchCoordinator.finishLaunching(arguments: CommandLine.arguments)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    private static var iconSourceBundleURL: URL {
        let helperURL = Bundle.main.bundleURL
        let enclosing =
            helperURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return enclosing.pathExtension == "app" ? enclosing : helperURL
    }

    func applicationWillTerminate(_ notification: Notification) {
        launchCoordinator.disconnect()
    }
}

@MainActor
protocol SettingsPipeClientConnection: SettingsCommanding {
    func connect() async throws -> SettingsSnapshotDTO
    func acknowledgeReady() async throws
    func disconnect()
}

@MainActor
final class SettingsLaunchCoordinator {
    private let model: GlassEQSettingsViewModel
    private var client: (any SettingsPipeClientConnection)?
    private var connectedMainProcessIdentifier: pid_t?
    private var connectionTask: Task<Void, Never>?
    private let makeClient:
        @MainActor (SettingsLaunchInfo, GlassEQSettingsViewModel) throws -> any SettingsPipeClientConnection

    init(
        model: GlassEQSettingsViewModel,
        makeClient:
            @escaping @MainActor (SettingsLaunchInfo, GlassEQSettingsViewModel) throws ->
            any SettingsPipeClientConnection = {
                try SettingsPipeClient(launchInfo: $0, model: $1)
            }
    ) {
        self.model = model
        self.makeClient = makeClient
    }

    func finishLaunching(arguments: [String]) {
        guard let launchInfo = SettingsLaunchInfo(commandLineArguments: arguments) else {
            guard !model.isConnected else {
                return
            }
            model.commandErrorMessage = localized("Settings was not launched by GlassEQ.")
            return
        }
        guard launchInfo.mainProcessIdentifier != connectedMainProcessIdentifier else {
            return
        }
        connectionTask?.cancel()
        connectionTask = Task { @MainActor [weak self] in
            await self?.connect(launchInfo: launchInfo)
        }
    }

    func disconnect() {
        connectionTask?.cancel()
        connectionTask = nil
        client?.disconnect()
        client = nil
        connectedMainProcessIdentifier = nil
    }

    func waitForConnectionTask() async {
        await connectionTask?.value
    }

    private func connect(launchInfo: SettingsLaunchInfo) async {
        do {
            guard launchInfo.mainProcessIdentifier != connectedMainProcessIdentifier else {
                return
            }
            let client = try makeClient(launchInfo, model)
            let snapshot = try await client.connect()
            guard !Task.isCancelled else {
                client.disconnect()
                return
            }
            self.client = client
            connectedMainProcessIdentifier = launchInfo.mainProcessIdentifier
            model.attach(client: client, snapshot: snapshot)
            try await client.acknowledgeReady()
        } catch {
            guard !Task.isCancelled else {
                return
            }
            model.commandErrorMessage = error.localizedDescription
        }
    }
}

@MainActor
final class SettingsPipeClient: SettingsPipeClientConnection {
    private(set) var token: String?
    private let mainProcessIdentifier: pid_t
    private weak var model: GlassEQSettingsViewModel?
    private let input: FileHandle
    private let bootstrapTimeout: Duration
    private let requestTimeout: Duration
    private let pipeWritePump: SettingsPipeWritePump
    private var mainTerminationObserver: NSObjectProtocol?
    private struct Pending<Value: Sendable> {
        let continuation: CheckedContinuation<Value, any Error>
        let timeout: Task<Void, Never>?

        init(
            _ continuation: CheckedContinuation<Value, any Error>, timeout: Duration?,
            onTimeout: @escaping @MainActor @Sendable () -> Void
        ) {
            self.continuation = continuation
            self.timeout = timeout.map { duration in
                Task { @MainActor in
                    try? await Task.sleep(for: duration)
                    guard !Task.isCancelled else { return }
                    onTimeout()
                }
            }
        }

        func finish(_ result: Result<Value, any Error>) {
            timeout?.cancel()
            continuation.resume(with: result)
        }
    }

    private var requests: [String: Pending<SettingsCommandResponse>] = [:]
    private var pipeReadPump: SettingsPipeReadPump?
    private var disconnected = false
    private var bootstrap: Pending<String>?

    fileprivate init(
        launchInfo: SettingsLaunchInfo,
        model: GlassEQSettingsViewModel,
        bootstrapTimeout: Duration = .seconds(5),
        requestTimeout: Duration = .seconds(30)
    ) throws {
        self.mainProcessIdentifier = launchInfo.mainProcessIdentifier
        self.model = model
        self.input = FileHandle.standardInput
        self.bootstrapTimeout = bootstrapTimeout
        self.requestTimeout = requestTimeout
        self.pipeWritePump = SettingsPipeWritePump(
            label: "com.glasseq.settings.pipe-write",
            fileHandle: FileHandle.standardOutput
        )
        try SettingsHostValidator.validate(launchInfo: launchInfo)
        installObservers()
    }

    #if DEBUG
        init(
            testingToken: String,
            model: GlassEQSettingsViewModel,
            output: FileHandle,
            requestTimeout: Duration = .seconds(30)
        ) {
            self.token = testingToken
            self.mainProcessIdentifier = getpid()
            self.model = model
            self.input = .nullDevice
            self.bootstrapTimeout = .seconds(5)
            self.requestTimeout = requestTimeout
            self.pipeWritePump = SettingsPipeWritePump(
                label: "com.glasseq.settings.pipe-write.tests",
                fileHandle: output
            )
        }
    #endif

    func connect() async throws -> SettingsSnapshotDTO {
        token = try await waitForBootstrapToken()
        let response = try await send(kind: .connect, timeout: requestTimeout)
        guard let snapshot = response.snapshot else {
            throw SettingsCommandFailure(message: localized("GlassEQ returned an empty settings snapshot."))
        }
        return snapshot
    }

    func perform(_ command: SettingsCommand) async throws -> SettingsCommandResponse {
        let timeout = command.presentsFilePanel ? nil : requestTimeout
        return try await send(kind: .command, command: command, timeout: timeout)
    }

    func acknowledgeReady() async throws {
        _ = try await send(kind: .ready, timeout: requestTimeout)
    }

    func disconnect() {
        guard !disconnected else {
            return
        }
        disconnected = true
        if let token {
            pipeWritePump.enqueue(.request(sessionToken: token, id: UUID().uuidString, kind: .disconnect, command: nil))
        }
        failPending(SettingsCommandFailure(message: localized("Settings disconnected from GlassEQ.")))
        pipeReadPump?.invalidate(handle: input)
        pipeReadPump = nil
        Task {
            _ = await pipeWritePump.drainAndClose()
        }
        mainTerminationObserver.map(NSWorkspace.shared.notificationCenter.removeObserver)
        mainTerminationObserver = nil
    }

    private func installObservers() {
        pipeReadPump = SettingsPipeReadPump(label: "com.glasseq.settings.pipe-read", handle: input) {
            [weak self] result in
            switch result {
            case .success(let messages): self?.handlePipeMessages(messages)
            case .failure(let error): self?.failPipeSession(error)
            }
        } endOfFile: {
            NSApplication.shared.terminate(nil)
        }
        mainTerminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor in
                guard let self,
                    application?.processIdentifier == self.mainProcessIdentifier
                else {
                    return
                }
                NSApplication.shared.terminate(nil)
            }
        }
    }

    private func send(
        kind: SettingsPipeRequestKind,
        command: SettingsCommand? = nil,
        timeout: Duration?
    ) async throws -> SettingsCommandResponse {
        guard let token else {
            throw SettingsCommandFailure(message: localized("Settings IPC session was not initialized."))
        }
        try Task.checkCancellation()
        let requestID = UUID().uuidString
        let cancel: @MainActor @Sendable () -> Void = { [weak self] in
            self?.cancelPendingRequest(requestID, token: token, error: CancellationError())
        }
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                requests[requestID] = Pending(continuation, timeout: timeout) { [weak self] in
                    self?.cancelPendingRequest(
                        requestID, token: token,
                        error: SettingsCommandFailure(message: localized("Settings IPC request timed out.")))
                }
                let message = SettingsPipeMessage.request(
                    sessionToken: token, id: requestID, kind: kind, command: command)
                pipeWritePump.enqueue(message) { [weak self] result in
                    guard case .failure(let error) = result else {
                        return
                    }
                    Task { @MainActor in
                        self?.cancelPendingRequest(
                            requestID, token: nil,
                            error: SettingsCommandFailure(
                                message: localized("Settings IPC write failed: \(error.localizedDescription)")))
                    }
                }
                if Task.isCancelled { cancel() }
            }
        } onCancel: {
            Task { @MainActor in cancel() }
        }
        try Task.checkCancellation()
        return response
    }

    private func cancelPendingRequest(
        _ requestID: String,
        token: String?,
        error: any Error
    ) {
        guard let request = requests.removeValue(forKey: requestID) else {
            return
        }
        if let token, !disconnected, self.token == token {
            pipeWritePump.enqueue(
                .request(
                    sessionToken: token,
                    id: requestID,
                    kind: .cancel,
                    command: nil
                ))
        }
        request.finish(.failure(error))
    }

    func handlePipeMessages(_ messages: [SettingsPipeMessage]) {
        do {
            for message in messages {
                try handlePipeMessage(message)
            }
        } catch {
            failPipeSession(error)
        }
    }

    private func failPipeSession(_ error: any Error) {
        failPending(error)
        model?.commandErrorMessage = error.localizedDescription
        NSApplication.shared.terminate(nil)
    }

    private func handlePipeMessage(_ message: SettingsPipeMessage) throws {
        if case .bootstrap(let sessionToken) = message {
            acceptBootstrapToken(sessionToken)
            return
        }
        guard let token else {
            throw SettingsPipeError.sessionTokenMismatch
        }
        try message.validateSessionToken(token)

        switch message {
        case let .response(_, id, response, error):
            guard let request = requests.removeValue(forKey: id) else { return }
            if let error {
                request.finish(.failure(SettingsCommandFailure(message: error)))
            } else if let response {
                request.finish(.success(response))
            } else {
                request.finish(
                    .failure(SettingsCommandFailure(message: localized("GlassEQ returned an empty settings response.")))
                )
            }
        case let .event(_, event):
            handleEvent(event)
        case .bootstrap, .request:
            break
        }
    }

    private func handleEvent(_ event: SettingsEvent) {
        guard let model else {
            return
        }

        switch event {
        case .snapshotChanged(let snapshot):
            model.accept(snapshot: snapshot)
        case .runtimeStateChanged(let runtime, let draftProfile):
            model.accept(runtimeState: runtime, draftProfile: draftProfile)
        case .metricsChanged(let metrics):
            model.accept(metrics: metrics)
        case .commandFailed(let failure):
            model.commandErrorMessage = failure.message
        case .focusRequested:
            SettingsWindowFocus.request()
        case .sectionRequested(let section):
            SettingsWindowFocus.request(section: section)
        case .shutdown:
            NSApplication.shared.terminate(nil)
        }
    }

    private func failPending(_ error: any Error) {
        finishBootstrap(.failure(error))
        for request in requests.values {
            request.finish(.failure(error))
        }
        requests.removeAll()
    }

    private func waitForBootstrapToken() async throws -> String {
        if let token {
            return token
        }
        return try await withCheckedThrowingContinuation { continuation in
            bootstrap?.timeout?.cancel()
            bootstrap = Pending(continuation, timeout: bootstrapTimeout) { [weak self] in
                self?.finishBootstrap(
                    .failure(SettingsCommandFailure(message: localized("Settings IPC bootstrap timed out."))))
            }
        }
    }

    private func finishBootstrap(_ result: Result<String, any Error>) {
        bootstrap?.finish(result)
        bootstrap = nil
    }

    private func acceptBootstrapToken(_ sessionToken: String) {
        guard token == nil else {
            return
        }
        token = sessionToken
        finishBootstrap(.success(sessionToken))
    }
}

struct SettingsLaunchInfo {
    var mainProcessIdentifier: pid_t

    init?(commandLineArguments arguments: [String]) {
        guard let pidIndex = arguments.firstIndex(of: "--glasseq-main-pid"),
            arguments.indices.contains(pidIndex + 1),
            let mainPID = Int32(arguments[pidIndex + 1])
        else {
            return nil
        }
        self.mainProcessIdentifier = mainPID
    }
}

struct SettingsHostProcessSnapshot: Equatable, Sendable {
    var exists: Bool
    var bundleIdentifier: String?
    var parentProcessIdentifier: pid_t?
}

enum SettingsHostValidator {
    static let hostBundleIdentifier = SettingsBundleIdentity.host

    static func validate(
        launchInfo: SettingsLaunchInfo,
        resolve: (pid_t) -> SettingsHostProcessSnapshot = liveHostProcessSnapshot
    ) throws {
        let snapshot = resolve(launchInfo.mainProcessIdentifier)
        guard snapshot.exists else {
            throw SettingsCommandFailure(message: localized("GlassEQ is no longer running."))
        }
        if let parentProcessIdentifier = snapshot.parentProcessIdentifier,
            parentProcessIdentifier > 1,
            parentProcessIdentifier != launchInfo.mainProcessIdentifier
        {
            throw SettingsCommandFailure(
                message: localized("Settings was not launched by the current GlassEQ process."))
        }
        if let bundleIdentifier = snapshot.bundleIdentifier,
            !bundleIdentifier.isEmpty,
            bundleIdentifier != hostBundleIdentifier
        {
            throw SettingsCommandFailure(message: localized("Settings was launched by an unexpected host application."))
        }
    }

    private static func liveHostProcessSnapshot(for processIdentifier: pid_t) -> SettingsHostProcessSnapshot {
        let application = NSRunningApplication(processIdentifier: processIdentifier)
        let processExists = application != nil || Darwin.kill(processIdentifier, 0) == 0
        return SettingsHostProcessSnapshot(
            exists: processExists,
            bundleIdentifier: application?.bundleIdentifier,
            parentProcessIdentifier: Darwin.getppid()
        )
    }
}
