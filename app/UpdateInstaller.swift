import AppKit

// This process runs from the old app and replaces its bundle after the launcher exits.
@main
struct UpdateInstaller {
    static func main() async {
        let args = CommandLine.arguments
        if args.count == 4, args[1] == "--replace-game" {
            let installed = URL(fileURLWithPath: args[2], isDirectory: true)
            let stage = URL(fileURLWithPath: args[3], isDirectory: true)
            guard installed.lastPathComponent == "Megabonk", stage.lastPathComponent.hasPrefix(".megabonk."),
                  installed.deletingLastPathComponent() == stage.deletingLastPathComponent() else { exit(1) }
            exit(exchange(installed, stage) ? 0 : 1)
        }
        guard args.count == 4, let parentPID = pid_t(args[1]), parentPID > 1 else { return }
        let installed = URL(fileURLWithPath: args[2], isDirectory: true)
        let stage = URL(fileURLWithPath: args[3], isDirectory: true)
        guard installed.pathExtension == "app", stage.lastPathComponent.hasPrefix(".macbonk-update."),
              installed.deletingLastPathComponent().path == stage.deletingLastPathComponent().path else { return }
        let candidate = stage.appending(path: "Macbonk.app", directoryHint: .isDirectory)

        let deadline = ProcessInfo.processInfo.systemUptime + 30
        while kill(parentPID, 0) == 0 || errno != ESRCH {
            if ProcessInfo.processInfo.systemUptime >= deadline {
                try? FileManager.default.removeItem(at: stage)
                return
            }
            usleep(100_000)
        }

        if !exchange(installed, candidate) {
            try? FileManager.default.removeItem(at: stage)
            _ = await open(installed, failed: true)
        } else if await open(installed, failed: false) {
            try? FileManager.default.removeItem(at: stage)
        } else if exchange(installed, candidate) {
            try? FileManager.default.removeItem(at: stage)
            _ = await open(installed, failed: true)
        }
    }

    private static func exchange(_ installed: URL, _ candidate: URL) -> Bool {
        renameatx_np(AT_FDCWD, installed.path, AT_FDCWD, candidate.path, UInt32(RENAME_SWAP)) == 0
    }

    @MainActor
    private static func open(_ app: URL, failed: Bool) async -> Bool {
        let nonce = UUID().uuidString
        let marker = FileManager.default.temporaryDirectory.appending(path: nonce)
        defer { try? FileManager.default.removeItem(at: marker) }
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.arguments = failed ? ["--macbonk-update-failed"] : ["--macbonk-startup", nonce]
        guard let instance = try? await NSWorkspace.shared.openApplication(at: app, configuration: config)
            else { return false }
        if failed { return true }
        for _ in 0..<300 {
            if instance.isTerminated { return false }
            if (try? String(contentsOf: marker, encoding: .utf8)) == String(instance.processIdentifier) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        instance.terminate()
        return false
    }
}
