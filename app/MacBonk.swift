import AppKit
import Combine
import Security
import SwiftUI

private enum DisplayPreset: String, CaseIterable, Identifiable {
    case game, windowed, fullscreen
    var id: Self { self }

    var name: String {
        switch self {
        case .game: "Game settings"
        case .windowed: "Windowed"
        case .fullscreen: "Full screen"
        }
    }
}

private struct GameResolution: RawRepresentable, Identifiable, Hashable {
    let rawValue: String
    var id: String { rawValue }
    static let game = Self(rawValue: "game")
    static let native = Self(rawValue: "native")
    static let hd = Self(rawValue: "1280x720")
    static let fullHD = Self(rawValue: "1920x1080")

    init(rawValue: String) {
        switch rawValue {
        case "720p": self.rawValue = "1280x720"
        case "1080p": self.rawValue = "1920x1080"
        default: self.rawValue = rawValue
        }
    }

    var name: String {
        if self == .game { return "Game settings" }
        if self == .native { return "Native" }
        return rawValue.replacingOccurrences(of: "x", with: " × ")
    }

    static func options(_ sizes: [String]) -> [Self] {
        let valid = Set(sizes.filter { $0.wholeMatch(of: /[1-9][0-9]{2,4}x[1-9][0-9]{2,4}/) != nil })
        return [.game, .native] + valid.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { Self(rawValue: $0) }
    }

    static func displayOptions() -> [Self] {
        let modes = CGDisplayCopyAllDisplayModes(CGMainDisplayID(), nil) as? [CGDisplayMode] ?? []
        return options(modes.map { "\($0.width)x\($0.height)" } + [hd.rawValue, fullHD.rawValue])
    }
}

private struct LaunchGraphics {
    let display: DisplayPreset
    let resolution: GameResolution
    let hud: Bool
}

enum InstalledGameVersion {
    static func read(from game: URL) -> String? {
        let metadata = game.appending(path: "Megabonk_Data/globalgamemanagers")
        guard let handle = try? FileHandle(forReadingFrom: metadata) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 16_384), data.count >= 92,
              data[8..<16].elementsEqual([0, 0, 0, 22, 0, 0, 0, 0]),
              data[48..<60].elementsEqual("2023.2.22f1\0".utf8),
              data[69..<76].elementsEqual([129, 0, 0, 0, 0, 255, 255]),
              data[76..<92].elementsEqual([
                  0x9f, 0x14, 0x9e, 0x3c, 0x40, 0xe5, 0xec, 0xb2,
                  0x5c, 0x0d, 0x92, 0x8c, 0x1b, 0xf6, 0xc0, 0x26
              ]) else { return nil }
        // This PlayerSettings layout stores the length-prefixed bundle version at 0x240.
        let dataOffset = data[32..<40].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard dataOffset < data.count else { return nil }
        let field = Int(dataOffset) + 0x240
        guard field + 4 <= data.count, data[(field + 1)..<(field + 4)].allSatisfy({ $0 == 0 }) else { return nil }
        let length = Int(data[field])
        guard (5...20).contains(length), field + 4 + length <= data.count,
              let version = String(bytes: data[(field + 4)..<(field + 4 + length)], encoding: .ascii),
              version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil else { return nil }
        return version
    }
}

struct SteamQRMatrix {
    private var rows: [[Bool]] = []
    private var light: Character?

    mutating func append(_ line: String) -> [[Bool]]? {
        // DepotDownloader prints each module twice horizontally for terminal fonts.
        let columns = Array(line)
        let width = columns.count / 2
        guard (29...185).contains(width), columns.count == width * 2,
              columns.allSatisfy({ $0 == " " || $0 == "█" }) else { return nil }
        if light == nil {
            guard let border = columns.first, columns.allSatisfy({ $0 == border }) else { return nil }
            light = border
        }
        var row: [Bool] = []
        for index in stride(from: 0, to: columns.count, by: 2) {
            guard columns[index] == columns[index + 1] else { return nil }
            row.append(columns[index] != light)
        }
        guard rows.first == nil || rows.first?.count == width else { return nil }
        rows.append(row)
        return rows.count == width && rows.contains(where: { $0.contains(true) }) ? rows : nil
    }
}

private struct SteamCloudAccount: Codable {
    let Username: String
    let Token: String
    var Snapshot: String?
    var LastSync: Date?
    var LocalSnapshot: String?
    var RemoteSnapshot: String?
}

private struct DownloadSteamSession: Encodable {
    let Username: String
    let Token: String
}

private struct SteamCloudConflict: Decodable {
    let Local: Double
    let Remote: Double?
    let LocalSnapshot: String?
    let RemoteSnapshot: String?
}

private enum SteamCloudKeychain {
    private static var key: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "io.github.helloitspete.MacBonk.SteamCloud",
            kSecAttrAccount as String: "Steam Cloud"
        ]
    }

    static func load() -> SteamCloudAccount? {
        var query = key
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(SteamCloudAccount.self, from: data)
    }

    static func save(_ account: SteamCloudAccount) -> Bool {
        guard let data = try? JSONEncoder().encode(account) else { return false }
        let values = [kSecValueData as String: data]
        let result = SecItemUpdate(key as CFDictionary, values as CFDictionary)
        if result != errSecItemNotFound { return result == errSecSuccess }
        var entry = key
        entry[kSecValueData as String] = data
        entry[kSecAttrLabel as String] = "Macbonk Steam Cloud sign-in"
        return SecItemAdd(entry as CFDictionary, nil) == errSecSuccess
    }

    static func remove() -> Bool {
        let result = SecItemDelete(key as CFDictionary)
        return result == errSecSuccess || result == errSecItemNotFound
    }
}

@MainActor
private final class GameSession: ObservableObject {
    @Published private(set) var runtime: URL?
    @Published private(set) var game: URL?
    var setupComplete: Bool { game != nil && runtime != nil }
    @Published private(set) var resolutions = GameResolution.displayOptions()
    private var pendingModes: [String] = []
    private var installAfterLogin = false
    @Published private(set) var gameVersion: String?
    @Published private(set) var operation: String?
    @Published private(set) var phase = ""
    @Published private(set) var message = ""
    private var messageForRuntime = false
    var runtimeMessage: String? { messageForRuntime && !message.isEmpty ? message : nil }
    var gameMessage: String? { !messageForRuntime && !message.isEmpty ? message : nil }

    var steamProgress: String? {
        guard let operation, operation.hasPrefix("cloud-") else { return nil }
        if cancelling { return "Cancelling…" }
        if !qrRows.isEmpty { return "Waiting for Steam approval…" }
        if operation == "cloud-login" {
            return cloudAuthorized ? "Finishing sign-in…" : "Connecting to Steam"
        }
        return cloudAuthorized ? "Syncing Steam Cloud…" : "Connecting to Steam Cloud…"
    }
    struct DownloadError {
        let message: String
        let licenseDenied: Bool
    }
    @Published private(set) var downloadError: DownloadError?
    var uninstalledGameStatus: String {
        downloadError?.licenseDenied == true ? "No license found" : "Not installed"
    }
    @Published private(set) var qrRows: [[Bool]] = []
    @Published private(set) var downloadProgress: Double?
    @Published private(set) var runtimeBytes: Int64 = 0
    @Published private(set) var cancelling = false
    @Published private(set) var cloudAuthorized = false
    @Published private var cloudAccount = SteamCloudKeychain.load()
    @Published private(set) var conflict: SteamCloudConflict?
    @Published private(set) var canPlayOffline = false
    enum GameUpdate {
        case unchecked, current, available, unknownManifest, failed
    }
    @Published private(set) var gameUpdate: GameUpdate = .unchecked
    var canUpdateGame: Bool { gameUpdate == .available || gameUpdate == .unknownManifest }
    @Published private(set) var downloadPrompt = "Connecting to Steam…"

    private let diagnostics: LauncherDiagnostics
    private let files = FileManager.default
    private var process: Process?
    private var control: URL?
    private var outputTask: Task<Void, Never>?
    private var pendingQR: SteamQRMatrix?
    private var accessDenied = false
    private var cloudResult: String?
    private var signedInAccount: SteamCloudAccount?
    private var readSnapshot: String?
    private var queuedPlay: LaunchGraphics?
    private var syncAfterPlay = false
    private var didCheckStartupSync = false
    private var latestGameManifest: UInt64?

    var steamUsername: String? { cloudAccount?.Username }
    var lastSync: Date? { cloudAccount?.LastSync }
    @Published private(set) var syncIssue: String?
    var syncing: Bool {
        operation == "cloud-sync" || operation == "cloud-pull" || operation == "cloud-push"
    }
    var syncStatus: String {
        if syncing { return "Syncing…" }
        guard let lastSync else { return "No completed sync yet" }
        return "Last sync \(lastSync.formatted(date: .abbreviated, time: .shortened))"
    }
    private var activeDiagnostic: LauncherDiagnostics.Activity? {
        operation.flatMap(LauncherDiagnostics.Activity.init(sessionAction:))
    }

    init(diagnostics: LauncherDiagnostics) {
        self.diagnostics = diagnostics
    }
    // Byte count for the checksum-pinned MetalSharp Wine archive in app/session.
    let runtimeDownloadSize: Int64 = 1_626_604_585
    var runtimeInstallFolder: URL { cachedRuntime.deletingLastPathComponent() }
    var downloadingGame: Bool { operation == "download" || operation == "update-game" }
    var canCancel: Bool {
        guard let operation, !cancelling else { return false }
        return operation != "play" || ["runtime", "installing-runtime"].contains(phase)
    }

    private var support: URL {
        files.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/MacBonk")
    }

    private var cachedRuntime: URL { support.appending(path: "Runtime-17.0/MetalSharp-Wine.app") }
    private var downloadedGame: URL { support.appending(path: "GameFiles/Megabonk") }
    private var gamePrefix: URL { support.appending(path: "GamePrefix") }
    private var cloudSaves: URL {
        gamePrefix.appending(path: "drive_c/users/\(NSUserName())/AppData/LocalLow/Ved/Megabonk/Saves/CloudDir")
    }

    private var gameFolders: [URL] {
        [downloadedGame, support.appending(path: "GameFiles/common/Megabonk")]
    }

    enum Component: String {
        case game = "Megabonk"
        case wine = "MetalSharp Wine"
    }

    private func managed(_ url: URL) -> Bool {
        url.standardizedFileURL.path == url.resolvingSymlinksInPath().path
    }

    func uninstallTarget(_ component: Component) -> URL? {
        let target: URL
        switch component {
        case .game:
            guard let game, gameFolders.contains(where: { $0.path == game.path }) else { return nil }
            target = game
        case .wine:
            guard runtime?.path == cachedRuntime.path else { return nil }
            target = cachedRuntime
        }
        return managed(target) ? target : nil
    }

    func isLastDownload(_ target: URL) -> Bool {
        !(gameFolders + [cachedRuntime]).contains {
            $0.path != target.path && files.fileExists(atPath: $0.path)
        }
    }

    func uninstall(_ component: Component, target: URL, reset: Bool) throws {
        guard operation == nil, process == nil, conflict == nil,
              uninstallTarget(component) == target,
              !reset || (isLastDownload(target) && managed(support)) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try files.trashItem(at: reset ? support : target, resultingItemURL: nil)
        if component == .wine { runtime = nil }
        if component == .game {
            game = nil
            gameVersion = nil
            gameUpdate = .unchecked
            latestGameManifest = nil
            downloadError = nil
        }
        cancelConflict()
        phase = ""
        message = ""
        discover()
        if reset {
            for key in ["launcherDisplayMode", "launcherResolution", "displayPreset", "showMetalHUD"] {
                UserDefaults.standard.removeObject(forKey: key)
            }
            signOut()
            if !message.isEmpty {
                throw NSError(domain: "Macbonk", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Local files were moved to the Trash. " + message
                ])
            }
        }
    }

    func discover() {
        let candidates = [
            Bundle.main.bundleURL.appending(path: "Contents/Helpers/MetalSharp-Wine.app"),
            cachedRuntime,
            URL(fileURLWithPath: "/Applications/MetalSharp-Wine.app"),
            files.homeDirectoryForCurrentUser.appending(path: "Applications/MetalSharp-Wine.app")
        ]
        if runtime == nil { runtime = candidates.first(where: isRuntime) }
        game = gameFolders.first { directory in
            ["Megabonk.exe", "GameAssembly.dll", "Megabonk_Data/boot.config"].allSatisfy {
                files.fileExists(atPath: directory.appending(path: $0).path)
            }
        }
        gameVersion = game.flatMap(InstalledGameVersion.read)
    }

    private func isRuntime(_ location: URL) -> Bool {
        Bundle(url: location)?.bundleIdentifier == "com.metalsharp.wine"
            && files.isExecutableFile(atPath: location.appending(path: "Contents/MacOS/wine").path)
    }

    func locateRuntime() {
        let panel = NSOpenPanel()
        panel.title = "Locate MetalSharp Wine"
        panel.prompt = "Use Location"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        guard panel.runModal() == .OK, let location = panel.url else { return }
        let candidate = isRuntime(location) ? location : location.appending(path: "MetalSharp-Wine.app")
        diagnostics.begin(.runtimeSetup, at: .runtimeVerify)
        messageForRuntime = true
        guard isRuntime(candidate) else {
            diagnostics.record(.runtimeInvalid, for: .runtimeSetup)
            message = "Choose the arm64 MetalSharp-Wine.app or its enclosing folder."
            return
        }
        runtime = candidate
        phase = ""
        message = ""
    }

    func download() {
        start("download", arguments: [downloadedGame.path], credentials: cloudAccount)
    }

    func downloadRuntime() {
        start("install-runtime", arguments: [cachedRuntime.path])
    }

    func checkForGameUpdate() {
        guard let game else { return }
        latestGameManifest = nil
        gameUpdate = .unchecked
        start("game-check", arguments: [game.path])
        if operation != "game-check" {
            gameUpdate = .failed
            message = ""
        }
    }

    func updateGame() {
        guard let game, canUpdateGame else { return }
        start("update-game", arguments: [game.path], credentials: cloudAccount)
    }

    func loadResolutions() {
        guard operation == nil, game != nil else { return }
        pendingModes = []
        guard let runtime else { resolutions = GameResolution.displayOptions(); return }
        start("display-modes", arguments: [gamePrefix.path, runtime.path])
        guard let probe = process else { return }
        Task { [weak self, weak probe] in
            try? await Task.sleep(for: .seconds(15))
            if let probe, self?.process === probe { self?.stop() }
        }
    }

    func signIn() {
        guard operation == nil else { return }
        start("cloud-login", arguments: [cloudSaves.path])
        installAfterLogin = operation == "cloud-login" && game == nil
    }

    func signOut() {
        guard process == nil else { return }
        messageForRuntime = false
        guard SteamCloudKeychain.remove() else {
            diagnostics.begin(.steamSignIn, at: .keychain)
            diagnostics.record(.keychain, for: .steamSignIn)
            message = "Macbonk couldn’t remove the sign-in from Keychain."
            return
        }
        cloudAccount = nil
        syncIssue = nil
        downloadError = nil
        conflict = nil
        queuedPlay = nil
        canPlayOffline = false
        message = ""
    }

    func syncOnStartup() {
        guard !didCheckStartupSync else { return }
        didCheckStartupSync = true
        syncProgress()
    }

    func syncProgress() {
        guard let cloudAccount else { return }
        conflict = nil
        start("cloud-sync", arguments: [cloudSaves.path], credentials: cloudAccount)
    }

    func cancelConflict() {
        conflict = nil
        queuedPlay = nil
        canPlayOffline = false
    }

    func resolveConflict(useMac: Bool) {
        guard let conflict, var account = cloudAccount else { return }
        account.LocalSnapshot = conflict.LocalSnapshot
        account.RemoteSnapshot = conflict.RemoteSnapshot
        self.conflict = nil
        start(useMac ? "cloud-push" : "cloud-pull", arguments: [cloudSaves.path], credentials: account)
    }

    func play(graphics: LaunchGraphics) {
        guard process == nil else { return }
        if cloudAccount != nil {
            queuedPlay = graphics
            syncProgress()
        } else {
            launchGame(graphics: graphics, followedBySync: false)
        }
    }

    func playOffline() {
        guard let queuedPlay else { return }
        self.queuedPlay = nil
        conflict = nil
        launchGame(graphics: queuedPlay, followedBySync: false)
    }

    private func launchGame(graphics: LaunchGraphics, followedBySync: Bool) {
        guard let game else { return }
        syncAfterPlay = followedBySync
        let wine = runtime ?? cachedRuntime
        start("play", arguments: [
            game.path, wine.path, runtime == nil ? "download" : "reuse",
            gamePrefix.path
        ], environment: [
            "MACBONK_DISPLAY": graphics.display.rawValue,
            "MACBONK_RESOLUTION": graphics.resolution.rawValue,
            "MACBONK_METAL_HUD": graphics.hud ? "1" : "0"
        ])
    }

    private func start(_ action: String, arguments: [String], environment: [String: String] = [:],
                       credentials: SteamCloudAccount? = nil) {
        guard process == nil, let activity = LauncherDiagnostics.Activity(sessionAction: action) else { return }
        if activity == .cloudSync || action == "cloud-login" { syncIssue = nil }
        messageForRuntime = action == "install-runtime" || action == "display-modes"
        diagnostics.begin(activity)
        if action == "download" || action == "cloud-login" { downloadError = nil }
        guard let helper = Bundle.main.url(forResource: "session", withExtension: nil) else {
            diagnostics.record(.helperStart, for: activity)
            if activity == .cloudSync {
                syncIssue = "Macbonk couldn’t find the Steam Cloud helper."
                message = ""
            } else {
                message = "Macbonk couldn’t find the helper for this action."
            }
            return
        }
        let gameTransfer = action == "download" || action == "update-game"
        if gameTransfer {
            downloadPrompt = "Preparing a private Steam session…"
        }
        message = ""
        phase = "preparing"
        clearQR()
        accessDenied = false
        cancelling = false
        cloudAuthorized = false
        cloudResult = nil
        signedInAccount = nil
        readSnapshot = nil
        canPlayOffline = false
        downloadProgress = nil
        runtimeBytes = 0
        let directory = files.temporaryDirectory.appending(path: "Macbonk-\(UUID().uuidString)")
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                      attributes: [.posixPermissions: 0o700])
            let worker = Process()
            worker.executableURL = helper
            worker.arguments = [action, directory.path, String(ProcessInfo.processInfo.processIdentifier)] + arguments
            if gameTransfer {
                worker.arguments?.append(credentials == nil ? "qr" : "saved-session")
                if action == "update-game", let latestGameManifest {
                    worker.arguments?.append(String(latestGameManifest))
                }
            }
            worker.environment = ProcessInfo.processInfo.environment.merging(environment) { _, override in override }
            let input = credentials == nil ? nil : Pipe()
            if let input { worker.standardInput = input }
            else { worker.standardInput = FileHandle.nullDevice }
            let output = Pipe()
            worker.standardError = gameTransfer ? output : FileHandle.nullDevice
            worker.standardOutput = output
            worker.terminationHandler = { [weak self] worker in
                let status = worker.terminationStatus
                let interrupted = worker.terminationReason == .uncaughtSignal
                Task { @MainActor in
                    guard let self else { return }
                    await self.outputTask?.value
                    self.diagnostics.recordHelperResult(status: status, interrupted: interrupted, for: activity)
                    self.finish(action, directory: directory, failed: status != 0)
                }
            }
            try worker.run()
            operation = action
            process = worker
            control = directory
            if let input, let credentials {
                let writer = input.fileHandleForWriting
                defer { try? writer.close() }
                let data = gameTransfer
                    ? try? JSONEncoder().encode(DownloadSteamSession(Username: credentials.Username, Token: credentials.Token))
                    : try? JSONEncoder().encode(credentials)
                if let data {
                    try? writer.write(contentsOf: data + Data([0x0A]))
                }
            }
            outputTask = Task { @MainActor [weak self] in
                // Only recognized signals enter diagnostics. Keep worker output transient.
                do {
                    for try await line in output.fileHandleForReading.bytes.lines {
                        self?.receiveHelperLine(line)
                    }
                } catch {}
            }
        } catch {
            diagnostics.record(.helperStart, for: activity)
            try? files.removeItem(at: directory)
            phase = ""
            if activity == .cloudSync { syncIssue = "Macbonk couldn’t start the Steam Cloud helper." }
            else { message = error.localizedDescription }
        }
    }

    private func receiveHelperLine(_ line: String) {
        guard !cancelling, let activity = activeDiagnostic else { return }
        if operation == "display-modes", line.hasPrefix("mode:") {
            pendingModes.append(String(line.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines))
            return
        }
        if line.hasPrefix("session-stage:") {
            if let stage = LauncherDiagnostics.Stage(sessionSignal: String(line.dropFirst("session-stage:".count))) {
                diagnostics.stage(stage, for: activity)
            }
            return
        }
        if line.hasPrefix("session-issue:") {
            let code = String(line.dropFirst("session-issue:".count))
            if let problem = LauncherDiagnostics.Problem(rawValue: code) {
                diagnostics.record(problem, for: activity)
            }
            return
        }
        if downloadingGame {
            switch line {
            case "download-phase:private-session":
                diagnostics.stage(.privateSession, for: activity)
            case "download-phase:connecting":
                diagnostics.stage(.steamConnection, for: activity)
                downloadPrompt = "Connecting to Steam…"
            case "download-auth:saved":
                diagnostics.stage(.savedSession, for: activity)
                downloadPrompt = "Signing in with your saved Steam session…"
            case "download-auth:rejected":
                diagnostics.record(.steamExpired, for: activity)
                if !SteamCloudKeychain.remove() { diagnostics.record(.keychain, for: activity) }
                cloudAccount = nil
                downloadPrompt = "Steam rejected the saved sign-in. Requesting a QR code…"
            case "download-phase:installing": diagnostics.stage(.gameInstall, for: activity)
            case "Logging in with QR code...":
                diagnostics.stage(.requestQR, for: activity)
                downloadPrompt = "Requesting a download QR code from Steam…"
            case _ where line.hasPrefix("Failed to authenticate with Steam:"),
                 _ where line.hasPrefix("Unable to login to Steam3:"),
                 _ where line.hasPrefix("Unable to get license list:"):
                diagnostics.record(.steamAuthentication, for: activity)
            case _ where line.hasPrefix("Lost connection to Steam. Reconnecting"):
                diagnostics.record(.steamConnection, for: activity)
                downloadPrompt = "Reconnecting to Steam…"
            default: break
            }
        }
        if activity == .gameUpdateCheck {
            if line.hasPrefix("game:manifest:") {
                latestGameManifest = UInt64(line.dropFirst("game:manifest:".count))
            } else if let problem = LauncherDiagnostics.Problem(cloudResult: line) {
                diagnostics.record(problem, for: activity)
            }
            return
        }
        if line.hasPrefix("cloud:account:") {
            if operation == "cloud-login" {
                signedInAccount = decodeLine(line, prefix: "cloud:account:", as: SteamCloudAccount.self)
                if signedInAccount != nil { diagnostics.stage(.finishSignIn, for: .steamSignIn) }
            }
            return
        }
        if operation?.hasPrefix("cloud-") == true, line.hasPrefix("cloud:conflict-detail:") {
            conflict = decodeLine(line, prefix: "cloud:conflict-detail:", as: SteamCloudConflict.self)
            return
        }
        if operation?.hasPrefix("cloud-") == true, line.hasPrefix("cloud:snapshot:") {
            readSnapshot = decodeLine(line, prefix: "cloud:snapshot:", as: String.self)
            return
        }
        if operation?.hasPrefix("cloud-") == true, line.hasPrefix("cloud:") {
            clearQR()
            if line == "cloud:authorized" {
                cloudAuthorized = true
                diagnostics.stage(.authenticate, for: activity)
            } else {
                cloudResult = line
                if let problem = LauncherDiagnostics.Problem(cloudResult: line) {
                    diagnostics.record(problem, for: activity)
                }
            }
            return
        }
        if line == "Use the Steam Mobile App to sign in with this QR code:" {
            clearQR()
            pendingQR = SteamQRMatrix()
            return
        }
        if let matrix = pendingQR?.append(line) {
            qrRows = matrix
            pendingQR = nil
            diagnostics.stage(.waitForQR, for: activity)
            if downloadingGame {
                downloadPrompt = "Scan the download QR code and approve it in Steam."
            }
            return
        }
        if downloadingGame, line.contains("licenses for account!") || line.hasPrefix("Downloading depot ")
            || line.hasPrefix("Success! Next time") || line.hasPrefix("Using Steam3 suggested CellID:") {
            clearQR()
            if line.hasPrefix("Downloading depot ") {
                diagnostics.stage(.gameDownload, for: activity)
                downloadProgress = downloadProgress ?? 0
            } else {
                if line.contains("licenses for account!") { diagnostics.stage(.checkLicense, for: activity) }
                else { diagnostics.stage(.authenticate, for: activity) }
                downloadPrompt = "Signed in for this download. Checking access to Megabonk…"
            }
        }
        if line.contains("is not available from this account") || line.contains("does not have access")
            || line.hasPrefix("Insufficient privileges") {
            accessDenied = true
            if downloadingGame { diagnostics.record(.licenseDenied, for: activity) }
        }
        if let percent = line.firstIndex(of: "%"),
           let value = Double(line[..<percent].trimmingCharacters(in: .whitespaces)),
           (0...100).contains(value) {
            clearQR()
            let previous = downloadProgress ?? 0
            let progress = max(previous, value / 100)
            downloadProgress = progress
            if downloadingGame, progress > previous { diagnostics.progress(activity) }
        }
    }

    private func decodeLine<Value: Decodable>(_ line: String, prefix: String, as: Value.Type) -> Value? {
        guard let data = Data(base64Encoded: String(line.dropFirst(prefix.count))) else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    private func clearQR() {
        qrRows = []
        pendingQR = nil
    }

    func refresh() {
        guard let control,
              let value = try? String(contentsOf: control.appending(path: "phase"), encoding: .utf8) else { return }
        let state = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if phase != state { phase = state }
        if state == "runtime" {
            let archive = control.appending(path: "runtime-archive").resolvingSymlinksInPath()
            let size = (try? archive.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            let bytes = min(Int64(size), runtimeDownloadSize)
            if runtimeBytes != bytes {
                runtimeBytes = bytes
                if let activity = activeDiagnostic { diagnostics.progress(activity) }
            }
        }
        if !cancelling, let activity = activeDiagnostic,
           !["playing", "finished", "downloaded", "failed", "invalid-runtime", "cleanup-failed", "cancelled"].contains(state) {
            diagnostics.recordStall(for: activity)
        }
        if ["installing", "cancelled", "failed", "downloaded", "cleanup-failed"].contains(state) {
            clearQR()
        }
    }

    private func finish(_ action: String, directory: URL, failed: Bool) {
        refresh()
        if let activity = LauncherDiagnostics.Activity(sessionAction: action) {
            switch phase {
            case "cleanup-failed": diagnostics.record(.privateCleanup, for: activity)
            case "invalid-runtime": diagnostics.recordFailureIfUnexplained(.runtimeInvalid, for: activity)
            case "cancelled": break
            default:
                if activity == .gameUpdateCheck && latestGameManifest == nil {
                    diagnostics.record(.steamRelease, for: activity)
                } else if failed && activity == .steamSignIn && cloudResult == "cloud:signed-in" {
                    diagnostics.record(.signInHelperShutdown, for: .steamSignIn)
                } else if failed && cloudResult != "cloud:conflict" {
                    diagnostics.recordFailureIfUnexplained(for: activity)
                }
            }
        }
        let completed = !failed && phase == "finished"
        if phase == "cleanup-failed" {
            message = "The private volume couldn’t be ejected. Eject Macbonk Steam Session in Finder."
        } else {
            try? files.removeItem(at: directory)
            if phase == "invalid-runtime" {
                runtime = nil
                message = ""
            } else if action.hasPrefix("cloud-"), action != "cloud-login" {
                message = ""
            } else if accessDenied {
                message = "This Steam account couldn’t access Megabonk. Buy it on Steam or scan again with an account that owns it."
            } else if failed && phase != "cancelled" {
                switch action {
                case "download": message = "Megabonk couldn’t be downloaded. Check your connection and try again."
                case "update-game": message = "Megabonk couldn’t be updated. You can still play the installed copy."
                case "install-runtime": message = "MetalSharp Wine couldn’t be installed. Check your connection and available disk space."
                case "game-check", "display-modes": break
                default: message = "Megabonk couldn’t start. Check MetalSharp Wine and try again."
                }
            }
        }
        clearQR()
        downloadProgress = nil
        process = nil
        control = nil
        operation = nil
        outputTask = nil
        if action == "display-modes" {
            let options = GameResolution.options(pendingModes)
            resolutions = completed && options.count > 2 ? options : GameResolution.displayOptions()
            pendingModes = []
            return
        }
        if action == "download" || !failed { discover() }
        if action == "download", game == nil, phase != "cleanup-failed", phase != "cancelled",
           !message.isEmpty {
            downloadError = DownloadError(message: message, licenseDenied: accessDenied)
            message = ""
        }
        if action == "game-check" {
            if let game, let latestGameManifest, completed {
                let marker = game.appending(path: ".macbonk-steam-manifest")
                let installed = (try? String(contentsOf: marker, encoding: .utf8))
                    .flatMap { UInt64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                gameUpdate = switch installed {
                case latestGameManifest: .current
                case nil: .unknownManifest
                default: .available
                }
            } else {
                gameUpdate = phase == "cancelled" ? .unchecked : .failed
            }
        } else if action == "download" || action == "update-game", !failed, phase == "downloaded", game != nil {
            gameUpdate = .current
            if action == "download" && !cancelling { syncProgress() }
        }
        if action == "play" {
            let shouldSync = syncAfterPlay
            syncAfterPlay = false
            if completed && shouldSync { syncProgress() }
        } else if action == "cloud-login" {
            let shouldInstall = installAfterLogin
            installAfterLogin = false
            guard phase != "cancelled", !cancelling else { signedInAccount = nil; return }
            guard cloudResult == "cloud:signed-in", let account = signedInAccount else {
                if cloudResult == "cloud:signed-in" || completed {
                    diagnostics.record(.signInResultMissing, for: .steamSignIn)
                    message = "Steam sign-in didn’t return a session Macbonk could save."
                } else if phase != "cleanup-failed" {
                    message = cloudMessage()
                }
                return
            }
            signedInAccount = nil
            // The helper emits this account only after Steam authenticates it. A
            // later helper shutdown error doesn't invalidate that authorization.
            diagnostics.stage(.keychain, for: .steamSignIn)
            guard SteamCloudKeychain.save(account) else {
                diagnostics.record(.keychain, for: .steamSignIn)
                message = "Steam sign-in succeeded, but Macbonk couldn’t save it in Keychain."
                return
            }
            cloudAccount = account
            if phase != "cleanup-failed" {
                message = ""
                if shouldInstall && game == nil { download() }
                else if game != nil { syncProgress() }
            }
        } else if action.hasPrefix("cloud-") {
            syncIssue = nil
            if phase == "cleanup-failed" {
                syncIssue = message
                message = ""
            } else if phase != "cancelled" && cloudResult != "cloud:conflict" && cloudResult != "cloud:no-save" {
                if !completed { syncIssue = cloudMessage() }
                else if readSnapshot == nil { syncIssue = "Macbonk couldn’t verify the sync. Try Re-sync." }
            }
            if cloudResult == "cloud:sign-in-required" {
                cloudAccount = nil
                if !SteamCloudKeychain.remove() { diagnostics.record(.keychain, for: .cloudSync) }
            } else if completed, let readSnapshot, var account = cloudAccount {
                account.Snapshot = readSnapshot
                account.LastSync = .now
                if SteamCloudKeychain.save(account) { cloudAccount = account }
                else {
                    diagnostics.stage(.keychain, for: .cloudSync)
                    diagnostics.record(.keychain, for: .cloudSync)
                    syncIssue = "Progress synced. Macbonk couldn’t update the sync record in Keychain."
                }
            }
            if completed, !cancelling, let queuedPlay {
                self.queuedPlay = nil
                launchGame(graphics: queuedPlay, followedBySync: true)
            } else if queuedPlay != nil && conflict == nil {
                canPlayOffline = cloudResult == "cloud:connection" || cloudResult == "cloud:timeout"
                if !canPlayOffline { queuedPlay = nil }
            }
        }
    }

    func stop() {
        guard let control, canCancel else { return }
        if let activity = activeDiagnostic { diagnostics.recordStall(for: activity) }
        cancelling = true
        clearQR()
        try? Data().write(to: control.appending(path: "stop"), options: .atomic)
    }

    private func cloudMessage() -> String {
        switch cloudResult {
        case "cloud:sign-in-required": "Your Steam sign-in expired. Sign in again to sync."
        case "cloud:connection": "Macbonk couldn’t connect to Steam. Try again."
        case "cloud:timeout": "Steam didn’t respond in time. Try again."
        case "cloud:login-failed": "Steam couldn’t complete sign-in. Try again."
        case "cloud:conflict": "Choose which save to keep before syncing."
        case "cloud:imported": "Steam Cloud progress imported. Any previous local save is backed up."
        case "cloud:exported": "Macbonk progress uploaded to Steam Cloud."
        case "cloud:up-to-date": "The local and Steam Cloud saves already match."
        case "cloud:no-save": "Steam Cloud didn’t return a complete Megabonk save for this account."
        case "cloud:no-local-save": "Play Megabonk in Macbonk to create a complete local save."
        case "cloud:changed": "The local or Steam save changed. Re-sync to review both copies."
        case "cloud:upload-failed": "The upload did not finish. Check your Steam Cloud save before playing on another device."
        case "cloud:upload-unverified": "Steam accepted the upload, but Macbonk couldn’t verify the new cloud files."
        default:
            if let cloudResult {
                "Steam Cloud couldn’t complete the transfer. \(cloudResult.dropFirst("cloud:".count))."
            } else {
                "Steam Cloud couldn’t complete the transfer. Check your connection and try again."
            }
        }
    }
}

@main
struct MacBonkApp: App {
    init() {
        UserDefaults.standard.set(150, forKey: "NSInitialToolTipDelay")
    }

    var body: some Scene {
        Window("Macbonk", id: "launcher") {
            LauncherView()
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        }
        .windowResizability(.contentSize)
        .windowBackgroundDragBehavior(.enabled)
    }
}

private struct LauncherView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.openURL) private var openURL
    @StateObject private var diagnostics: LauncherDiagnostics
    @StateObject private var session: GameSession
    @StateObject private var updater: ReleaseUpdater
    @AppStorage("launcherDisplayMode") private var displayMode: DisplayPreset = .game
    @AppStorage("launcherResolution") private var resolution: GameResolution = .game
    @AppStorage("showMetalHUD") private var showHUD = false
    @State private var showConflict = false
    @State private var showSettings = false
    @State private var includeDiagnostics = false
    private let timer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    init() {
        let diagnostics = LauncherDiagnostics()
        _diagnostics = StateObject(wrappedValue: diagnostics)
        _session = StateObject(wrappedValue: GameSession(diagnostics: diagnostics))
        _updater = StateObject(wrappedValue: ReleaseUpdater(diagnostics: diagnostics))
    }

    private var busy: Bool { session.operation != nil || updater.isInstalling }
    private var runtimeTransfer: Bool {
        session.operation == "install-runtime" || session.phase == "runtime"
            || session.phase == "installing-runtime"
    }
    private var launcherVersion: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }
    private var runtimeVersion: String? {
        guard let runtime = session.runtime else { return nil }
        return Bundle(url: runtime)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }
    private var versionLine: String {
        let macbonk = launcherVersion.map { "Macbonk v\($0)" } ?? "Macbonk"
        return session.gameVersion.map { "Megabonk v\($0) · \(macbonk)" } ?? macbonk
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 10) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 212.5, height: 212.5)
                    .shadow(color: .black.opacity(0.45), radius: 14, y: 7)
                    .accessibilityHidden(true)
                account
                    .padding(.bottom, 9)
            }
            .padding(.horizontal, 16)
            .frame(width: 290)

            Divider()

            Group {
                if !session.setupComplete {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            HStack {
                                Text("Getting started").font(.system(size: 23, weight: .bold))
                                Spacer()
                                Button("Check for Updates") {
                                    updater.check()
                                    session.checkForGameUpdate()
                                }
                                    .disabled(busy || updater.isChecking || showConflict)
                            }
                            settingsContent
                        }
                        .padding(4)
                    }
                    .defaultScrollAnchor(.center, for: .alignment)
                    .scrollBounceBehavior(.basedOnSize)
                } else if showSettings {
                    settings
                } else {
                    VStack(spacing: 0) {
                        graphics
                        Spacer(minLength: 12)
                        play
                        Spacer().frame(height: 11)
                        footer
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, 28)
        }
        .padding(.vertical, 22)
        .frame(width: 895, height: 338)
        .background {
            ZStack {
                Backdrop()
                LauncherGradient().opacity(reduceTransparency ? 1 : 0.75)
            }.ignoresSafeArea()
        }
        .preferredColorScheme(.dark)
        .onAppear {
            migrateDisplaySettings()
            session.discover()
            session.syncOnStartup()
            updater.checkOnLaunch()
            if let index = CommandLine.arguments.firstIndex(of: "--macbonk-startup"),
               let nonce = CommandLine.arguments.dropFirst(index + 1).first.flatMap(UUID.init(uuidString:)) {
                // Acknowledge only after the window has appeared and the main loop is responsive.
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    let marker = FileManager.default.temporaryDirectory.appending(path: nonce.uuidString)
                    try? Data(String(getpid()).utf8).write(to: marker, options: .withoutOverwriting)
                }
            }
        }
        .onReceive(timer) { _ in session.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            session.stop()
        }
        .onChange(of: session.conflict != nil && session.operation == nil) { _, visible in
            showConflict = visible
        }
        .onChange(of: session.setupComplete) { _, complete in
            if !complete { showSettings = false }
        }
        .sheet(isPresented: Binding(get: { !session.qrRows.isEmpty }, set: { _ in })) {
            VStack(spacing: 12) {
                Text(session.downloadingGame ? "Approve the Steam download" : "Sign in with Steam").font(.title2.weight(.semibold))
                Text("Scan the QR code below with the Steam mobile app to log in.")
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                SteamQR(rows: session.qrRows).frame(width: 228, height: 228)
                Button("Cancel", action: session.stop).keyboardShortcut(.cancelAction)
            }
            .padding(20)
            .interactiveDismissDisabled()
        }
        .alert("Choose which Megabonk save to keep", isPresented: $showConflict, presenting: session.conflict) { conflict in
            Button("Upload Mac Save") { session.resolveConflict(useMac: true) }
            if conflict.RemoteSnapshot != nil {
                Button("Keep Steam Cloud Save") { session.resolveConflict(useMac: false) }
            }
            Button("Cancel", role: .cancel) { session.cancelConflict() }
        } message: { conflict in
            let local = Date(timeIntervalSince1970: conflict.Local).formatted(date: .abbreviated, time: .shortened)
            let cloud = conflict.Remote.map {
                Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .shortened)
            } ?? "Missing"
            Text("Mac save: \(local)\nSteam Cloud: \(cloud)\nOnly upload if this Mac save belongs to your signed-in account. Macbonk backs up the save it replaces.")
        }
    }

    private var account: some View {
        VStack(spacing: 7) {
            if let username = session.steamUsername {
                HStack(spacing: 7) {
                    Circle().fill(.green).frame(width: 9, height: 9)
                    Text(username).font(.system(size: 16, weight: .medium))
                        .lineLimit(1).truncationMode(.middle).help(username)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Signed in as \(username)")
            }
            if session.steamUsername != nil || session.syncIssue != nil {
                HStack(spacing: 5) {
                    Text(session.steamUsername == nil ? "Sign in to sync" : session.syncStatus)
                        .foregroundStyle(.secondary)
                    if let issue = session.syncIssue {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(.orange)
                            .contentShape(Rectangle())
                            .help(issue)
                            .accessibilityLabel("Steam Cloud sync issue")
                            .accessibilityValue(issue)
                    }
                }
                .font(.system(size: 11))
            }
            Text(versionLine).font(.system(size: 11)).foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.85)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }

    private var graphics: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("Graphics").font(.system(size: 22))
            HStack(spacing: 16) {
                LauncherPicker(title: "Resolution", options: session.resolutions,
                               selection: $resolution, name: \.name,
                               onOpen: session.loadResolutions, loading: session.operation == "display-modes")
                LauncherPicker(title: "Display mode", options: DisplayPreset.allCases,
                               selection: $displayMode, name: \.name)
            }
            .help("Applies the next time Megabonk starts.")
        }
    }

    private var play: some View {
        VStack(spacing: 10) {
            if session.operation == "play" {
                Text(session.phase == "playing" ? "Megabonk is running." : "Starting Megabonk…")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
            } else {
                Button {
                    session.play(graphics: LaunchGraphics(display: displayMode, resolution: resolution, hud: showHUD))
                } label: {
                    Label("Play Megabonk", systemImage: "play.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 31)
                }
                .buttonStyle(PlayButtonStyle())
                .disabled(busy)
                if session.canPlayOffline {
                    Button("Play Offline", action: session.playOffline).disabled(busy)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var settings: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Settings").font(.system(size: 23, weight: .bold))
                Spacer()
                if session.setupComplete {
                    Button { showSettings = false } label: {
                        Text("Done")
                            .frame(width: 64, height: 27)
                            .glassEffect(.regular.tint(.blue).interactive(), in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                }
            }
            ScrollView {
                settingsContent
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var settingsContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            setup
            if session.setupComplete {
                HStack {
                    Label("Metal performance HUD", systemImage: "gauge.with.dots.needle.50percent")
                    Spacer()
                    Toggle("Metal performance HUD", isOn: $showHUD)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                .help("Show the Metal performance overlay when the game runs.")
                Divider()
            }
            HStack {
                Toggle("Include diagnostics", isOn: $includeDiagnostics)
                    .toggleStyle(.checkbox)
                    .help(diagnostics.report() == nil
                          ? "No issues recorded to include."
                          : "Include anonymous stages and error categories for recorded issues.")
                Spacer()
                Button {
                    openURL(MacbonkBugReport.url(
                        diagnostics: includeDiagnostics ? diagnostics.report() : nil
                    ))
                } label: {
                    HStack {
                        Text("Report a Bug")
                        Image(systemName: "arrow.up.right").font(.caption)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .padding(.horizontal, 2)
        // The Steam helper runs one operation at a time. Wait for startup sync.
        .onChange(of: session.syncing ? nil : session.game, initial: true) { _, game in
            if game != nil && session.gameUpdate == .unchecked && !busy && !showConflict
                && session.conflict == nil && session.gameMessage == nil {
                session.checkForGameUpdate()
            }
        }
    }

    private var installedBadge: some View {
        Label("Installed", systemImage: "checkmark.circle")
            .font(.body.weight(.medium)).foregroundStyle(.mint)
            .frame(minWidth: 90, alignment: .leading)
    }

    private var currentBadge: some View {
        Label("Up to date", systemImage: "checkmark.circle")
            .font(.body.weight(.medium)).foregroundStyle(.mint)
            .frame(minWidth: 90, alignment: .leading)
    }

    private func checking(_ title: String) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(title).font(.callout)
        }
    }

    @ViewBuilder private var launcherUpdateControl: some View {
        if updater.isChecking || updater.isInstalling {
            checking(updater.isInstalling ? "Installing…" : "Checking…")
        } else {
            if updater.failed {
                Link(destination: MacbonkRelease.releasePage) {
                    Label("GitHub Release", systemImage: "exclamationmark.triangle.fill")
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.orange)
                }
                .help(updater.message ?? "Couldn’t check GitHub.")
            }
            if let release = updater.release {
                Button("Update", action: updater.install)
                    .disabled(busy || showConflict)
                    .help("Install Macbonk v\(release.version) and relaunch")
            } else if !updater.failed {
                if updater.hasChecked { currentBadge } else { installedBadge }
            }
        }
    }

    @ViewBuilder private var gameUpdateControl: some View {
        if session.operation == "game-check" {
            checking("Checking…")
        } else {
            switch session.gameUpdate {
            case .unchecked:
                installedBadge
            case .current:
                currentBadge
            case .available, .unknownManifest:
                Button("Update", action: session.updateGame)
                    .disabled(busy || showConflict)
                    .help(session.gameUpdate == .unknownManifest
                          ? "Update Megabonk once to track the installed Steam version."
                          : "A Megabonk update is available.")
            case .failed:
                Button(action: session.checkForGameUpdate) {
                    Label("Retry", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .disabled(busy || showConflict)
                .help("Couldn’t check Steam for a Megabonk update.")
            }
        }
    }

    private var setup: some View {
        VStack(spacing: 0) {
            installationRow("Macbonk", icon: "macwindow", version: launcherVersion) {
                let app = Bundle.main.bundleURL
                location(app.deletingLastPathComponent(), fullPath: app.path)
            } actions: {
                launcherUpdateControl
            }
            Divider()
            installationRow("Megabonk", icon: "gamecontroller", version: session.gameVersion,
                            installed: session.game != nil && !session.downloadingGame) {
                if let status = session.steamProgress {
                    inlineStatus(status)
                } else if session.downloadingGame {
                    inlineStatus(session.cancelling ? "Cancelling…" : gameTransferDetail)
                } else if let message = session.gameMessage {
                    inlineStatus(message)
                } else if let game = session.game {
                    location(game)
                } else if let error = session.downloadError {
                    Label(session.uninstalledGameStatus, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .help(error.message)
                        .accessibilityLabel("\(session.uninstalledGameStatus). \(error.message)")
                } else {
                    Text(session.steamUsername == nil ? "Sign in to start the download." : "Not installed")
                        .foregroundStyle(.secondary)
                }
            } actions: {
                if let status = session.steamProgress {
                    if session.operation == "cloud-login" {
                        connectionSpinner(status)
                    } else {
                        cancelTransfer
                    }
                } else if session.downloadingGame {
                    if session.downloadProgress == nil && session.phase != "installing" {
                        connectionSpinner(gameTransferDetail)
                    } else {
                        transferProgress(value: session.phase == "installing" ? nil : session.downloadProgress,
                                         detail: gameTransferDetail)
                        cancelTransfer
                    }
                } else if session.game == nil {
                    if session.steamUsername == nil || session.downloadError?.licenseDenied == true {
                        Button(session.steamUsername == nil ? "Sign in with Steam" : "Use another account",
                               action: session.signIn)
                            .buttonStyle(.glassProminent).disabled(busy)
                    } else {
                        Button("Install Megabonk", action: session.download).disabled(busy)
                    }
                } else {
                    gameUpdateControl
                        .frame(minWidth: 90, alignment: .leading)
                    uninstallButton(.game)
                }
            }
            Divider()
            installationRow("MetalSharp Wine", icon: "square.3.layers.3d", version: runtimeVersion,
                            installed: session.runtime != nil && !runtimeTransfer) {
                if runtimeTransfer {
                    let count = session.runtimeBytes
                    let total = session.runtimeDownloadSize
                    let bytes = "\(Self.byteCount(count)) of \(Self.byteCount(total))"
                    inlineStatus(session.cancelling ? "Cancelling…" : (session.phase == "runtime" ? bytes : runtimeStatus))
                        .help(session.runtimeInstallFolder.path)
                } else if let message = session.runtimeMessage {
                    inlineStatus(message)
                } else if let runtime = session.runtime {
                    location(runtime.deletingLastPathComponent(), fullPath: runtime.path)
                } else {
                    Text(runtimeStatus).foregroundStyle(.orange)
                }
            } actions: {
                if runtimeTransfer {
                    let progress = Double(session.runtimeBytes) / Double(session.runtimeDownloadSize)
                    transferProgress(value: session.phase == "runtime" ? progress : nil, detail: runtimeStatus)
                    cancelTransfer
                } else if session.runtime == nil {
                    HStack {
                        Button("Locate…", action: session.locateRuntime)
                            .help("Choose an existing MetalSharp Wine installation")
                        Button("Download", action: session.downloadRuntime)
                            .buttonStyle(.glassProminent)
                    }
                    .disabled(busy)
                } else {
                    installedBadge
                    uninstallButton(.wine)
                }
            }
        }
        .padding(.horizontal, 14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    private func uninstallButton(_ component: GameSession.Component) -> some View {
        let target = session.uninstallTarget(component)
        let label = "Uninstall \(component.rawValue)"
        return Button {
            guard let target else { return }
            let alert = NSAlert()
            alert.messageText = "Uninstall \(component.rawValue)?"
            alert.informativeText = "Move \(target.path) to the Trash. Your local saves and Steam Cloud saves will be kept."
            alert.addButton(withTitle: "Move to Trash").hasDestructiveAction = true
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            if session.isLastDownload(target) {
                let reset = NSButton(checkboxWithTitle: "Also remove all Macbonk data on this Mac", target: nil, action: nil)
                reset.sizeToFit()
                alert.accessoryView = reset
                alert.informativeText = "Move \(target.path) to the Trash. By default, your saves are kept.\n\nThe optional reset moves the entire Macbonk support folder, including local saves and backups, to the Trash and clears preferences and Steam sign-in. Steam Cloud is unaffected."
            }
            guard alert.runModal() == .alertFirstButtonReturn, !busy else { return }
            let reset = (alert.accessoryView as? NSButton)?.state == .on
            do {
                try session.uninstall(component, target: target, reset: reset)
            } catch {
                NSAlert(error: error).runModal()
            }
        } label: {
            Image(systemName: "trash")
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .disabled(busy || showConflict || target == nil)
        .help(target == nil ? "Only Macbonk-managed downloads can be removed here." : label)
        .accessibilityLabel(label)
    }

    private func installationRow<Detail: View, Actions: View>(
        _ title: String, icon: String, version: String?, installed: Bool = true,
        @ViewBuilder detail: () -> Detail, @ViewBuilder actions: () -> Actions
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 19))
                .frame(width: 28)
                .accessibilityHidden(true)
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 14, weight: .semibold))
                    detail().font(.callout)
                }
                .frame(minWidth: 0, maxWidth: installed ? 227 : 193, alignment: .leading)
                if installed {
                    Text(version.map { "v\($0)" } ?? "Unknown")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                        .help(version ?? "Installed version unavailable")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) { actions() }
                .fixedSize()
                .frame(minWidth: 122, alignment: .leading)
        }
        .frame(minHeight: 51)
    }

    private func location(_ folder: URL, fullPath: String? = nil) -> some View {
        let parts = folder.pathComponents
        let display = parts.count <= 2 ? folder.path : parts.suffix(2).joined(separator: " / ")
        return Text(display)
            .font(.callout).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle)
            .help(fullPath ?? folder.path)
    }

    private var cancelTransfer: some View {
        Button(session.cancelling ? "Cancelling…" : "Cancel", action: session.stop)
            .disabled(!session.canCancel)
    }

    private func inlineStatus(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .help(text)
    }

    private func connectionSpinner(_ status: String) -> some View {
        Button(action: session.stop) {
            ProgressView().controlSize(.small)
                .frame(width: 116, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!session.canCancel)
        .accessibilityLabel("Cancel connection")
        .accessibilityValue(status)
        .help("Cancel connection")
    }

    private func transferProgress(value: Double?, detail: String) -> some View {
        ProgressView(value: value)
            .progressViewStyle(.linear)
            .frame(width: 115)
            .accessibilityLabel(detail)
            .help(detail)
    }

    private var runtimeStatus: String {
        if runtimeTransfer { return session.phase == "installing-runtime" ? "Installing" : "Downloading" }
        if session.phase == "invalid-runtime" { return "Validation failed" }
        return session.runtime == nil ? "Not found" : "Installed"
    }
    private var gameTransferDetail: String {
        if session.phase == "installing" { return "Installing Megabonk…" }
        if let progress = session.downloadProgress {
            let action = session.operation == "update-game" ? "Updating" : "Downloading"
            return action + " " + progress.formatted(.percent.precision(.fractionLength(0)))
        }
        return session.downloadPrompt
    }

    private var footer: some View {
        HStack(spacing: 0) {
            footerButton(updater.release == nil ? "Check for Updates" : "Update Available",
                         icon: "arrow.down.circle", width: 170) {
                showSettings = true
                if updater.release == nil {
                    updater.check()
                    session.checkForGameUpdate()
                }
            }
            .disabled(busy || updater.isChecking || showConflict)
            if session.steamUsername != nil {
                footerButton("Re-sync", icon: "arrow.clockwise", action: session.syncProgress)
                    .disabled(busy || session.game == nil)
                footerButton("Log Out", icon: "rectangle.portrait.and.arrow.right", action: session.signOut)
                    .disabled(busy)
            } else {
                footerButton("Sign in with Steam", icon: "qrcode") {
                    session.signIn()
                }
                    .disabled(busy)
            }
            Button {
                showSettings.toggle()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 42, height: 42)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Settings")
            .help("Settings")
        }
        .frame(height: 42)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14))
    }

    private func footerButton(_ title: String, icon: String, width: CGFloat? = nil,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 12))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(width: width)
    }

    private func migrateDisplaySettings() {
        let settings = UserDefaults.standard
        guard settings.object(forKey: "launcherDisplayMode") == nil else { return }
        switch settings.string(forKey: "displayPreset") {
        case "window720": displayMode = .windowed; resolution = .hd
        case "window1080": displayMode = .windowed; resolution = .fullHD
        case "fullscreen": displayMode = .fullscreen
        default: displayMode = .game
        }
    }

    private static func byteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
    }
}

private struct LauncherPicker<Option: Identifiable & Equatable>: View {
    let title: String
    let options: [Option]
    @Binding var selection: Option
    let name: KeyPath<Option, String>
    var onOpen: (() -> Void)? = nil
    var loading = false
    @State private var isOpen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).foregroundStyle(.secondary)
            Button {
                if !isOpen { onOpen?() }
                isOpen.toggle()
            } label: {
                HStack {
                    Text(selection[keyPath: name])
                    Spacer()
                    Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .frame(height: 38)
                .frame(maxWidth: .infinity)
                .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 12))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(selection[keyPath: name])
            .popover(isPresented: $isOpen, arrowEdge: .bottom) {
                if loading {
                    ProgressView("Reading display modes…").padding()
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(options) { option in
                                Button {
                                    selection = option
                                    isOpen = false
                                } label: {
                                    HStack {
                                        Image(systemName: "checkmark").opacity(selection == option ? 1 : 0)
                                        Text(option[keyPath: name])
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 8)
                                    .frame(minHeight: 30)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .accessibilityAddTraits(selection == option ? .isSelected : [])
                            }
                        }
                        .padding(8)
                    }
                    .frame(width: 210, height: min(300, CGFloat(options.count * 34 + 12)))
                    .scrollBounceBehavior(.basedOnSize)
                    .background(Color(nsColor: .windowBackgroundColor).opacity(0.46))
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }
}

private struct PlayButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(height: 44)
            .foregroundStyle(.white.opacity(isEnabled ? 1 : 0.55))
            .glassEffect(.regular.tint(.blue).interactive(), in: RoundedRectangle(cornerRadius: 14))
            .contentShape(RoundedRectangle(cornerRadius: 14))
    }
}

private struct LauncherGradient: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var activeState

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 24, paused: reduceMotion || activeState == .inactive)) { timeline in
            let phase = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 12) * .pi / 6
            Canvas { context, size in
                let bounds = Path(CGRect(origin: .zero, size: size))
                context.fill(bounds, with: .linearGradient(
                    Gradient(colors: [Color(red: 0.16, green: 0.15, blue: 0.20),
                                      Color(red: 0.09, green: 0.09, blue: 0.12)]),
                    startPoint: .zero, endPoint: CGPoint(x: size.width * 0.8, y: size.height)
                ))
                let glows: [(Color, Double, Double, Double)] = [
                    (Color(red: 0.64, green: 0.31, blue: 0.13), 0.17 + 0.10 * sin(phase), 0.12 + 0.11 * cos(phase), 0.65),
                    (Color(red: 0.09, green: 0.18, blue: 0.33), 0.67 + 0.12 * sin(phase + 1), 0.09 + 0.12 * cos(phase), 0.55),
                    (Color(red: 0.22, green: 0.23, blue: 0.29), 0.88 + 0.08 * cos(phase), 0.84 + 0.10 * sin(phase), 0.46)
                ]
                for (color, x, y, radius) in glows {
                    context.fill(bounds, with: .radialGradient(
                        Gradient(colors: [color.opacity(0.72), color.opacity(0)]),
                        center: CGPoint(x: x * size.width, y: y * size.height),
                        startRadius: 0, endRadius: radius * size.width
                    ))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

private struct SteamQR: View {
    let rows: [[Bool]]

    var body: some View {
        Canvas { context, size in
            let cell = floor(min(size.width, size.height) / CGFloat(rows.count))
            let offset = floor((size.width - CGFloat(rows.count) * cell) / 2)
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
            var modules = Path()
            for (y, row) in rows.enumerated() {
                for (x, dark) in row.enumerated() where dark {
                    modules.addRect(CGRect(x: offset + CGFloat(x) * cell, y: offset + CGFloat(y) * cell,
                                           width: cell, height: cell))
                }
            }
            context.fill(modules, with: .color(.black))
        }
        .accessibilityLabel("Steam sign-in QR code")
    }
}

private struct Backdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> TransparentBackdrop { TransparentBackdrop() }
    func updateNSView(_ view: TransparentBackdrop, context: Context) {}
}

private final class TransparentBackdrop: NSVisualEffectView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        DispatchQueue.main.async { [weak self] in
            guard let window = self?.window else { return }
            if !window.styleMask.contains(.fullSizeContentView) { window.styleMask.insert(.fullSizeContentView) }
            window.titlebarAppearsTransparent = true
            window.isOpaque = false
            window.backgroundColor = .clear
            window.titlebarSeparatorStyle = .none
        }
    }
}
