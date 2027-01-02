
@MainActor private var fixtureSettings = false
@MainActor private enum SteamCloudKeychain {
    static var value: SteamCloudAccount?
    static var denied = false
    static func load() -> SteamCloudAccount? { value }
    static func save(_ account: SteamCloudAccount) -> Bool {
        if denied { return false }
        value = account
        return true
    }
    static func remove() -> Bool { value = nil; return true }
}

private extension GameSession {
    func verifyUninstall(_ root: URL) throws {
        precondition(support.path == root.appending(path: "Support").path)
        for folder in [downloadedGame, cachedRuntime, gamePrefix] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        game = downloadedGame
        runtime = root.appending(path: "External.app")
        precondition(uninstallTarget(.wine) == nil)
        runtime = cachedRuntime
        precondition(!isLastDownload(downloadedGame))
        precondition((try? uninstall(.game, target: downloadedGame, reset: true)) == nil)
        operation = "play"
        precondition((try? uninstall(.wine, target: cachedRuntime, reset: false)) == nil)
        operation = nil
        try uninstall(.game, target: downloadedGame, reset: false)
        precondition(game == nil && runtime != nil && files.fileExists(atPath: gamePrefix.path))
        precondition(isLastDownload(cachedRuntime))
        try uninstall(.wine, target: cachedRuntime, reset: false)
        precondition(runtime == nil && files.fileExists(atPath: gamePrefix.path))
        try files.createSymbolicLink(at: downloadedGame, withDestinationURL: gamePrefix)
        game = downloadedGame
        precondition(uninstallTarget(.game) == nil)
        try files.removeItem(at: downloadedGame)
        try files.createDirectory(at: downloadedGame, withIntermediateDirectories: true)
        cloudAccount = SteamCloudAccount(Username: "fixture", Token: "fixture")
        try uninstall(.game, target: downloadedGame, reset: true)
        precondition(steamUsername == nil && !files.fileExists(atPath: support.path))
        precondition(files.fileExists(atPath: root.appending(path: "Trash-Support/GamePrefix").path))
        print("Uninstall protections, save retention and optional local reset passed")
    }

    func verifySetupRequirements(_ root: URL) {
        for hasGame in [false, true] {
            for hasRuntime in [false, true] {
                game = hasGame ? root.appending(path: "Megabonk") : nil
                runtime = hasRuntime ? root.appending(path: "MetalSharp.app") : nil
                precondition(setupComplete == (hasGame && hasRuntime))
            }
        }
    }

    func exercise(_ root: URL) throws {
        let sentinel = "PRIVATE_SENTINEL"
        let secret = "/Users/\(sentinel)/token?qr=\(sentinel)"
        let account = SteamCloudAccount(Username: sentinel, Token: secret)
        let encoded = try JSONEncoder().encode(account).base64EncodedString()
        func begin(_ action: String) {
            operation = action
            diagnostics.begin(activeDiagnostic!)
        }
        func end(_ failed: Bool = true) {
            phase = failed ? "failed" : "finished"
            diagnostics.recordHelperResult(status: failed ? 1 : 0, interrupted: false, for: activeDiagnostic!)
            finish(operation!, directory: root.appending(path:UUID().uuidString), failed: failed)
        }
        precondition(diagnostics.report() == nil)
        begin("cloud-login")
        precondition(steamProgress == "Connecting to Steam")
        for position in [2, 4] {
            receiveHelperLine("Use the Steam Mobile App to sign in with this QR code:")
            precondition(qrRows.isEmpty)
            for index in 0..<29 { receiveHelperLine(String(repeating: index == position ? "█" : " ", count:58)) }
            precondition(qrRows[position][0])
            precondition(steamProgress == "Waiting for Steam approval…")
        }
        receiveHelperLine("cloud:login-failed")
        precondition(qrRows.isEmpty)
        end()
        precondition(steamProgress == nil && gameMessage != nil && runtimeMessage == nil)
        precondition(diagnostics.report()!.contains("STEAM_AUTH"))
        for reject in [true,false] {
            begin("cloud-login")
            SteamCloudKeychain.denied = reject
            receiveHelperLine("cloud:account:" + encoded)
            receiveHelperLine("cloud:signed-in")
            end()
            precondition((steamUsername == sentinel) == !reject)
            precondition(diagnostics.report()!.contains(reject ? "KEYCHAIN_WRITE" : "STEAM_SIGN_IN_SHUTDOWN"))
        }
        begin("cloud-push")
        receiveHelperLine("cloud:changed")
        end()
        precondition(syncStatus == "No completed sync yet" && lastSync == nil)
        precondition(syncIssue?.contains("Re-sync") == true && gameMessage == nil)
        begin("cloud-sync")
        SteamCloudKeychain.denied = true
        receiveHelperLine("cloud:snapshot:" + Data("\"test\"".utf8).base64EncodedString())
        receiveHelperLine("cloud:exported")
        end(false)
        precondition(lastSync == nil && diagnostics.report()!.contains("KEYCHAIN_WRITE"))
        begin("cloud-sync")
        receiveHelperLine("cloud:sign-in-required")
        end()
        precondition(steamUsername == nil && SteamCloudKeychain.value == nil)
        precondition(uninstalledGameStatus == "Not installed")
        begin("download")
        end()
        precondition(uninstalledGameStatus == "Not installed" && downloadError != nil)
        begin("download")
        receiveHelperLine(secret)
        receiveHelperLine("session-issue:" + secret)
        receiveHelperLine("Insufficient privileges " + secret)
        diagnostics.recordStall(for: .gameDownload, at: .infinity)
        end()
        precondition(uninstalledGameStatus == "No license found")
        precondition(message.isEmpty && downloadError?.message.contains("Buy it on Steam") == true)
        precondition(downloadError?.message.contains(sentinel) == false)
        begin("play")
        syncAfterPlay = true
        receiveHelperLine("session-issue:GAME_EXIT")
        end()
        precondition(operation == nil && !syncAfterPlay)
        let report = diagnostics.report()!
        for code in ["STEAM_LICENSE","NO_PROGRESS","GAME_EXIT","Helper exit code: 1","Last stage"] {
            precondition(report.contains(code))
        }
        for include in [false,true] {
            let url = MacbonkBugReport.url(diagnostics:include ? report : nil)
            let body = URLComponents(url:url,resolvingAgainstBaseURL:false)!.queryItems![0].value!
            precondition(url.path.hasSuffix("/issues/new") && !body.contains(sentinel))
            precondition(body.contains(report) == include)
        }
        game = root
        begin("download")
        accessDenied = false
        phase = "downloaded"
        finish("download", directory: root.appending(path: UUID().uuidString), failed: false)
        precondition(gameUpdate == .current)
        let marker = root.appending(path: ".macbonk-steam-manifest")
        for (installed, expected) in [(nil, GameUpdate.unknownManifest), ("42", .current), ("41", .available)] {
            if let installed { try Data(installed.utf8).write(to: marker) }
            begin("game-check")
            receiveHelperLine("game:manifest:42")
            end(false)
            precondition(gameUpdate == expected)
        }
        begin("game-check")
        end()
        precondition(gameUpdate == .failed && !canUpdateGame)
        print("Game update status checks passed")
        print("QR refresh, authorization, Keychain, expiry, ownership, crash and privacy passed")
    }
}

@main struct LauncherFixture {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let tmp = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
        let installed = URL(fileURLWithPath: CommandLine.arguments[2]).resolvingSymlinksInPath()
        try GameSession(diagnostics: LauncherDiagnostics()).verifyUninstall(tmp)
        GameSession(diagnostics: LauncherDiagnostics()).verifySetupRequirements(tmp)
        try GameSession(diagnostics:LauncherDiagnostics()).exercise(tmp)
        let options = GameResolution.options(["1920x1080", "1280x720", "1920x1080", "bad", "2560x1440"])
        precondition(options.map(\.rawValue) == ["game", "native", "1280x720", "1920x1080", "2560x1440"])
        precondition(GameResolution(rawValue: "1080p") == .fullHD)
        let account = SteamCloudAccount(Username: "fixture", Token: "fixture")
        let encoded = try JSONEncoder().encode(account).base64EncodedString()
        try encoded.write(to: tmp.appending(path: "account"), atomically: true, encoding: .utf8)
        SteamCloudKeychain.denied = false
        func waitForIdle(_ session: GameSession) async throws {
            for _ in 0..<200 {
                if session.operation == nil { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            preconditionFailure("Fixture helper did not finish")
        }
        func syncCount() -> Int {
            let calls = try? String(contentsOf: tmp.appending(path: "syncs"), encoding: .utf8)
            return calls?.split(separator: "\n").count ?? 0
        }
        for scenario in ["failed", "cancelled", "approved"] {
            SteamCloudKeychain.value = nil
            try scenario.write(to: tmp.appending(path: "scenario"), atomically: true, encoding: .utf8)
            let session = GameSession(diagnostics: LauncherDiagnostics())
            session.signIn()
            precondition(session.operation == "cloud-login")
            try await waitForIdle(session)
            let downloaded = FileManager.default.fileExists(atPath: tmp.appending(path: "downloaded").path)
            precondition(downloaded == (scenario == "approved"))
            precondition(session.runtime == nil && (session.lastSync != nil) == downloaded)
            precondition(syncCount() == (downloaded ? 1 : 0))
        }
        for scenario in ["success", "offline", "empty", "success"] {
            try scenario.write(to: tmp.appending(path: "scenario"), atomically: true, encoding: .utf8)
            let session = GameSession(diagnostics: LauncherDiagnostics())
            let previous = session.lastSync!
            let count = syncCount()
            session.syncOnStartup()
            precondition(session.runtime == nil && session.syncStatus == "Syncing…")
            try await waitForIdle(session)
            precondition(session.syncStatus.hasPrefix("Last sync ") && session.gameMessage == nil)
            precondition((session.syncIssue != nil) == (scenario == "offline"))
            if scenario == "success" {
                precondition(session.lastSync! > previous)
            } else {
                precondition(session.lastSync == previous)
            }
            session.syncOnStartup()
            precondition(session.operation == nil && syncCount() == count + 1)
        }
        SteamCloudKeychain.value = nil
        let signedOut = GameSession(diagnostics: LauncherDiagnostics())
        signedOut.syncOnStartup()
        precondition(signedOut.operation == nil && signedOut.lastSync == nil)
        print("Startup and post-download sync, sidebar status and last successful date passed")
        SteamCloudKeychain.value = nil
        print("Resolution list and automatic download after sign-in passed")
        for settings in [false, true] {
            SteamCloudKeychain.value = account
            fixtureSettings = settings
            let host = NSHostingView(rootView: LauncherView())
            let size = host.fittingSize
            precondition(size.width == 895 && size.height == 338)
        }
        SteamCloudKeychain.value = nil
        fixtureSettings = false
        let firstLaunch = NSHostingView(rootView: LauncherView())
        precondition(firstLaunch.fittingSize == NSSize(width: 895, height: 338))
        let file = tmp.appending(path:"archive")
        try Data([1]).write(to:file)
        let json = """
        {"draft":false,"prerelease":false,"tag_name":"v0.3.1","assets":[{"name":"Macbonk.zip","size":1,
        "digest":"sha256:\(String(repeating:"0",count:64))","browser_download_url":"https://github.com/helloitspete/MacBonk/releases/download/v0.3.1/Macbonk.zip"}]}
        """
        for invalid in ["{}",json.replacingOccurrences(of:"sha256",with:"invalid"),json.replacingOccurrences(of:"github.com",with:"example.org")] {
            precondition((try? MacbonkRelease.available(in:Data(invalid.utf8),installed:"0.3.0")) == nil)
        }
        let release = try MacbonkRelease.available(in:Data(json.utf8),installed:"0.3.0")!
        do { try release.verify(file); fatalError("bad checksum accepted") } catch {}
        let updater = ReleaseUpdater(diagnostics: LauncherDiagnostics())
        let fresh = MacbonkRelease(version: release.version, url: release.url,
            digest: "4bf5122f344554c53bde2ebb8cd2b7e3d1600ad631c385a5d7cce23c7785459a", size: 1)
        var checks = 0, attempts = 0
        let stage = try await updater.prepareUpdate(release, refresh: {
            checks += 1
            return fresh
        }, download: { candidate in
            attempts += 1
            try candidate.verify(file)
            return tmp
        })
        precondition(stage == tmp && checks == 1 && attempts == 2 && updater.release?.digest == fresh.digest)
        checks = 0
        attempts = 0
        do {
            _ = try await updater.prepareUpdate(release, refresh: {
                checks += 1
                return release
            }, download: { candidate in
                attempts += 1
                try candidate.verify(file)
                return tmp
            })
            fatalError("Repeated mismatch accepted")
        } catch UpdateError.archive {}
        precondition(checks == 1 && attempts == 2)
        do {
            _ = try await updater.prepareUpdate(release, refresh: { nil }, download: { _ in
                throw UpdateError.archive
            })
            fatalError("Withdrawn update accepted")
        } catch UpdateError.release {}
        precondition(updater.release == nil)
        do {
            _ = try await updater.prepareUpdate(fresh, refresh: { fatalError("Retried invalid bundle") },
                                                download: { _ in throw UpdateError.bundle })
            fatalError("Invalid bundle accepted")
        } catch UpdateError.bundle {}
        print("Checksum refresh, bounded retry, withdrawn release and bundle rejection passed")
        try ReleaseDownload.verifyBundle(installed, version:"0.3.1", replacing:installed)
        let bad = tmp.appending(path:"Bad.app")
        try FileManager.default.copyItem(at:installed,to:bad)
        try Data([0]).write(to:bad.appending(path:"Contents/Resources/session"))
        do { try ReleaseDownload.verifyBundle(bad,version:"0.3.1",replacing:installed); fatalError("bad signature") } catch {}
        print("Layout, release metadata, archive digest and signed bundle checks passed")
    }
}
