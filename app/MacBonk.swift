import AppKit
import Combine
import Security
import SwiftUI

private enum DisplayPreset: String, CaseIterable, Identifiable {
    case game, window720, window1080, fullscreen
    var id: Self { self }

    var name: String {
        switch self {
        case .game: "Game settings"
        case .window720: "720p window"
        case .window1080: "1080p window"
        case .fullscreen: "Full screen"
        }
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
    @Published private(set) var operation: String?
    @Published private(set) var phase = ""
    @Published private(set) var message = ""
    @Published private(set) var qrRows: [[Bool]] = []
    @Published private(set) var downloadProgress: Double?
    @Published private(set) var cloudAuthorized = false
    @Published private var cloudAccount = SteamCloudKeychain.load()
    @Published private(set) var conflict: SteamCloudConflict?
    @Published private(set) var canPlayOffline = false

    private let files = FileManager.default
    private var process: Process?
    private var control: URL?
    private var outputTask: Task<Void, Never>?
    private var pendingQR: SteamQRMatrix?
    private var accessDenied = false
    private var cancelling = false
    private var cloudResult: String?
    private var signedInAccount: SteamCloudAccount?
    private var readSnapshot: String?
    private var queuedPlay: (display: DisplayPreset, hud: Bool)?
    private var syncAfterPlay = false

    var steamUsername: String? { cloudAccount?.Username }
    var lastSync: Date? { cloudAccount?.LastSync }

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
        guard isRuntime(candidate) else {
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
        start("download", arguments: [downloadedGame.path])
    }

    func signIn() {
        start("cloud-login", arguments: [cloudSaves.path])
    }

    func signOut() {
        guard process == nil else { return }
        guard SteamCloudKeychain.remove() else {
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

    func resolveConflict(useMac: Bool) {
        guard let conflict, var account = cloudAccount else { return }
        account.LocalSnapshot = conflict.LocalSnapshot
        account.RemoteSnapshot = conflict.RemoteSnapshot
        self.conflict = nil
        start(useMac ? "cloud-push" : "cloud-pull", arguments: [cloudSaves.path], credentials: account)
    }

    func play(display: DisplayPreset, hud: Bool) {
        guard process == nil else { return }
        if cloudAccount != nil {
            queuedPlay = (display, hud)
            syncProgress()
        } else {
            launchGame(display: display, hud: hud, followedBySync: false)
        }
    }

    func playOffline() {
        guard let queuedPlay else { return }
        self.queuedPlay = nil
        conflict = nil
        launchGame(display: queuedPlay.display, hud: queuedPlay.hud, followedBySync: false)
    }

    private func launchGame(display: DisplayPreset, hud: Bool, followedBySync: Bool) {
        guard let game else { return }
        syncAfterPlay = followedBySync
        let wine = runtime ?? cachedRuntime
        start("play", arguments: [
            game.path, wine.path, runtime == nil ? "download" : "reuse",
            gamePrefix.path
        ], environment: ["MACBONK_DISPLAY": display.rawValue, "MACBONK_METAL_HUD": hud ? "1" : "0"])
    }

    private func start(_ action: String, arguments: [String], environment: [String: String] = [:],
                       credentials: SteamCloudAccount? = nil) {
        guard process == nil, let helper = Bundle.main.url(forResource: "session", withExtension: nil) else {
            return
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
        let directory = files.temporaryDirectory.appending(path: "Macbonk-\(UUID().uuidString)")
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                      attributes: [.posixPermissions: 0o700])
            let worker = Process()
            worker.executableURL = helper
            worker.arguments = [action, directory.path, String(ProcessInfo.processInfo.processIdentifier)] + arguments
            worker.environment = ProcessInfo.processInfo.environment.merging(environment) { _, override in override }
            let input = credentials == nil ? nil : Pipe()
            if let input { worker.standardInput = input }
            else { worker.standardInput = FileHandle.nullDevice }
            worker.standardError = FileHandle.nullDevice
            let output = Pipe()
            worker.standardOutput = action != "play" ? output : FileHandle.nullDevice
            worker.terminationHandler = { [weak self] worker in
                let status = worker.terminationStatus
                Task { @MainActor in
                    guard let self else { return }
                    await self.outputTask?.value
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
                if let data = try? JSONEncoder().encode(credentials) {
                    try? writer.write(contentsOf: data + Data([0x0A]))
                }
            }
            if action != "play" {
                outputTask = Task { @MainActor [weak self] in
                    // Discard the upstream log. Only QR modules and recognized progress reach the UI.
                    do {
                        for try await line in output.fileHandleForReading.bytes.lines {
                            self?.receiveHelperLine(line)
                        }
                    } catch {
                        // The helper exit status handles failed or cancelled downloads.
                    }
                }
            }
        } catch {
            try? files.removeItem(at: directory)
            phase = ""
            message = error.localizedDescription
        }
    }

    private func receiveHelperLine(_ line: String) {
        guard !cancelling else { return }
        if line.hasPrefix("cloud:account:") {
            if operation == "cloud-login" {
                signedInAccount = decodeLine(line, prefix: "cloud:account:", as: SteamCloudAccount.self)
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
            if line == "cloud:authorized" { cloudAuthorized = true }
            else { cloudResult = line }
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
            return
        }
        if line.contains("licenses for account!") || line.hasPrefix("Downloading depot ")
            || line.hasPrefix("Success! Next time") {
            clearQR()
            downloadProgress = downloadProgress ?? 0
        }
        if line.contains("is not available from this account") || line.contains("does not have access")
            || line.hasPrefix("Insufficient privileges") {
            accessDenied = true
        }
        if let percent = line.firstIndex(of: "%"),
           let value = Double(line[..<percent].trimmingCharacters(in: .whitespaces)),
           (0...100).contains(value) {
            clearQR()
            downloadProgress = max(downloadProgress ?? 0, value / 100)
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
        if ["installing", "cancelled", "failed", "downloaded", "cleanup-failed"].contains(state) {
            clearQR()
        }
    }

    private func finish(_ action: String, directory: URL, failed: Bool) {
        refresh()
        let completed = !failed && phase == "finished"
        if phase == "cleanup-failed" {
            message = "The private volume couldn’t be ejected. Eject Macbonk Steam Session in Finder."
        } else {
            try? files.removeItem(at: directory)
            if phase == "invalid-runtime" {
                message = "Choose a signed arm64 MetalSharp Wine build with CrossArch and Mullion."
            } else if action.hasPrefix("cloud-"), phase != "cancelled" {
                message = cloudMessage()
            } else if accessDenied {
                message = "This Steam account couldn’t access Megabonk. Buy it on Steam or scan again with an account that owns it."
            } else if failed && phase != "cancelled" {
                message = action == "download"
                    ? "Megabonk couldn’t be downloaded. Check your connection and try again."
                    : "Megabonk couldn’t start. Check MetalSharp Wine and try again."
            }
        }
        clearQR()
        downloadProgress = nil
        process = nil
        control = nil
        operation = nil
        outputTask = nil
        if action == "download" || !failed { discover() }
        if action == "play" {
            let shouldSync = syncAfterPlay
            syncAfterPlay = false
            if completed && shouldSync { syncProgress() }
        } else if action == "cloud-login", completed, let account = signedInAccount {
            signedInAccount = nil
            guard SteamCloudKeychain.save(account) else {
                message = "Steam sign-in succeeded, but Macbonk couldn’t save it in Keychain."
                return
            }
            cloudAccount = account
            if game != nil { syncProgress() }
        } else if action.hasPrefix("cloud-") {
            if cloudResult == "cloud:sign-in-required" {
                if SteamCloudKeychain.remove() { cloudAccount = nil }
            } else if completed, let readSnapshot, var account = cloudAccount {
                account.Snapshot = readSnapshot
                account.LastSync = .now
                if SteamCloudKeychain.save(account) { cloudAccount = account }
                else { message = "Progress synced. Macbonk couldn’t update the sync record in Keychain." }
            }
            if completed, let queuedPlay {
                self.queuedPlay = nil
                launchGame(display: queuedPlay.display, hud: queuedPlay.hud, followedBySync: true)
            } else if queuedPlay != nil {
                canPlayOffline = true
            }
        }
    }

    func stop() {
        guard let control, operation != "play" || phase == "runtime" else { return }
        cancelling = true
        clearQR()
        try? Data().write(to: control.appending(path: "stop"), options: .atomic)
    }

    private func cloudMessage() -> String {
        switch cloudResult {
        case "cloud:signed-in": "Steam sign-in saved on this Mac."
        case "cloud:sign-in-required": "Your Steam sign-in expired. Sign in again to sync."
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
            LauncherView().frame(width: 485)
        }
        .windowResizability(.contentSize)
    }
}

private struct LauncherView: View {
    @StateObject private var session = GameSession()
    @StateObject private var updater = ReleaseUpdater()
    @AppStorage("displayPreset") private var display = DisplayPreset.game
    @AppStorage("showMetalHUD") private var showHUD = false
    @State private var showConflict = false
    private let timer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 60, height: 60)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Macbonk").font(.largeTitle.weight(.semibold))
                    Text("Megabonk with CrossArch and Mullion").foregroundStyle(.secondary)
                }
            }

            GroupBox("Megabonk") {
                VStack(alignment: .leading, spacing: 10) {
                    Text(status).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !session.qrRows.isEmpty {
                        SteamQR(rows: session.qrRows).frame(width: 220, height: 220)
                            .frame(maxWidth: .infinity)
                    }
                    if let progress = session.downloadProgress, session.operation == "download" {
                        ProgressView(value: progress)
                    }
                    HStack {
                        if let operation = session.operation, operation != "play" || session.phase == "runtime" {
                            Button("Cancel", action: session.stop)
                        } else if session.operation == nil, session.game != nil {
                            Button("Play") { session.play(display: display, hud: showHUD) }
                                .buttonStyle(.borderedProminent)
                            if session.canPlayOffline {
                                Button("Play Offline", action: session.playOffline)
                            }
                        } else if session.operation == nil {
                            Button("Download Megabonk", action: session.download)
                                .buttonStyle(.borderedProminent)
                            Link("Steam Store", destination: URL(string: "https://store.steampowered.com/app/3405340/")!)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(updater.isInstalling)

            if !session.message.isEmpty {
                Text(session.message).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            GroupBox("Steam Cloud") {
                VStack(alignment: .leading, spacing: 8) {
                    if let username = session.steamUsername {
                        Text("Signed in as \(username)")
                        Text(session.lastSync.map { "Last sync \($0.formatted(date: .abbreviated, time: .shortened))" }
                            ?? "No completed sync yet")
                            .font(.footnote).foregroundStyle(.secondary)
                        HStack {
                            Button("Sync Progress", action: session.syncProgress)
                                .disabled(session.game == nil)
                            Button("Log Out", action: session.signOut)
                        }
                    } else {
                        Button("Sign In with Steam", action: session.signIn)
                        Text("Remember sign-in in Keychain and sync saves when you play.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .disabled(session.operation != nil || updater.isInstalling)
            }

            GroupBox("MetalSharp Wine") {
                HStack {
                    let path = session.runtime?.path
                    Text(path ?? "Downloaded when you first play · 1.63 GB")
                        .foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .help(path ?? "Download when you first play")
                    Spacer()
                    if path != nil {
                        Button("Use Default", action: session.useDefaultRuntime)
                    }
                    Button("Locate…", action: session.locateRuntime)
                }
                .disabled(session.operation != nil || updater.isInstalling)
            }

            GroupBox("Graphics") {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Display", selection: $display) {
                        ForEach(DisplayPreset.allCases) { preset in Text(preset.name).tag(preset) }
                    }
                    .help("Applies the next time Megabonk starts.")
                    Toggle("Show Metal performance HUD", isOn: $showHUD)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            VStack(alignment: .leading, spacing: 6) {
                if let message = updater.message {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("Check for Updates") { updater.check() }
                        .disabled(updater.isChecking || updater.isInstalling)
                    if updater.isChecking || updater.isInstalling {
                        ProgressView().controlSize(.small)
                    }
                    Spacer()
                    if updater.failed {
                        Link("GitHub Release", destination: MacbonkRelease.releasePage)
                            .font(.footnote)
                    }
                    if updater.release != nil {
                        Button("Update and Relaunch", action: updater.install)
                            .disabled(session.operation != nil || showConflict
                                      || updater.isChecking || updater.isInstalling)
                            .help("Available while Megabonk and Steam Cloud are idle.")
                    }
                }
            }
        }
        .padding(24)
        .onAppear {
            session.discover()
            updater.checkOnLaunch()
        }
        .onReceive(timer) { _ in session.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            session.stop()
        }
        .onChange(of: session.conflict != nil && session.operation == nil) { _, visible in
            showConflict = visible
        }
        .alert("Choose which Megabonk save to keep", isPresented: $showConflict, presenting: session.conflict) { conflict in
            Button("Keep Mac Save") { session.resolveConflict(useMac: true) }
            if conflict.RemoteSnapshot != nil {
                Button("Keep Steam Cloud Save") { session.resolveConflict(useMac: false) }
            }
            Button("Cancel", role: .cancel) { }
        } message: { conflict in
            let local = Date(timeIntervalSince1970: conflict.Local).formatted(date: .abbreviated, time: .shortened)
            let cloud = conflict.Remote.map {
                Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .shortened)
            } ?? "Missing"
            Text("Mac save: \(local)\nSteam Cloud: \(cloud)\nMacbonk backs up the save it replaces.")
        }
    }

    private var status: String {
        if let operation = session.operation, operation.hasPrefix("cloud-") {
            if !session.qrRows.isEmpty { return "Scan this QR code with the Steam mobile app and approve sign-in." }
            if session.cloudAuthorized { return "Checking Megabonk progress…" }
            return "Connecting to Steam Cloud…"
        }
        if session.operation == "download" {
            if session.phase == "installing" { return "Installing Megabonk…" }
            if session.downloadProgress != nil { return "Downloading Megabonk…" }
            if !session.qrRows.isEmpty { return "Scan this QR code with the Steam mobile app and approve the sign-in." }
            return "Connecting to Steam for a sign-in code…"
        }
        if session.operation == "play" {
            switch session.phase {
            case "runtime": return "Downloading MetalSharp Wine…"
            case "playing": return "Megabonk is running."
            default: return "Preparing MetalSharp Wine…"
            }
        }
        return session.game == nil
            ? "Download the Windows edition from your Steam account using the Steam mobile app."
            : "Megabonk is ready to play."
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
