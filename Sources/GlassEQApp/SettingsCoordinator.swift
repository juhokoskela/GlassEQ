import AppKit
import Darwin
import Foundation
import GlassEQCore
import GlassEQSettingsIPC
import GlassEQSettingsUI
import Security
import Synchronization
import os

enum SettingsOpenDisposition: Equatable {
    case helper
    case inProcessFallback(reason: String)
    case activeInProcessFallback
}

private let settingsLogger = Logger(subsystem: "com.glasseq.app", category: "Settings")

struct SettingsHelperLaunch {
    var process: Process
    var input: Pipe
    var output: Pipe
    var error: Pipe
}

protocol SettingsHelperLaunching {
    func launch(
        executableURL: URL,
        arguments: [String],
        terminationHandler: @escaping @Sendable (Process) -> Void
    ) throws -> SettingsHelperLaunch
}

struct ProcessSettingsHelperLauncher: SettingsHelperLaunching {
    func launch(
        executableURL: URL,
        arguments: [String],
        terminationHandler: @escaping @Sendable (Process) -> Void
    ) throws -> SettingsHelperLaunch {
        let process = Process()
        let helperInput = Pipe()
        let helperOutput = Pipe()
        let helperError = Pipe()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = helperInput.fileHandleForReading
        process.standardOutput = helperOutput.fileHandleForWriting
        process.standardError = helperError.fileHandleForWriting
        process.terminationHandler = terminationHandler
        try process.run()
        // Close the parent's copies of the child-side endpoints so child exit unblocks writes via EPIPE.
        try? helperInput.fileHandleForReading.close()
        try? helperOutput.fileHandleForWriting.close()
        try? helperError.fileHandleForWriting.close()
        return SettingsHelperLaunch(
            process: process,
            input: helperInput,
            output: helperOutput,
            error: helperError
        )
    }
}

struct SettingsHelperLaunchValidator: Sendable {
    var validatedExecutableURL: @Sendable (URL) throws -> URL
    var validateRunningProcess: @Sendable (pid_t, URL) throws -> Void

    static let live = Self(
        validatedExecutableURL: { try SettingsHelperVerifier.validatedExecutableURL(for: $0) },
        validateRunningProcess: {
            try SettingsHelperVerifier.validateRunningProcess(processIdentifier: $0, expectedHelperURL: $1)
        }
    )
}

@MainActor
final class SettingsCoordinator {
    private struct ActiveCommand {
        var token: UUID
        var isFileImportPicker: Bool
        var task: Task<Void, Never>
    }

    private weak var model: GlassEQAppModel?
    private let helperLauncher: any SettingsHelperLaunching
    private let helperValidator: SettingsHelperLaunchValidator
    private let settingsHelperURLProvider: () throws -> URL
    private let fileImportPicker: @MainActor (SettingsFileImportMode) async throws -> SettingsFileImportSelectionDTO?
    private var launchToken: String?
    private struct Helper {
        let process: Process
        let application: NSRunningApplication?
        let reader: FileHandle
        let errorReader: FileHandle
        let readPump: SettingsPipeReadPump
        let writer: SettingsPipeWritePump

        func closeReaders() {
            readPump.invalidate(handle: reader)
            errorReader.readabilityHandler = nil
            try? reader.close()
            try? errorReader.close()
        }
    }

    private var helper: Helper?
    private enum ConnectionPhase {
        case waitingForReady, acknowledgingReady, ready
    }

    private var connectionPhase = ConnectionPhase.waitingForReady
    private var pendingSection: SettingsSection?
    private var lastSentSnapshot: SettingsSnapshot?
    private var commandTasks: [String: ActiveCommand] = [:]

    init(
        model: GlassEQAppModel,
        helperLauncher: any SettingsHelperLaunching = ProcessSettingsHelperLauncher(),
        helperValidator: SettingsHelperLaunchValidator = .live,
        settingsHelperURLProvider: (() throws -> URL)? = nil,
        fileImportPicker:
            @escaping @MainActor (SettingsFileImportMode) async throws -> SettingsFileImportSelectionDTO? = { mode in
                try await SettingsFileImportPicker.choose(mode: mode)
            }
    ) {
        self.model = model
        self.helperLauncher = helperLauncher
        self.helperValidator = helperValidator
        self.settingsHelperURLProvider = settingsHelperURLProvider ?? { try Self.defaultSettingsHelperURL() }
        self.fileImportPicker = fileImportPicker
    }

    @discardableResult
    func openSettings(section: SettingsSection? = nil) -> SettingsOpenDisposition {
        if let helper, helper.process.isRunning {
            if connectionPhase == .ready {
                send(section.map(SettingsEvent.sectionRequested) ?? .focusRequested)
            } else {
                pendingSection = section
            }
            focusSettings()
            return .helper
        }

        if helper != nil {
            cleanupSession(terminateHelper: false)
        }
        do {
            let token = try Self.makeSessionToken()
            pendingSection = section
            try launchHelper(token: token)
            return .helper
        } catch {
            let reason = error.localizedDescription
            settingsLogger.error(
                "Settings helper failed to launch; using in-process fallback: \(reason, privacy: .public)")
            cleanupSession(terminateHelper: true)
            return .inProcessFallback(reason: reason)
        }
    }

    @discardableResult
    func shutdown() -> Task<Void, Never>? {
        send(.shutdown)
        return cleanupSession(terminateHelper: true)
    }

    func shutdownAndWait() async {
        await shutdown()?.value
    }

    func cancelPendingFileImportPickers() async {
        let commands = commandTasks.filter(\.value.isFileImportPicker)
        for (requestID, command) in commands {
            commandTasks[requestID] = nil
            command.task.cancel()
            sendError("GlassEQ is shutting down.", requestID: requestID)
        }
        for command in commands.values {
            await command.task.value
        }
    }

    func metricsDidChange() {
        guard connectionPhase != .waitingForReady,
            let model
        else {
            return
        }
        let metrics = model.settingsMetricsSnapshot()
        guard lastSentSnapshot?.metrics != metrics else {
            return
        }
        lastSentSnapshot?.metrics = metrics
        send(.metricsChanged(metrics))
    }

    private static func makeSessionToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw SettingsCommandFailure(message: localized("Secure random token generation failed: \(status)"))
        }
        return Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func launchHelper(token: String) throws {
        let helperURL = try settingsHelperURLProvider()
        let executableURL = try helperValidator.validatedExecutableURL(helperURL)
        let launch = try helperLauncher.launch(
            executableURL: executableURL,
            arguments: [
                "--glasseq-main-pid", String(ProcessInfo.processInfo.processIdentifier),
            ],
            terminationHandler: { [weak self] process in
                Task { @MainActor in
                    self?.handleHelperTermination(process)
                }
            }
        )
        let process = launch.process
        let reader = launch.output.fileHandleForReading
        let errorReader = launch.error.fileHandleForReading
        let writerHandle = launch.input.fileHandleForWriting
        do {
            try helperValidator.validateRunningProcess(process.processIdentifier, helperURL)
        } catch {
            try? reader.close()
            try? errorReader.close()
            try? writerHandle.close()
            Task { await Self.terminateHelper(process) }
            throw error
        }
        let writer = SettingsPipeWritePump(
            label: "com.glasseq.settings-coordinator.pipe-write", fileHandle: writerHandle)
        launchToken = token
        let readPump = makeReadPump(reader, sessionToken: token)
        errorReader.readabilityHandler = { _ = $0.availableData }
        helper = Helper(
            process: process, application: NSRunningApplication(processIdentifier: process.processIdentifier),
            reader: reader, errorReader: errorReader, readPump: readPump, writer: writer
        )
        writePipeMessage(.bootstrap(sessionToken: token))
        focusSettings()
    }

    private static func defaultSettingsHelperURL() throws -> URL {
        let bundleURL = Bundle.main.bundleURL
        let helperURL: URL
        if bundleURL.pathExtension == "app" {
            helperURL =
                bundleURL
                .appendingPathComponent("Contents", isDirectory: true)
                .appendingPathComponent("Helpers", isDirectory: true)
                .appendingPathComponent("GlassEQSettings.app", isDirectory: true)
        } else {
            helperURL =
                bundleURL
                .deletingLastPathComponent()
                .appendingPathComponent("GlassEQSettings.app", isDirectory: true)
        }
        guard FileManager.default.fileExists(atPath: helperURL.path) else {
            throw SettingsCommandFailure(message: "GlassEQSettings.app was not found in the app bundle.")
        }
        return helperURL
    }

    var hasActiveSessionResourcesForTesting: Bool {
        helper != nil || launchToken != nil
    }

    var isHelperReadyForTesting: Bool {
        connectionPhase == .ready
    }

    private func focusSettings() {
        helper?.application?.activate(options: [.activateAllWindows])
    }

    private func send(_ event: SettingsEvent) {
        guard connectionPhase != .waitingForReady else {
            return
        }
        guard let launchToken else {
            return
        }
        writePipeMessage(.event(sessionToken: launchToken, event: event))
    }

    private func makeReadPump(_ readHandle: FileHandle, sessionToken: String) -> SettingsPipeReadPump {
        SettingsPipeReadPump(label: "com.glasseq.settings-coordinator.pipe-read", handle: readHandle) {
            [weak self] result in
            do {
                for message in try result.get() {
                    try self?.handlePipeMessage(message)
                }
            } catch {
                self?.failPipeSession(error)
            }
        } endOfFile: { [weak self] in
            self?.handlePipeEndOfFile(sessionToken: sessionToken)
        }
    }

    private func handleHelperTermination(_ process: Process) {
        guard helper?.process === process else {
            return
        }
        handleHelperExitBeforeConnectionIfNeeded()
    }

    private func handlePipeEndOfFile(sessionToken: String) {
        guard launchToken == sessionToken else {
            return
        }
        handleHelperExitBeforeConnectionIfNeeded()
    }

    private func handleHelperExitBeforeConnectionIfNeeded() {
        let shouldUseFallback = connectionPhase != .ready
        let section = pendingSection
        cleanupSession(terminateHelper: false)
        guard shouldUseFallback else {
            return
        }
        model?.requestInProcessSettingsPresentation(
            statusMessage: localized("Settings helper exited before connecting. Opened Settings in GlassEQ instead."),
            section: section
        )
    }

    private func handlePipeMessage(_ message: SettingsPipeMessage) throws {
        guard let launchToken else {
            throw SettingsPipeError.sessionTokenMismatch
        }
        try message.validateSessionToken(launchToken)

        switch message {
        case .bootstrap:
            break
        case let .request(_, id, .connect, _):
            handleConnect(requestID: id)
        case let .request(_, id, .ready, _):
            handleReady(requestID: id)
        case let .request(_, id, .command, command):
            guard let command else {
                sendError("Settings IPC command payload was missing.", requestID: id)
                return
            }
            handleCommand(command, requestID: id)
        case let .request(_, id, .cancel, _):
            commandTasks[id]?.task.cancel()
        case .request(_, _, .disconnect, _):
            cleanupSession(terminateHelper: false)
        case .response, .event:
            break
        }
    }

    private func handleConnect(requestID: String) {
        guard let model else {
            sendError("GlassEQ is shutting down.", requestID: requestID)
            return
        }
        let snapshot = model.settingsSnapshot()
        lastSentSnapshot = snapshot
        sendResponse(SettingsCommandResponse(snapshot: snapshot), requestID: requestID)
    }

    private func handleReady(requestID: String) {
        guard connectionPhase == .waitingForReady else {
            return
        }
        connectionPhase = .acknowledgingReady
        sendResponse(SettingsCommandResponse(), requestID: requestID) { [weak self] in
            guard let self, connectionPhase == .acknowledgingReady else {
                return
            }
            connectionPhase = .ready
            send(pendingSection.map(SettingsEvent.sectionRequested) ?? .focusRequested)
            pendingSection = nil
        }
        // The writer preserves enqueue order. Catch up before another command can enqueue its reply.
        modelDidChange()
    }

    private func handleCommand(_ command: SettingsCommand, requestID: String) {
        guard commandTasks[requestID] == nil else {
            sendError("Settings IPC request identifier was reused.", requestID: requestID)
            return
        }
        guard let commandSessionToken = launchToken else {
            return
        }
        let commandToken = UUID()
        let isFileImportPicker = command.presentsFilePanel
        let task = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, launchToken == commandSessionToken else {
                return
            }
            defer {
                if commandTasks[requestID]?.token == commandToken {
                    commandTasks[requestID] = nil
                }
            }
            do {
                guard let model else { throw SettingsCommandFailure(message: "GlassEQ is shutting down.") }
                let response = try await model.performSettingsCommand(command, picker: fileImportPicker)
                try Task.checkCancellation()
                guard launchToken == commandSessionToken else { return }
                sendResponse(response, requestID: requestID)
            } catch {
                guard !Task.isCancelled,
                    !(error is CancellationError)
                else {
                    return
                }
                sendError(error.localizedDescription, requestID: requestID)
            }
        }
        commandTasks[requestID] = ActiveCommand(
            token: commandToken,
            isFileImportPicker: isFileImportPicker,
            task: task
        )
    }

    func modelDidChange() {
        guard connectionPhase != .waitingForReady, let model else { return }
        let snapshot = model.settingsSnapshot()
        let previous = lastSentSnapshot
        lastSentSnapshot = snapshot
        guard let previous, previous.profiles == snapshot.profiles else {
            send(.snapshotChanged(snapshot))
            return
        }
        let changedDraft = previous.draftProfile == snapshot.draftProfile ? nil : snapshot.draftProfile
        if previous.runtime != snapshot.runtime || changedDraft != nil {
            send(.runtimeStateChanged(snapshot.runtime, draftProfile: changedDraft))
        }
        if previous.metrics != snapshot.metrics {
            send(.metricsChanged(snapshot.metrics))
        }
    }

    private func sendResponse(
        _ response: SettingsCommandResponse,
        requestID: String,
        onSuccess: (@MainActor @Sendable () -> Void)? = nil
    ) {
        guard let launchToken else {
            return
        }
        writePipeMessage(
            .response(sessionToken: launchToken, id: requestID, response: response, error: nil),
            onSuccess: onSuccess
        )
    }

    private func sendError(_ message: String, requestID: String) {
        guard let launchToken else {
            return
        }
        writePipeMessage(.response(sessionToken: launchToken, id: requestID, response: nil, error: message))
    }

    private func writePipeMessage(
        _ message: SettingsPipeMessage,
        onSuccess: (@MainActor @Sendable () -> Void)? = nil
    ) {
        guard let pipeWritePump = helper?.writer else {
            failPipeSession(SettingsCommandFailure(message: localized("Settings IPC pipe is not connected.")))
            return
        }
        let expectedToken = message.sessionToken
        pipeWritePump.enqueue(message) { [weak self] result in
            Task { @MainActor in
                guard let self,
                    self.launchToken == expectedToken,
                    self.helper?.writer === pipeWritePump
                else {
                    return
                }
                switch result {
                case .success:
                    onSuccess?()
                case .failure(let error):
                    self.failPipeSession(
                        SettingsCommandFailure(
                            message: localized("Settings IPC write failed: \(error.localizedDescription)")
                        ))
                }
            }
        }
    }

    private func failPipeSession(_ error: Error) {
        let shouldUseFallback = launchToken != nil && connectionPhase != .ready
        let section = pendingSection
        cleanupSession(terminateHelper: true)
        if shouldUseFallback {
            model?.requestInProcessSettingsPresentation(
                statusMessage: localized(
                    "Settings IPC failed before connecting: \(error.localizedDescription). Opened Settings in GlassEQ instead."
                ),
                section: section
            )
        } else {
            model?.statusMessage = localized("Settings IPC failed: \(error.localizedDescription)")
            model?.notifyModelDidChange()
        }
    }

    @discardableResult
    private func cleanupSession(terminateHelper: Bool) -> Task<Void, Never>? {
        let hadConnectedSession = connectionPhase != .waitingForReady || lastSentSnapshot != nil
        let processToTerminate = terminateHelper ? helper?.process : nil
        let writePumpToDrain = helper?.writer
        let commandTasksToCancel = commandTasks.values.map(\.task)
        commandTasks.removeAll()
        commandTasksToCancel.forEach { $0.cancel() }
        helper?.closeReaders()
        helper = nil
        launchToken = nil
        pendingSection = nil
        lastSentSnapshot = nil
        connectionPhase = .waitingForReady
        if hadConnectedSession {
            model?.cancelLibraryImport()
            model?.stopMetricsPolling()
            model?.stopProgrammeComparison()
        }
        if writePumpToDrain != nil || processToTerminate != nil || !commandTasksToCancel.isEmpty {
            return Task {
                for task in commandTasksToCancel {
                    await task.value
                }
                let drainTask = writePumpToDrain.map { pump in
                    Task { _ = await pump.drainAndClose() }
                }
                if let drainTask {
                    await Self.waitBounded(drainTask, timeout: .milliseconds(250))
                }
                if let processToTerminate {
                    await Self.terminateHelper(processToTerminate)
                }
                if let drainTask {
                    await Self.waitBounded(drainTask, timeout: .milliseconds(250))
                }
            }
        }
        return nil
    }

    private nonisolated static func waitBounded(_ task: Task<Void, Never>, timeout: Duration) async {
        await withCheckedContinuation { continuation in
            let resumed = Mutex(false)
            let finish: @Sendable () -> Void = {
                if resumed.withLock({
                    guard !$0 else { return false }
                    $0 = true
                    return true
                }) {
                    continuation.resume()
                }
            }
            let timer = Task {
                try? await Task.sleep(for: timeout)
                finish()
            }
            Task {
                await task.value
                timer.cancel()
                finish()
            }
        }
    }

    private nonisolated static func terminateHelper(_ process: Process) async {
        await Task.detached(priority: .utility) {
            func exited(within duration: Duration) async -> Bool {
                let deadline = ContinuousClock.now + duration
                while process.isRunning, ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                return !process.isRunning
            }
            guard !(await exited(within: .seconds(1))) else { return }
            process.terminate()
            guard !(await exited(within: .milliseconds(500))) else { return }
            Darwin.kill(process.processIdentifier, SIGKILL)
        }.value
    }

}

struct SettingsCodeSignatureInfo: Equatable, Sendable {
    var signingIdentifier: String?
    var teamIdentifier: String?
}

protocol SettingsCodeSigningValidating {
    func signatureInfo(for url: URL) throws -> SettingsCodeSignatureInfo
    func signatureInfo(forProcessIdentifier processIdentifier: pid_t) throws -> SettingsCodeSignatureInfo
}

enum SettingsHelperVerifier {
    static let hostBundleIdentifier = SettingsBundleIdentity.host
    static let helperBundleIdentifier = SettingsBundleIdentity.helper

    static func validatedExecutableURL(
        for helperURL: URL,
        hostBundleURL: URL = Bundle.main.bundleURL,
        fileManager: FileManager = .default,
        codeSigningValidator: any SettingsCodeSigningValidating = SecuritySettingsCodeSigningValidator()
    ) throws -> URL {
        let standardizedHelperURL = helperURL.resolvingSymlinksInPath().standardizedFileURL
        let standardizedHostURL = hostBundleURL.resolvingSymlinksInPath().standardizedFileURL

        guard fileManager.fileExists(atPath: standardizedHelperURL.path) else {
            throw SettingsCommandFailure(message: localized("GlassEQSettings.app was not found in the app bundle."))
        }
        if standardizedHostURL.pathExtension == "app" {
            let helpersURL =
                standardizedHostURL
                .appendingPathComponent("Contents", isDirectory: true)
                .appendingPathComponent("Helpers", isDirectory: true)
                .resolvingSymlinksInPath()
                .standardizedFileURL
            guard standardizedHelperURL.path.hasPrefix(helpersURL.path + "/") else {
                throw SettingsCommandFailure(
                    message: localized("GlassEQSettings.app is not contained in the GlassEQ app bundle."))
            }
        }

        let executableURL = try validatedHelperExecutableURL(
            at: standardizedHelperURL,
            fileManager: fileManager,
            invalidBundleMessage: localized("GlassEQSettings.app has an unexpected bundle identifier.")
        )

        try validateSignatures(
            [codeSigningValidator.signatureInfo(for: standardizedHelperURL)], hostURL: standardizedHostURL,
            validator: codeSigningValidator)
        return executableURL
    }

    static func validateRunningProcess(
        processIdentifier: pid_t,
        expectedHelperURL: URL,
        hostBundleURL: URL = Bundle.main.bundleURL,
        fileManager: FileManager = .default,
        runningBundleURL: (pid_t) -> URL? = { NSRunningApplication(processIdentifier: $0)?.bundleURL },
        processExecutableURL: (pid_t) -> URL? = runningExecutableURL(processIdentifier:),
        codeSigningValidator: any SettingsCodeSigningValidating = SecuritySettingsCodeSigningValidator()
    ) throws {
        let standardizedExpectedHelperURL = expectedHelperURL.resolvingSymlinksInPath().standardizedFileURL
        let standardizedHostURL = hostBundleURL.resolvingSymlinksInPath().standardizedFileURL
        let resolvedBundleURL = runningBundleURL(processIdentifier)?.resolvingSymlinksInPath().standardizedFileURL
        let bundleURL = resolvedBundleURL ?? standardizedExpectedHelperURL

        if let resolvedBundleURL,
            !isSameFile(resolvedBundleURL, standardizedExpectedHelperURL)
        {
            throw SettingsCommandFailure(
                message: localized("GlassEQSettings.app resolved to an unexpected location after launch."))
        }

        let expectedExecutableURL = try validatedHelperExecutableURL(
            at: bundleURL,
            fileManager: fileManager,
            invalidBundleMessage: localized("GlassEQSettings.app could not be resolved after launch.")
        )
        guard let actualExecutableURL = processExecutableURL(processIdentifier)?.standardizedFileURL,
            isSameFile(actualExecutableURL, expectedExecutableURL)
        else {
            throw SettingsCommandFailure(
                message: localized("GlassEQSettings executable could not be resolved after launch."))
        }

        try validateSignatures(
            [
                codeSigningValidator.signatureInfo(for: bundleURL),
                codeSigningValidator.signatureInfo(forProcessIdentifier: processIdentifier),
            ], hostURL: standardizedHostURL, validator: codeSigningValidator)
    }

    private static func validatedHelperExecutableURL(
        at helperURL: URL,
        fileManager: FileManager,
        invalidBundleMessage: String
    ) throws -> URL {
        let standardizedHelperURL = helperURL.resolvingSymlinksInPath().standardizedFileURL
        guard fileManager.fileExists(atPath: standardizedHelperURL.path),
            let helperBundle = Bundle(url: standardizedHelperURL),
            helperBundle.bundleIdentifier == helperBundleIdentifier
        else {
            throw SettingsCommandFailure(message: invalidBundleMessage)
        }
        let executableName =
            helperBundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String ?? "GlassEQSettings"
        let executableURL =
            standardizedHelperURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("MacOS", isDirectory: true)
            .appendingPathComponent(executableName, isDirectory: false)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        guard executableURL.path.hasPrefix(standardizedHelperURL.path + "/"),
            fileManager.fileExists(atPath: executableURL.path)
        else {
            throw SettingsCommandFailure(
                message: localized("GlassEQSettings executable was not found in the app bundle."))
        }
        return executableURL
    }

    private static func validateSignatures(
        _ signatures: [SettingsCodeSignatureInfo], hostURL: URL, validator: any SettingsCodeSigningValidating
    ) throws {
        for signature in signatures {
            guard signature.signingIdentifier == helperBundleIdentifier else {
                throw SettingsCommandFailure(
                    message: localized("GlassEQSettings.app has an unexpected code-signing identifier."))
            }
        }
        let host =
            hostURL.pathExtension == "app"
            ? try validator.signatureInfo(for: hostURL) : try? validator.signatureInfo(for: hostURL)
        if let team = host?.teamIdentifier, !team.isEmpty, signatures.contains(where: { $0.teamIdentifier != team }) {
            throw SettingsCommandFailure(
                message: localized("GlassEQSettings.app was not signed by the same team as GlassEQ."))
        }
    }

    private static func isSameFile(_ first: URL, _ second: URL) -> Bool {
        var firstInfo = stat()
        var secondInfo = stat()
        guard stat(first.path, &firstInfo) == 0,
            stat(second.path, &secondInfo) == 0
        else {
            return false
        }
        return firstInfo.st_dev == secondInfo.st_dev && firstInfo.st_ino == secondInfo.st_ino
    }

    private static func runningExecutableURL(processIdentifier: pid_t) -> URL? {
        var pathBuffer = [CChar](repeating: 0, count: 4_096)
        let length = proc_pidpath(processIdentifier, &pathBuffer, UInt32(pathBuffer.count))
        guard length > 0 else {
            return nil
        }
        return executableURL(pathBytes: pathBuffer.prefix(Int(length)))
    }

    static func executableURL(pathBytes: some Sequence<CChar>) -> URL? {
        guard let path = String(validating: pathBytes.lazy.prefix { $0 != 0 }, as: UTF8.self) else {
            return nil
        }
        return URL(filePath: path, directoryHint: .notDirectory).standardizedFileURL
    }
}

struct SecuritySettingsCodeSigningValidator: SettingsCodeSigningValidating {
    func signatureInfo(for url: URL) throws -> SettingsCodeSignatureInfo {
        let label = url.lastPathComponent
        var staticCode: SecStaticCode?
        let validatedStaticCode = try unwrap(
            SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &staticCode), staticCode,
            error: { localized("Code signing validation failed for \(label): \($0)") }
        )
        try check(
            SecStaticCodeCheckValidity(
                validatedStaticCode, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), nil),
            error: { localized("Code signing validation failed for \(label): \($0)") }
        )
        return try signatureInfo(from: validatedStaticCode, label: label)
    }

    func signatureInfo(forProcessIdentifier processIdentifier: pid_t) throws -> SettingsCodeSignatureInfo {
        var code: SecCode?
        let attributes = [kSecGuestAttributePid as String: processIdentifier] as CFDictionary
        let guestCode = try unwrap(
            SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(), &code), code,
            error: { localized("Code signing validation failed for process \(processIdentifier): \($0)") }
        )
        try check(
            SecCodeCheckValidity(guestCode, SecCSFlags(rawValue: kSecCSStrictValidate), nil),
            error: { localized("Code signing validation failed for process \(processIdentifier): \($0)") }
        )
        var staticCode: SecStaticCode?
        let validatedStaticCode = try unwrap(
            SecCodeCopyStaticCode(guestCode, SecCSFlags(), &staticCode), staticCode,
            error: { localized("Code signing information was unavailable for process \(processIdentifier): \($0)") }
        )
        return try signatureInfo(from: validatedStaticCode, label: "process \(processIdentifier)")
    }

    private func signatureInfo(from code: SecStaticCode, label: String) throws -> SettingsCodeSignatureInfo {
        var info: CFDictionary?
        let dictionary = try unwrap(
            SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info),
            info as? [String: Any],
            error: { _ in localized("Code signing information was unavailable for \(label).") }
        )
        return SettingsCodeSignatureInfo(
            signingIdentifier: dictionary[kSecCodeInfoIdentifier as String] as? String,
            teamIdentifier: dictionary[kSecCodeInfoTeamIdentifier as String] as? String
        )
    }

    private func check(_ status: OSStatus, error: (OSStatus) -> String) throws {
        guard status == errSecSuccess else {
            throw SettingsCommandFailure(message: error(status))
        }
    }

    private func unwrap<T>(_ status: OSStatus, _ value: T?, error: (OSStatus) -> String) throws -> T {
        guard status == errSecSuccess, let value else {
            throw SettingsCommandFailure(message: error(status))
        }
        return value
    }
}

extension GlassEQAppModel {
    @discardableResult
    func openSettings(section: SettingsSection? = nil) -> SettingsOpenDisposition {
        guard !inProcessSettingsIsPresented,
            !inProcessSettingsPresentationIsPending
        else {
            requestInProcessSettingsPresentation(section: section)
            return .activeInProcessFallback
        }
        let disposition = settingsCoordinator.openSettings(section: section)
        if case .inProcessFallback(let reason) = disposition {
            requestInProcessSettingsPresentation(
                statusMessage: localized("Settings helper unavailable: \(reason). Opened Settings in GlassEQ instead."),
                section: section
            )
        }
        return disposition
    }

    func requestInProcessSettingsPresentation(statusMessage: String? = nil, section: SettingsSection? = nil) {
        if let section {
            SettingsWindowFocus.request(section: section)
        }
        if let statusMessage {
            self.statusMessage = statusMessage
            notifyModelDidChange()
        }
        inProcessSettingsPresentationIsPending = true
        inProcessSettingsPresentationGeneration &+= 1
    }

    func inProcessSettingsDidAppear() {
        inProcessSettingsPresentationIsPending = false
        inProcessSettingsIsPresented = true
        guard fallbackEditor == nil else { return }
        let editor = GlassEQSettingsViewModel()
        editor.attach(client: InProcessSettingsClient(model: self, editor: editor), snapshot: settingsSnapshot())
        fallbackEditor = editor
    }

    func inProcessSettingsDidDisappear() {
        inProcessSettingsPresentationIsPending = false
        inProcessSettingsIsPresented = false
        cancelLibraryImport()
        fallbackEditor?.disconnect()
        fallbackEditor = nil
        stopMetricsPolling()
        stopProgrammeComparison()
    }

    func performSettingsCommand(
        _ command: SettingsCommand, from editor: GlassEQSettingsViewModel? = nil,
        picker: @MainActor (SettingsFileImportMode) async throws -> SettingsFileImportSelectionDTO? =
            SettingsFileImportPicker.choose(mode:)
    ) async throws -> SettingsCommandResponse {
        try Task.checkCancellation()
        if let editor, editor !== fallbackEditor {
            throw CancellationError()
        }
        try beginSettingsCommand()
        var pendingActivation: PendingProfileActivation?
        defer { if pendingActivation == nil { finishSettingsCommand() } }

        switch command {
        case .createProfile(let kind):
            try createProfile(kind: kind)

        case .duplicateProfile(let id):
            try duplicateProfile(id: id)

        case .deleteProfile(let id):
            try deleteProfile(id: id)

        case .applyProfile(let profile):
            try apply(profile: profile)
            pendingActivation = latestProfileActivation

        case let .useProfileForCurrentOutput(profile, outputUID):
            pendingActivation = try await assignEditedProfile(profile, to: outputUID)

        case let .setOutputAssignment(outputUID, profileID):
            pendingActivation = try await setOutputAssignment(outputUID: outputUID, profileID: profileID)

        case .setFallbackProfile(let id):
            try setFallbackProfile(id)

        case let .importProfile(format, name, text):
            let imported = try await importProfile(format: format, name: name, text: text)
            return SettingsCommandResponse(importSucceeded: imported)

        case .importParsedProfile(let profile):
            let imported = try importParsedProfile(profile)
            return SettingsCommandResponse(importSucceeded: imported)

        case .chooseImportFiles(let mode):
            return SettingsCommandResponse(fileImportSelection: try await picker(mode))

        case .showLibraryBackups:
            try showLibraryBackups()
        case .exportLibrary:
            let backup = try makeLibraryBackup()
            guard
                let url = try await LibraryBackupPanels.chooseExportDestination(
                    suggestedName: LibraryBackupFile.suggestedFilename(createdAt: backup.createdAt))
            else { break }
            try await LibraryBackupIO.saveBackup(backup, to: url)
            return SettingsCommandResponse(libraryMessage: localized("Saved the library to \(url.lastPathComponent)."))
        case .chooseLibraryBackup:
            try ensureProfileStoreWritable()
            guard let url = try await LibraryBackupPanels.chooseBackupToImport() else { break }
            let backup = try await LibraryBackupIO.read(from: url)
            try Task.checkCancellation()
            return SettingsCommandResponse(
                libraryImportPreview: try await stageLibraryImport(backup, filename: url.lastPathComponent))
        case .applyLibraryImport(let mode):
            return SettingsCommandResponse(libraryMessage: try await applyLibraryImport(mode: mode))
        case .cancelLibraryImport:
            cancelLibraryImport()
        case .startProgrammeComparison(let profile):
            try validateIncomingProfile(profile)
            try startProgrammeComparison(profile: profile)

        case .selectProgrammeComparison(let selection):
            selectProgrammeComparison(selection)

        case .stopProgrammeComparison:
            stopProgrammeComparison()

        case .resetDiagnostics:
            resetDiagnostics()

        case .setAggregateBufferMode(let mode, let route):
            try await setAggregateBufferMode(mode, for: route)

        case .retryAutomaticAggregateBuffer(let route):
            try await setAggregateBufferMode(.automatic, for: route, retryAutomatic: true)

        case .playWithoutEQ:
            playWithoutEQ()

        case .setEqualizerEnabled(let enabled):
            menuProcessingEnabled = enabled

        case .retryAudioEngine:
            retryAudioEngine()

        case .openPrivacySettings:
            try openPrivacySettings()

        case .startMetricsPolling:
            startMetricsPolling()

        case .stopMetricsPolling:
            stopMetricsPolling()

        case .resetUnsupportedProfileStore:
            try await resetUnsupportedProfileStore()

        case .showAbout:
            requestAboutPresentation()

        case .showSetupGuide:
            requestOnboardingPresentation()
        }
        if let pendingActivation {
            // Quit waits for library mutations. Renderer work has its own shutdown path.
            finishSettingsCommand()
            let outcome = try await confirmProfileActivation(pendingActivation)
            return SettingsCommandResponse(profileActivation: outcome)
        }
        return SettingsCommandResponse()
    }

    private func validateIncomingProfile(_ profile: EQProfile) throws {
        try ensureProfileStoreWritable()
        var store = profileStore
        upsertProfile(profile, in: &store)
        try ProfilePersistence.validateForCommit(store)
    }
}

@MainActor
private final class InProcessSettingsClient: SettingsCommanding {
    private weak var model: GlassEQAppModel?

    private weak var editor: GlassEQSettingsViewModel?

    init(model: GlassEQAppModel, editor: GlassEQSettingsViewModel) {
        self.model = model
        self.editor = editor
    }

    func perform(_ command: SettingsCommand) async throws -> SettingsCommandResponse {
        guard let model else {
            throw SettingsCommandFailure(message: "GlassEQ is shutting down.")
        }
        guard let editor else {
            throw CancellationError()
        }
        return try await model.performSettingsCommand(command, from: editor)
    }
}
