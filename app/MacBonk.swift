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

private enum GameResolution: String, CaseIterable, Identifiable {
    case game, hd = "720p", fullHD = "1080p"
    var id: Self { self }

    var name: String {
        switch self {
        case .game: "Game settings"
        case .hd: "1280 × 720"
        case .fullHD: "1920 × 1080"
        }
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
    @Published private(set) var gameVersion: String?
    @Published private(set) var operation: String?
    @Published private(set) var phase = ""
    @Published private(set) var message = ""
    @Published private(set) var qrRows: [[Bool]] = []
    @Published private(set) var downloadProgress: Double?
    @Published private(set) var runtimeBytes: Int64 = 0
    @Published private(set) var cancelling = false
    @Published private(set) var cloudAuthorized = false
    @Published private var cloudAccount = SteamCloudKeychain.load()
    @Published private(set) var conflict: SteamCloudConflict?
    @Published private(set) var canPlayOffline = false
    @Published private(set) var gameUpdateMessage: String?
    @Published private(set) var canUpdateGame = false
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
    private var latestGameManifest: UInt64?

    var steamUsername: String? { cloudAccount?.Username }
    var lastSync: Date? { cloudAccount?.LastSync }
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

    func discover() {
        let candidates = [
            Bundle.main.bundleURL.appending(path: "Contents/Helpers/MetalSharp-Wine.app"),
            cachedRuntime,
            URL(fileURLWithPath: "/Applications/MetalSharp-Wine.app"),
            files.homeDirectoryForCurrentUser.appending(path: "Applications/MetalSharp-Wine.app")
        ]
        if runtime == nil { runtime = candidates.first(where: isRuntime) }
        let existingGames = [downloadedGame, support.appending(path: "GameFiles/common/Megabonk")]
        game = existingGames.first { directory in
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
        guard isRuntime(candidate) else {
            diagnostics.record(.runtimeInvalid, for: .runtimeSetup)
            message = "Choose the arm64 MetalSharp-Wine.app or its enclosing folder."
            return
        }
        runtime = candidate
        message = ""
    }

    func useDefaultRuntime() {
        runtime = files.fileExists(atPath: cachedRuntime.path) ? cachedRuntime : nil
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
        gameUpdateMessage = "Checking Steam for a Megabonk update…"
        canUpdateGame = false
        start("game-check", arguments: [game.path])
    }

    func updateGame() {
        guard let game, canUpdateGame else { return }
        gameUpdateMessage = nil
        start("update-game", arguments: [game.path], credentials: cloudAccount)
    }

    func signIn() {
        start("cloud-login", arguments: [cloudSaves.path])
    }

    func signOut() {
        guard process == nil else { return }
        guard SteamCloudKeychain.remove() else {
            diagnostics.begin(.steamSignIn, at: .keychain)
            diagnostics.record(.keychain, for: .steamSignIn)
            message = "Macbonk couldn’t remove the sign-in from Keychain."
            return
        }
        cloudAccount = nil
        conflict = nil
        queuedPlay = nil
        canPlayOffline = false
        message = "Signed out of Steam Cloud on this Mac."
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
        diagnostics.begin(activity)
        guard let helper = Bundle.main.url(forResource: "session", withExtension: nil) else {
            diagnostics.record(.helperStart, for: activity)
            message = "Macbonk couldn’t find the helper for this action."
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
            message = error.localizedDescription
        }
    }

    private func receiveHelperLine(_ line: String) {
        guard !cancelling, let activity = activeDiagnostic else { return }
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
                message = ""
            } else if action.hasPrefix("cloud-"), action != "cloud-login", phase != "cancelled" {
                message = cloudMessage()
            } else if accessDenied {
                message = "This Steam account couldn’t access Megabonk. Buy it on Steam or scan again with an account that owns it."
            } else if failed && phase != "cancelled" {
                switch action {
                case "download": message = "Megabonk couldn’t be downloaded. Check your connection and try again."
                case "update-game": message = "Megabonk couldn’t be updated. You can still play the installed copy."
                case "install-runtime": message = "MetalSharp Wine couldn’t be installed. Check your connection and available disk space."
                case "game-check": break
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
        if action == "download" || !failed { discover() }
        if action == "game-check" {
            if let game, let latestGameManifest, completed {
                let marker = game.appending(path: ".macbonk-steam-manifest")
                let installed = (try? String(contentsOf: marker, encoding: .utf8))
                    .flatMap { UInt64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                canUpdateGame = installed != latestGameManifest
                gameUpdateMessage = switch installed {
                case latestGameManifest: "Megabonk is up to date."
                case nil: "Installed Megabonk version is unknown. Update once to track its Steam version."
                default: "A Megabonk update is available."
                }
            } else {
                gameUpdateMessage = phase == "cancelled" ? nil : "Couldn’t check Steam for a Megabonk update."
            }
        } else if action == "update-game", !failed, phase == "downloaded" {
            canUpdateGame = false
            gameUpdateMessage = "Megabonk is up to date."
        }
        if action == "play" {
            let shouldSync = syncAfterPlay
            syncAfterPlay = false
            if completed && shouldSync { syncProgress() }
        } else if action == "cloud-login" {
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
                if game != nil { syncProgress() }
            }
        } else if action.hasPrefix("cloud-") {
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
                    message = "Progress synced. Macbonk couldn’t update the sync record in Keychain."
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
        case "cloud:changed": "Steam Cloud changed during the transfer. Check the other device and try again."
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
    var body: some Scene {
        Window("Macbonk", id: "launcher") {
            LauncherView()
        }
        .windowResizability(.contentSize)
    }
}

private struct LauncherView: View {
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
    private let controlsWidth: CGFloat = 465

    init() {
        let diagnostics = LauncherDiagnostics()
        _diagnostics = StateObject(wrappedValue: diagnostics)
        _session = StateObject(wrappedValue: GameSession(diagnostics: diagnostics))
        _updater = StateObject(wrappedValue: ReleaseUpdater(diagnostics: diagnostics))
    }

    private var busy: Bool { session.operation != nil || updater.isInstalling }
    private var hasSettingsStatus: Bool {
        !session.message.isEmpty || session.gameUpdateMessage != nil || updater.message != nil
            || session.operation?.hasPrefix("cloud-") == true
    }
    private var runtimeTransfer: Bool {
        session.operation == "install-runtime" || session.phase == "runtime"
            || session.phase == "installing-runtime"
    }
    private var needsSetup: Bool {
        session.game == nil || session.runtime == nil || session.downloadingGame || runtimeTransfer
    }
    private var versionLine: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let macbonk = "Macbonk v\(version)"
        return session.gameVersion.map { "Megabonk v\($0) · \(macbonk)" } ?? macbonk
    }

    var body: some View {
        HStack(spacing: 30) {
            VStack(spacing: 18) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 277, height: 277)
                    .shadow(color: .black.opacity(0.5), radius: 18, y: 9)
                    .accessibilityHidden(true)
                account
            }
            .padding(.horizontal, 20)
            .frame(width: 352)
            .frame(maxHeight: .infinity)
            .background(.black.opacity(0.12), in: RoundedRectangle(cornerRadius: 17))
            .overlay { RoundedRectangle(cornerRadius: 17).strokeBorder(.white.opacity(0.09)) }

            VStack(alignment: .leading, spacing: 16) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if showSettings {
                            settings
                        } else if session.downloadingGame, !session.qrRows.isEmpty {
                            downloadQR
                        } else {
                            graphics
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 4)
                }
                if !showSettings {
                    Divider()
                    play
                }
                Divider()
                footer
            }
            .frame(width: controlsWidth)
        }
        .padding(24)
        .frame(width: 895, height: 560)
        .background { LauncherGradient().ignoresSafeArea() }
        .preferredColorScheme(.dark)
        .onAppear {
            migrateDisplaySettings()
            session.discover()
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
        .onChange(of: session.downloadingGame) { _, downloading in
            if downloading { openSetup() }
        }
        .sheet(isPresented: Binding(get: { !session.downloadingGame && !session.qrRows.isEmpty }, set: { _ in })) {
            VStack(spacing: 16) {
                Text("Sign In with Steam").font(.title2.weight(.semibold))
                Text("Scan this code with the Steam mobile app and approve sign-in.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                SteamQR(rows: session.qrRows).frame(width: 228, height: 228)
                Button("Cancel", action: session.stop).keyboardShortcut(.cancelAction)
            }
            .padding(24)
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
        VStack(spacing: 4) {
            if let username = session.steamUsername {
                Text("Signed in as \(username)").font(.system(size: 15, weight: .semibold))
                Text(session.lastSync.map { "Last sync \($0.formatted(date: .abbreviated, time: .shortened))" }
                     ?? "No completed sync yet")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            } else {
                Text("Signed out of Steam").font(.system(size: 15, weight: .semibold))
                Text("Sign in to sync progress").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Text(versionLine).font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }

    private var graphics: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Graphics").font(.title2.weight(.semibold))
            HStack(spacing: 16) {
                LauncherPicker(title: "Resolution", options: GameResolution.allCases,
                               selection: $resolution, name: \.name,
                               overrideLabel: displayMode == .fullscreen ? "Native" : nil)
                    .disabled(displayMode == .fullscreen)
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
            } else if needsSetup {
                Button(action: openSetup) {
                    Label("Set Up Megabonk", systemImage: "gearshape")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 31)
                }
                .buttonStyle(PlayButtonStyle())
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
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Settings").font(.title2.weight(.semibold))
                Spacer()
                Button("Done") { showSettings = false }
            }
            if hasSettingsStatus {
                settingsSection("Status") {
                    notices
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.black.opacity(0.20), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            settingsSection("Setup") { setup }
            settingsSection("Graphics") {
                HStack {
                    Text("Metal performance HUD")
                    Spacer()
                    Toggle("Metal performance HUD", isOn: $showHUD)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                .padding(12)
                .background(.black.opacity(0.20), in: RoundedRectangle(cornerRadius: 10))
                .help("Show the Metal performance overlay when the game runs.")
            }
            settingsSection("Support") { bugReportSettings }
        }
    }

    private func settingsSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            content()
        }
    }

    private var bugReportSettings: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                Toggle("Include diagnostics", isOn: $includeDiagnostics)
                    .toggleStyle(.checkbox)
                Spacer()
                Button("Report a Bug") {
                    openURL(MacbonkBugReport.url(
                        diagnostics: includeDiagnostics ? diagnostics.report() : nil
                    ))
                }
                .buttonStyle(.bordered)
            }
            Text(diagnostics.report() == nil
                 ? "No issues recorded to include."
                 : "Includes anonymous stages and error categories for recorded issues.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(.black.opacity(0.20), in: RoundedRectangle(cornerRadius: 10))
    }

    private func openSetup() {
        showSettings = true
    }

    private var downloadQR: some View {
        HStack(alignment: .center, spacing: 16) {
            SteamQR(rows: session.qrRows).frame(width: 180, height: 180)
            VStack(alignment: .leading, spacing: 10) {
                Text("Approve the Steam download").font(.headline)
                Text("Scan this code with the Steam mobile app and approve sign-in.")
                    .foregroundStyle(.secondary)
                Button("Cancel", action: session.stop).disabled(!session.canCancel)
            }
        }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 10) {
            setupCard("MetalSharp Wine", status: runtimeStatus, color: runtimeStatusColor) {
                if runtimeTransfer {
                    location(session.runtimeInstallFolder)
                    if session.phase == "runtime" {
                        let count = session.runtimeBytes
                        let total = session.runtimeDownloadSize
                        transferProgress(value: Double(count) / Double(total), label: "MetalSharp Wine",
                                         detail: "\(Self.byteCount(count)) of \(Self.byteCount(total))")
                    } else {
                        transferProgress(value: nil, label: "MetalSharp Wine",
                                         detail: session.phase == "installing-runtime" ? "Verifying and installing…" : "Preparing download…")
                    }
                } else if let runtime = session.runtime {
                    location(runtime)
                    HStack {
                        Button("Locate…", action: session.locateRuntime)
                        Button("Use Default", action: session.useDefaultRuntime)
                    }
                    .disabled(busy)
                } else {
                    Text("Choose an existing installation or download MetalSharp Wine.")
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Locate…", action: session.locateRuntime)
                        Button("Download MetalSharp Wine", action: session.downloadRuntime)
                            .buttonStyle(.borderedProminent)
                    }
                    .disabled(busy)
                }
            }
            setupCard("Megabonk", status: gameStatus, color: gameStatusColor) {
                if session.downloadingGame, !session.qrRows.isEmpty {
                    downloadQR
                } else if session.downloadingGame {
                    let progress = session.phase == "installing" ? nil : session.downloadProgress
                    transferProgress(value: progress, label: "Megabonk", detail: gameTransferDetail)
                } else if session.game == nil {
                    Text(session.steamUsername == nil
                         ? "Sign in to Steam to start the download."
                         : "Downloads use your saved Steam sign-in.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Download Megabonk", action: session.download).disabled(busy)
                        Link("Steam Store", destination: URL(string: "https://store.steampowered.com/app/3405340/")!)
                    }
                } else if session.runtime == nil {
                    Text("Ready to play once MetalSharp Wine is installed.")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func setupCard<Content: View>(_ title: String, status: String, color: Color,
                                          @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Text(status).font(.callout.weight(.semibold)).foregroundStyle(color)
            }
            content()
        }
        .padding(14)
        .background(.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 11))
        .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(.white.opacity(0.09)).allowsHitTesting(false) }
    }

    private func location(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Install location").font(.caption).foregroundStyle(.secondary)
            Text((url.path as NSString).abbreviatingWithTildeInPath)
                .font(.callout)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(url.path)
        }
    }

    private func transferProgress(value: Double?, label: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Group {
                if let value { ProgressView(value: value) }
                else { ProgressView() }
            }
            .accessibilityLabel(label)
            HStack {
                Text(session.cancelling ? "Cancelling…" : detail).font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", action: session.stop).disabled(!session.canCancel)
            }
        }
    }

    private var runtimeStatus: String {
        if runtimeTransfer { return session.phase == "installing-runtime" ? "Installing" : "Downloading" }
        if session.phase == "invalid-runtime" { return "Validation failed" }
        return session.runtime == nil ? "Not found" : "Ready"
    }
    private var runtimeStatusColor: Color {
        if runtimeTransfer { return .cyan }
        if session.phase == "invalid-runtime" { return .orange }
        return session.runtime == nil ? .orange : .mint
    }
    private var gameStatus: String {
        if session.downloadingGame {
            if session.phase == "installing" { return "Installing" }
            if session.downloadProgress != nil { return "Downloading from Steam" }
            return "Connecting to Steam"
        }
        return session.game == nil ? "Not installed" : "Installed"
    }
    private var gameStatusColor: Color {
        if session.downloadingGame { return .cyan }
        return session.game == nil ? .secondary : .mint
    }
    private var gameTransferDetail: String {
        if session.phase == "installing" { return "Installing Megabonk…" }
        if let progress = session.downloadProgress {
            return progress.formatted(.percent.precision(.fractionLength(0))) + " downloaded"
        }
        return session.downloadPrompt
    }

    private var notices: some View {
        VStack(alignment: .leading, spacing: 8) {
            if session.operation?.hasPrefix("cloud-") == true {
                HStack {
                    Text(session.cloudAuthorized ? "Checking Steam Cloud progress…" : "Connecting to Steam Cloud…")
                    Spacer()
                    Button("Cancel", action: session.stop).disabled(!session.canCancel)
                }
            }
            if !session.message.isEmpty {
                Text(session.message)
            }
            if let message = updater.message {
                HStack {
                    Text(message)
                    Spacer()
                    if updater.isInstalling {
                        ProgressView().controlSize(.small)
                    } else if updater.release != nil {
                        Button("Update and Relaunch", action: updater.install)
                            .disabled(busy || showConflict || updater.isChecking)
                    }
                    if updater.failed {
                        Link("GitHub Release", destination: MacbonkRelease.releasePage)
                    }
                }
            }
            if let message = session.gameUpdateMessage {
                HStack {
                    Text(message)
                    Spacer()
                    if session.canUpdateGame {
                        Button("Update Megabonk", action: session.updateGame)
                            .disabled(busy || showConflict)
                    }
                }
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    private var footer: some View {
        HStack(spacing: 0) {
            footerButton(updater.release == nil ? "Check for Updates" : "Update Available",
                         icon: "arrow.down.circle", width: 190) {
                showSettings = true
                if updater.release == nil {
                    updater.check()
                    session.checkForGameUpdate()
                }
            }
            .disabled(busy || updater.isChecking || showConflict)
            footerDivider
            if session.steamUsername != nil {
                footerButton("Re-sync", icon: "arrow.clockwise", action: session.syncProgress)
                    .disabled(busy || session.game == nil)
                footerDivider
                footerButton("Log Out", icon: "rectangle.portrait.and.arrow.right", action: session.signOut)
                    .disabled(busy)
            } else {
                footerButton("Sign In with Steam", icon: "qrcode", action: session.signIn)
                    .disabled(busy)
            }
            footerDivider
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
        .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(.white.opacity(0.1)).allowsHitTesting(false) }
    }

    private var footerDivider: some View {
        Divider().frame(height: 24)
    }

    private func footerButton(_ title: String, icon: String, width: CGFloat? = nil,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 13, weight: .medium))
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
    var overrideLabel: String? = nil
    @State private var isOpen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).foregroundStyle(.secondary)
            Button {
                isOpen.toggle()
            } label: {
                HStack {
                    Text(overrideLabel ?? selection[keyPath: name])
                    Spacer()
                    Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .frame(height: 38)
                .frame(maxWidth: .infinity)
                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.12)) }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(overrideLabel ?? selection[keyPath: name])
            .popover(isPresented: $isOpen, arrowEdge: .bottom) {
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
                .frame(minWidth: 180)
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
            .background(
                isEnabled ? Color.blue.opacity(configuration.isPressed ? 0.72 : 1) : .white.opacity(0.09),
                in: RoundedRectangle(cornerRadius: 10)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10))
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
                    (Color(red: 0.26, green: 0.33, blue: 0.49), 0.67 + 0.12 * sin(phase + 1), 0.09 + 0.12 * cos(phase), 0.55),
                    (Color(red: 0.40, green: 0.34, blue: 0.20), 0.88 + 0.08 * cos(phase), 0.84 + 0.10 * sin(phase), 0.46)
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
