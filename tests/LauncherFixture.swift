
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
        for position in [2, 4] {
            receiveHelperLine("Use the Steam Mobile App to sign in with this QR code:")
            precondition(qrRows.isEmpty)
            for index in 0..<29 { receiveHelperLine(String(repeating: index == position ? "█" : " ", count:58)) }
            precondition(qrRows[position][0])
        }
        receiveHelperLine("cloud:login-failed")
        precondition(qrRows.isEmpty)
        end()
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
        begin("download")
        receiveHelperLine(secret)
        receiveHelperLine("session-issue:" + secret)
        receiveHelperLine("Insufficient privileges " + secret)
        diagnostics.recordStall(for: .gameDownload, at: .infinity)
        end()
        precondition(message.contains("Buy it on Steam"))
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
        print("QR refresh, authorization, Keychain, expiry, ownership, crash and privacy passed")
    }
}

@main struct LauncherFixture {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let tmp = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
        let installed = URL(fileURLWithPath: CommandLine.arguments[2]).resolvingSymlinksInPath()
        try GameSession(diagnostics:LauncherDiagnostics()).exercise(tmp)
        for settings in [false,true] {
            fixtureSettings = settings
            let host = NSHostingView(rootView: LauncherView())
            let size = host.fittingSize
            precondition(size.width == 895 && size.height == 560)
        }
        let file = tmp.appending(path:"archive")
        try Data([1]).write(to:file)
        let json = """
        {"draft":false,"prerelease":false,"tag_name":"v0.2.6","assets":[{"name":"Macbonk.zip","size":1,
        "digest":"sha256:\(String(repeating:"0",count:64))","browser_download_url":"https://github.com/helloitspete/MacBonk/releases/download/v0.2.6/Macbonk.zip"}]}
        """
        for invalid in ["{}",json.replacingOccurrences(of:"sha256",with:"invalid"),json.replacingOccurrences(of:"github.com",with:"example.org")] {
            precondition((try? MacbonkRelease.available(in:Data(invalid.utf8),installed:"0.2.5")) == nil)
        }
        let release = try MacbonkRelease.available(in:Data(json.utf8),installed:"0.2.5")!
        do { try release.verify(file); fatalError("bad checksum accepted") } catch {}
        try ReleaseDownload.verifyBundle(installed, version:"0.2.6", replacing:installed)
        let bad = tmp.appending(path:"Bad.app")
        try FileManager.default.copyItem(at:installed,to:bad)
        try Data([0]).write(to:bad.appending(path:"Contents/Resources/session"))
        do { try ReleaseDownload.verifyBundle(bad,version:"0.2.6",replacing:installed); fatalError("bad signature") } catch {}
        print("Layout, release metadata, archive digest and signed bundle checks passed")
    }
}
