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

@MainActor
private final class SteamSession: ObservableObject {
    @Published private(set) var phase = "preparing"
    @Published private(set) var installed = false
    @Published private(set) var message = ""

    private let files = FileManager.default
    private var control: URL?
    private var supervisor: Process?
    private var request: Process?
    private var initialized = false

    private var support: URL {
        files.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/MacBonk")
    }

    private var runtime: URL {
        let bundled = Bundle.main.bundleURL.appending(path: "Contents/Helpers/MetalSharp-Wine.app")
        let cached = support.appending(path: "Runtime-17.0/MetalSharp-Wine.app")
        let candidates = [
            bundled,
            cached,
            URL(fileURLWithPath: "/Applications/MetalSharp-Wine.app"),
            files.homeDirectoryForCurrentUser.appending(path: "Applications/MetalSharp-Wine.app")
        ]
        return candidates.first {
            let executable = $0.appending(path: "Contents/MacOS/wine")
            return files.isExecutableFile(atPath: executable.path)
                && Bundle(url: $0)?.infoDictionary?["CFBundleShortVersionString"] as? String == "17.0"
        } ?? cached
    }

    func startIfNeeded() {
        guard !initialized else { return }
        initialized = true
        start()
    }

    func start() {
        guard supervisor == nil, let helper = Bundle.main.url(forResource: "steam-session", withExtension: nil) else {
            return
        }
        phase = "preparing"
        message = ""
        let directory = files.temporaryDirectory.appending(path: "MacBonkSession-\(UUID().uuidString)")
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                      attributes: [.posixPermissions: 0o700])
            control = directory
            let process = Process()
            process.executableURL = helper
            process.arguments = ["start", directory.path, runtime.path,
                                 String(ProcessInfo.processInfo.processIdentifier),
                                 support.appending(path: "GameFiles").path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { [weak self] process in
                let exitCode = process.terminationStatus
                Task { @MainActor in
                    guard let self else { return }
                    self.supervisor = nil
                    self.refresh()
                    if exitCode != 0 && self.phase != "cleanup-failed" { self.phase = "failed" }
                }
            }
            try process.run()
            supervisor = process
        } catch {
            phase = "failed"
            message = error.localizedDescription
        }
    }

    func refresh() {
        guard let control else { return }
        if let value = try? String(contentsOf: control.appending(path: "phase"), encoding: .utf8) {
            let state = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if phase != state { phase = state }
        }
        let steamapps = control.appending(path: "volume/prefix/drive_c/Program Files (x86)/Steam/steamapps")
        let found = phase == "ready"
            && files.fileExists(atPath: steamapps.appending(path: "appmanifest_3405340.acf").path)
            && files.fileExists(atPath: steamapps.appending(path: "common/Megabonk/Megabonk.exe").path)
        if installed != found { installed = found }
    }

    func stop() {
        guard let control, supervisor != nil else { return }
        try? Data().write(to: control.appending(path: "stop"), options: .atomic)
    }

    func perform(_ action: String, display: DisplayPreset = .game, hud: Bool = false) {
        refresh()
        guard phase == "ready", let control, request?.isRunning != true,
              let helper = Bundle.main.url(forResource: "steam-session", withExtension: nil) else { return }
        message = ""
        let process = Process()
        process.executableURL = helper
        process.arguments = [action, control.path, runtime.path]
        var environment = ProcessInfo.processInfo.environment
        environment["MACBONK_DISPLAY"] = display.rawValue
        environment["MACBONK_METAL_HUD"] = hud ? "1" : "0"
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] process in
            let exitCode = process.terminationStatus
            Task { @MainActor in
                guard let self else { return }
                self.refresh()
                if exitCode != 0 { self.message = "Steam couldn’t open this action. Open Steam and try again." }
            }
        }
        do {
            try process.run()
            request = process
        } catch {
            message = error.localizedDescription
        }
    }
}

@main
struct MacBonkApp: App {
    var body: some Scene {
        Window("MacBonk", id: "launcher") {
            LauncherView().frame(width: 485)
        }
        .windowResizability(.contentSize)
    }
}

private struct LauncherView: View {
    @StateObject private var session = SteamSession()
    @AppStorage("displayPreset") private var display = DisplayPreset.game
    @AppStorage("showMetalHUD") private var showHUD = false
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 60, height: 60)
                VStack(alignment: .leading, spacing: 2) {
                    Text("MacBonk").font(.largeTitle.weight(.semibold))
                    Text("Megabonk with CrossArch and Mullion").foregroundStyle(.secondary)
                }
            }

            GroupBox("Steam") {
                VStack(alignment: .leading, spacing: 9) {
                    Text(status).foregroundStyle(.secondary)
                    HStack {
                        if session.phase == "ready" {
                            Button("Open Steam") { session.perform("steam") }
                            Button("Refresh Library") { session.perform("library") }
                            Spacer()
                            if session.installed {
                                Button("Play") { session.perform("play", display: display, hud: showHUD) }
                                    .buttonStyle(.borderedProminent)
                            } else {
                                Button("Steam Store") { session.perform("store") }
                                Button("Install") { session.perform("install") }
                                    .buttonStyle(.borderedProminent)
                            }
                        } else if ["failed", "ended"].contains(session.phase) {
                            Button("Start Steam Session", action: session.start)
                                .buttonStyle(.borderedProminent)
                        } else if session.phase != "cleanup-failed" {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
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

            if !session.message.isEmpty {
                Text(session.message).font(.callout).foregroundStyle(.secondary)
            }

            HStack(alignment: .top) {
                Text("Sign in inside Steam. Quitting MacBonk ends the private Steam session.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                if session.phase == "ready" {
                    Button("End Session", action: session.stop)
                }
            }
        }
        .padding(24)
        .onAppear(perform: session.startIfNeeded)
        .onReceive(timer) { _ in session.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            session.stop()
        }
    }

    private var status: String {
        switch session.phase {
        case "runtime": "Downloading MetalSharp Wine. The first setup downloads about 1.6 GB."
        case "downloading": "Downloading Steam from Valve…"
        case "installing": "Setting up Windows Steam…"
        case "ready":
            session.installed
                ? "Megabonk is installed. Steam checks access when you play."
                : "Sign in to Steam, then choose Install. If Steam asks you to buy Megabonk, open the store and refresh afterward."
        case "failed": "Steam setup couldn’t finish. Check your connection and available disk space, then try again."
        case "ended": "Steam session ended. Start a new session to sign in again."
        case "cleanup-failed": "The encrypted Steam volume couldn’t be ejected. Quit Steam and eject MacBonk Steam in Finder."
        default: "Preparing a private Steam session…"
        }
    }
}
