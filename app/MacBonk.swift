import AppKit
import Combine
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

@MainActor
private final class GameSession: ObservableObject {
    @Published private(set) var runtime: URL?
    @Published private(set) var game: URL?
    @Published private(set) var operation: String?
    @Published private(set) var phase = ""
    @Published private(set) var message = ""
    @Published private(set) var qrRows: [[Bool]] = []
    @Published private(set) var downloadProgress: Double?

    private let files = FileManager.default
    private var process: Process?
    private var control: URL?
    private var outputTask: Task<Void, Never>?
    private var pendingQR: SteamQRMatrix?
    private var accessDenied = false
    private var cancelling = false

    private var support: URL {
        files.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/MacBonk")
    }

    private var cachedRuntime: URL { support.appending(path: "Runtime-17.0/MetalSharp-Wine.app") }
    private var downloadedGame: URL { support.appending(path: "GameFiles/Megabonk") }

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

    func play(display: DisplayPreset, hud: Bool) {
        guard let game else { return }
        let wine = runtime ?? cachedRuntime
        start("play", arguments: [
            game.path, wine.path, runtime == nil ? "download" : "reuse",
            support.appending(path: "GamePrefix").path
        ], environment: ["MACBONK_DISPLAY": display.rawValue, "MACBONK_METAL_HUD": hud ? "1" : "0"])
    }

    private func start(_ action: String, arguments: [String], environment: [String: String] = [:]) {
        guard process == nil, let helper = Bundle.main.url(forResource: "session", withExtension: nil) else {
            return
        }
        message = ""
        phase = "preparing"
        clearQR()
        accessDenied = false
        cancelling = false
        downloadProgress = nil
        let directory = files.temporaryDirectory.appending(path: "Macbonk-\(UUID().uuidString)")
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                      attributes: [.posixPermissions: 0o700])
            let worker = Process()
            worker.executableURL = helper
            worker.arguments = [action, directory.path, String(ProcessInfo.processInfo.processIdentifier)] + arguments
            worker.environment = ProcessInfo.processInfo.environment.merging(environment) { _, override in override }
            worker.standardInput = FileHandle.nullDevice
            worker.standardError = FileHandle.nullDevice
            let output = Pipe()
            worker.standardOutput = action == "download" ? output : FileHandle.nullDevice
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
            if action == "download" {
                outputTask = Task { @MainActor [weak self] in
                    // Discard the upstream log. Only QR modules and recognized progress reach the UI.
                    do {
                        for try await line in output.fileHandleForReading.bytes.lines {
                            self?.receiveDownloadLine(line)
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

    private func receiveDownloadLine(_ line: String) {
        guard !cancelling else { return }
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
        if phase == "cleanup-failed" {
            message = "The private download volume couldn’t be ejected. Eject Macbonk Download in Finder."
        } else {
            try? files.removeItem(at: directory)
            if phase == "invalid-runtime" {
                message = "Choose a signed arm64 MetalSharp Wine build with CrossArch and Mullion."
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
    }

    func stop() {
        guard let control, operation == "download" || phase == "runtime" else { return }
        cancelling = true
        clearQR()
        try? Data().write(to: control.appending(path: "stop"), options: .atomic)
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
    @AppStorage("displayPreset") private var display = DisplayPreset.game
    @AppStorage("showMetalHUD") private var showHUD = false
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
                        if session.operation == "download" || session.phase == "runtime" && session.operation != nil {
                            Button("Cancel", action: session.stop)
                        } else if session.operation == nil, session.game != nil {
                            Button("Play") { session.play(display: display, hud: showHUD) }
                                .buttonStyle(.borderedProminent)
                        } else if session.operation == nil {
                            Button("Download Megabonk", action: session.download)
                                .buttonStyle(.borderedProminent)
                            Link("Steam Store", destination: URL(string: "https://store.steampowered.com/app/3405340/")!)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !session.message.isEmpty {
                Text(session.message).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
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
                .disabled(session.operation != nil)
            }

            GroupBox("Graphics") {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Display", selection: $display) {
                        ForEach(DisplayPreset.allCases) { preset in Text(preset.name).tag(preset) }
                    }
                    Toggle("Show Metal performance HUD", isOn: $showHUD)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(24)
        .onAppear(perform: session.discover)
        .onReceive(timer) { _ in session.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            session.stop()
        }
    }

    private var status: String {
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
