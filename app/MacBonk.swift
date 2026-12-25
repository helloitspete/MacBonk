import AppKit
import SwiftUI
import UniformTypeIdentifiers

private let runtimeDownloads = URL(string: "https://github.com/metalsharp/MetalSharp-Wine/releases")!
private let setupGuide = URL(string: "https://github.com/helloitspete/MacBonk#setup-and-launch")!

private enum Action: String {
    case install = "install-steam"
    case steam
    case play

    var startingMessage: String {
        switch self {
        case .install: "Starting the Windows Steam installer…"
        case .steam: "Starting Steam. Sign in and install Megabonk in its default library."
        case .play: "Sending Megabonk’s launch request to Steam…"
        }
    }
}

@MainActor
private final class Launcher: ObservableObject {
    @Published private(set) var runtime: URL?
    @Published private(set) var steamInstalled = false
    @Published private(set) var gameInstalled = false
    @Published private(set) var message = ""
    @Published private(set) var lastLog: URL?
    @Published private(set) var active: [Action: Process] = [:]

    private let files = FileManager.default
    private let defaults = UserDefaults.standard
    private let environment = ProcessInfo.processInfo.environment

    private var prefix: URL {
        if let path = defaults.string(forKey: "winePrefix") ?? environment["MACBONK_PREFIX"] {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return files.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/MacBonk/prefix", directoryHint: .isDirectory)
    }

    func refresh() {
        let steam = prefix.appending(path: "drive_c/Program Files (x86)/Steam")
        let steamapps = steam.appending(path: "steamapps")
        steamInstalled = files.fileExists(atPath: steam.appending(path: "steam.exe").path)
        gameInstalled = steamInstalled
            && files.fileExists(atPath: steamapps.appending(path: "appmanifest_3405340.acf").path)
            && files.fileExists(atPath: steamapps.appending(path: "common/Megabonk/Megabonk.exe").path)

        let configured = defaults.string(forKey: "wineApp") ?? environment["MACBONK_WINE_APP"]
        let candidates: [String?] = [
            configured,
            "/Applications/MetalSharp-Wine.app",
            files.homeDirectoryForCurrentUser.appending(path: "Applications/MetalSharp-Wine.app").path
        ]
        runtime = candidates.compactMap { $0 }.map { URL(fileURLWithPath: $0) }.first { url in
            files.isExecutableFile(atPath: url.appending(path: "Contents/MacOS/wine").path)
        }
    }

    func chooseRuntime() {
        let panel = NSOpenPanel()
        panel.title = "Choose arm64 MetalSharp Wine"
        panel.allowedContentTypes = [.applicationBundle]
        if panel.runModal() == .OK, let url = panel.url {
            guard files.isExecutableFile(atPath: url.appending(path: "Contents/MacOS/wine").path) else {
                message = "Choose MetalSharp-Wine.app from the arm64 release."
                return
            }
            defaults.set(url.path, forKey: "wineApp")
            message = ""
            refresh()
        }
    }

    func choosePrefix() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Wine Prefix"
        panel.message = "Select the folder that contains the Windows drive_c directory."
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        if panel.runModal() == .OK, let url = panel.url {
            guard files.fileExists(atPath: url.appending(path: "drive_c").path) else {
                message = "The selected folder must contain a drive_c directory."
                return
            }
            defaults.set(url.path, forKey: "winePrefix")
            message = ""
            refresh()
        }
    }

    func useDefaultPrefix() {
        defaults.removeObject(forKey: "winePrefix")
        message = ""
        refresh()
    }

    func run(_ action: Action) {
        refresh()
        guard active[action] == nil, active[.install] == nil,
              let runtime, let script = Bundle.main.url(forResource: "macbonk", withExtension: nil) else {
            return
        }
        let directory = files.homeDirectoryForCurrentUser.appending(path: "Library/Logs/MacBonk")
        let log = directory.appending(path: "\(action.rawValue).log")
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data().write(to: log, options: .atomic)
            let output = try FileHandle(forWritingTo: log)
            let process = Process()
            process.executableURL = script
            process.arguments = [action.rawValue]
            var childEnvironment = environment
            childEnvironment["MACBONK_WINE_APP"] = runtime.path
            childEnvironment["MACBONK_PREFIX"] = prefix.path
            process.environment = childEnvironment
            process.standardOutput = output
            process.standardError = output
            process.terminationHandler = { [weak self] process in
                let code = process.terminationStatus
                try? output.close()
                Task { @MainActor in
                    guard let self else { return }
                    self.active.removeValue(forKey: action)
                    self.refresh()
                    if code != 0 {
                        self.lastLog = log
                        self.message = "The \(action.rawValue) command failed. Open the log for details."
                    } else if action == .install {
                        self.message = "Open Steam to sign in and install Megabonk."
                    } else if action == .play {
                        self.message = "Steam received the launch request."
                    }
                }
            }
            try process.run()
            active[action] = process
            lastLog = log
            message = action.startingMessage
        } catch {
            message = "Couldn’t start \(action.rawValue): \(error.localizedDescription)"
        }
    }
}

@main
struct MacBonkApp: App {
    var body: some Scene {
        Window("MacBonk", id: "launcher") {
            LauncherView()
                .frame(width: 480)
        }
        .windowResizability(.contentSize)
    }
}

private struct LauncherView: View {
    @StateObject private var launcher = Launcher()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("MacBonk").font(.largeTitle.weight(.semibold))
                Text("Megabonk with CrossArch and Mullion")
                    .foregroundStyle(.secondary)
            }

            GroupBox("MetalSharp Wine") {
                HStack {
                    Text(launcher.runtime?.lastPathComponent ?? "Install the arm64 runtime.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Choose App…", action: launcher.chooseRuntime)
                        .disabled(!launcher.active.isEmpty)
                    if launcher.runtime == nil {
                        Link("Download", destination: runtimeDownloads)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("Windows Steam") {
                HStack {
                    Text(launcher.steamInstalled ? "Steam is installed." : "Set up Windows Steam.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Menu("Wine Prefix") {
                        Button("Choose Existing…", action: launcher.choosePrefix)
                        Button("Use Default", action: launcher.useDefaultPrefix)
                    }
                    .fixedSize()
                    .disabled(!launcher.active.isEmpty)
                    if launcher.steamInstalled {
                        Button("Open Steam") { launcher.run(.steam) }
                            .disabled(launcher.runtime == nil || launcher.active[.steam] != nil || launcher.active[.install] != nil)
                    } else {
                        Button("Install Steam") { launcher.run(.install) }
                            .disabled(launcher.runtime == nil || launcher.active[.install] != nil)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("Megabonk") {
                HStack {
                    Text(launcher.gameInstalled ? "Installed in Steam’s default library." : "Install Megabonk through Windows Steam.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Play") { launcher.run(.play) }
                        .buttonStyle(.borderedProminent)
                        .disabled(launcher.runtime == nil || !launcher.gameInstalled
                                  || launcher.active[.play] != nil || launcher.active[.install] != nil)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !launcher.message.isEmpty {
                Text(launcher.message).font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            HStack {
                Link("Setup Guide", destination: setupGuide)
                Spacer()
                if let log = launcher.lastLog {
                    Button("Show Log") { NSWorkspace.shared.activateFileViewerSelecting([log]) }
                }
                Button("Refresh", action: launcher.refresh)
            }
        }
        .padding(24)
        .onAppear(perform: launcher.refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            launcher.refresh()
        }
    }
}
