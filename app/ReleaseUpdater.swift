import AppKit
import CryptoKit
import Security
import SwiftUI

struct MacbonkRelease: Sendable {
    struct Asset: Decodable {
        let name: String
        let browser_download_url: String
        let digest: String?
        let size: Int64
    }

    private struct Release: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
    }

    static let repository = "helloitspete/MacBonk"
    static let latest = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    static let releasePage = URL(string: "https://github.com/\(repository)/releases/latest")!
    let version: String
    let url: URL
    let digest: String
    let size: Int64

    static func available(in data: Data, installed: String) throws -> Self? {
        let release = try JSONDecoder().decode(Release.self, from: data)
        guard !release.draft, !release.prerelease else { return nil }
        guard release.tag_name.hasPrefix("v"),
              let current = components(installed) else { throw UpdateError.release }
        let version = String(release.tag_name.dropFirst())
        guard let latest = components(version) else { throw UpdateError.release }
        guard current.lexicographicallyPrecedes(latest) else { return nil }

        let expected = "https://github.com/\(repository)/releases/download/\(release.tag_name)/Macbonk.zip"
        guard let asset = release.assets.first(where: { $0.name == "Macbonk.zip" }),
              asset.browser_download_url == expected, let url = URL(string: expected),
              let digest = asset.digest?.lowercased(), digest.hasPrefix("sha256:"),
              digest.dropFirst(7).utf8.count == 64,
              digest.dropFirst(7).utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              asset.size > 0 else { throw UpdateError.release }
        return Self(version: version, url: url, digest: String(digest.dropFirst(7)), size: asset.size)
    }

    private static func components(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let values = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(part)
        }
        return values.count == 3 ? values : nil
    }

    func verify(_ archive: URL) throws {
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        guard try handle.seekToEnd() == UInt64(size) else { throw UpdateError.archive }
        try handle.seek(toOffset: 0)
        var hash = SHA256()
        while let bytes = try handle.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            hash.update(data: bytes)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == digest else {
            throw UpdateError.archive
        }
    }
}

enum UpdateError: LocalizedError {
    case release, download, archive, location, bundle, helper

    var errorDescription: String? {
        switch self {
        case .release: "Macbonk couldn’t verify the latest GitHub release."
        case .download: "GitHub couldn’t provide the Macbonk update archive."
        case .archive: "The download didn’t match the GitHub release. Try downloading it again."
        case .location: "Macbonk couldn’t stage the update here. Move the app to a writable folder and try again."
        case .bundle: "The downloaded app failed verification."
        case .helper: "Macbonk couldn’t start the installer. Try downloading the release from GitHub."
        }
    }
}

private final class GitHubRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let hosts = ["github.com", "api.github.com", "release-assets.githubusercontent.com",
                     "objects.githubusercontent.com", "github-releases.githubusercontent.com"]
        guard let url = request.url, url.scheme == "https", let host = url.host, hosts.contains(host) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

enum ReleaseDownload {
    private static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpAdditionalHeaders = ["Cache-Control": "no-cache"]
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        return URLSession(configuration: config, delegate: GitHubRedirects(), delegateQueue: nil)
    }

    static func check(installed: String) async throws -> MacbonkRelease? {
        let session = session()
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: MacbonkRelease.latest)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.release }
        return try MacbonkRelease.available(in: data, installed: installed)
    }

    static func prepare(_ release: MacbonkRelease, replacing installed: URL) async throws -> URL {
        let parent = installed.deletingLastPathComponent()
        guard installed.pathExtension == "app",
              FileManager.default.isWritableFile(atPath: parent.path) else { throw UpdateError.location }

        let session = session()
        defer { session.finishTasksAndInvalidate() }
        let (download, response) = try await session.download(from: release.url)
        defer { try? FileManager.default.removeItem(at: download) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.download }
        try release.verify(download)

        // The installer atomically exchanges the two bundles on the same volume.
        var template = Array(parent.appending(path: ".macbonk-update.XXXXXXXX").path.utf8CString)
        guard mkdtemp(&template) != nil else { throw UpdateError.location }
        let path = String(decoding: template.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self)
        let stage = URL(fileURLWithPath: path, isDirectory: true)
        do {
            let extract = Process()
            extract.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            extract.arguments = ["-x", "-k", download.path, stage.path]
            extract.standardError = FileHandle.nullDevice
            try extract.run()
            extract.waitUntilExit()
            guard extract.terminationStatus == 0 else { throw UpdateError.bundle }

            let candidate = stage.appending(path: "Macbonk.app")
            try verifyBundle(candidate, version: release.version, replacing: installed)
            return stage
        } catch {
            try? FileManager.default.removeItem(at: stage)
            throw error
        }
    }

    private static func verifyBundle(_ candidate: URL, version: String, replacing installed: URL) throws {
        guard candidate.resolvingSymlinksInPath().path == candidate.path,
              let bundle = Bundle(url: candidate),
              bundle.bundleIdentifier == "io.github.helloitspete.MacBonk",
              bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == version,
              let executable = bundle.executableURL,
              FileManager.default.isExecutableFile(atPath: executable.path) else { throw UpdateError.bundle }

        let empty = SecCSFlags()
        var existingCode: SecStaticCode?
        var newCode: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(installed as CFURL, empty, &existingCode) == errSecSuccess,
              let existingCode,
              SecCodeCopySigningInformation(existingCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let signingInfo = info as? [String: Any],
              SecStaticCodeCreateWithPath(candidate as CFURL, empty, &newCode) == errSecSuccess,
              let newCode else { throw UpdateError.bundle }

        // For a Developer ID build, require its signing identity for subsequent updates.
        var requirement: SecRequirement?
        if let certificates = signingInfo[kSecCodeInfoCertificates as String] as? [SecCertificate],
           !certificates.isEmpty {
            guard SecCodeCopyDesignatedRequirement(existingCode, empty, &requirement) == errSecSuccess,
                  requirement != nil else { throw UpdateError.bundle }
        }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
        guard SecStaticCodeCheckValidity(newCode, flags, requirement) == errSecSuccess else {
            throw UpdateError.bundle
        }
    }
}

@MainActor
final class ReleaseUpdater: ObservableObject {
    @Published private(set) var release: MacbonkRelease?
    @Published private(set) var hasChecked = false
    @Published private(set) var isChecking = false
    @Published private(set) var isInstalling = false
    @Published private(set) var message: String?
    @Published private(set) var failed = false
    private var checkedOnLaunch = false
    private let diagnostics: LauncherDiagnostics

    init(diagnostics: LauncherDiagnostics) {
        self.diagnostics = diagnostics
    }

    func checkOnLaunch() {
        guard !checkedOnLaunch else { return }
        checkedOnLaunch = true
        if CommandLine.arguments.contains("--macbonk-update-failed") {
            diagnostics.begin(.launcherUpdate, at: .updateRelaunch)
            diagnostics.record(.updateRelaunch, for: .launcherUpdate)
            failed = true
            message = "The update couldn’t be installed. Macbonk reopened the previous version."
        } else {
            check(manual: false)
        }
    }

    func check(manual: Bool = true) {
        guard !isChecking, !isInstalling else { return }
        isChecking = true
        diagnostics.begin(.launcherUpdateCheck, at: .githubRelease)
        failed = false
        if manual { message = "Checking GitHub…" }
        let installed = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        Task {
            defer { isChecking = false }
            do {
                release = try await ReleaseDownload.check(installed: installed)
                hasChecked = true
                message = release.map { "Macbonk \($0.version) is available." }
                    ?? (manual ? "Macbonk is up to date." : nil)
            } catch {
                diagnostics.record(error is URLError ? .githubConnection : .githubRelease, for: .launcherUpdateCheck)
                failed = true
                message = updateMessage(error)
            }
        }
    }

    // Retry only integrity failures, once, using fresh GitHub metadata. Never
    // install a different version from the one the user chose without asking.
    func prepareUpdate(
        _ selected: MacbonkRelease,
        refresh: () async throws -> MacbonkRelease?,
        download: (MacbonkRelease) async throws -> URL
    ) async throws -> URL {
        do {
            return try await download(selected)
        } catch UpdateError.archive {
            message = "Rechecking GitHub…"
            diagnostics.stage(.githubRelease, for: .launcherUpdate)
            release = nil
            let latest = try await refresh()
            release = latest
            guard let latest, latest.version == selected.version else { throw UpdateError.release }
            message = "Retrying and verifying Macbonk \(latest.version)…"
            diagnostics.stage(.updateDownload, for: .launcherUpdate)
            return try await download(latest)
        }
    }

    func install() {
        guard let release, !isInstalling, !isChecking else { return }
        isInstalling = true
        diagnostics.begin(.launcherUpdate, at: .updateDownload)
        failed = false
        message = "Downloading and verifying Macbonk \(release.version)…"
        let installed = Bundle.main.bundleURL.resolvingSymlinksInPath()
        Task {
            do {
                let stage = try await prepareUpdate(release, refresh: {
                    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
                    return try await ReleaseDownload.check(installed: version)
                }, download: { candidate in
                    try await Task.detached(priority: .userInitiated) {
                        try await ReleaseDownload.prepare(candidate, replacing: installed)
                    }.value
                })
                let helper = Process()
                diagnostics.stage(.updateRelaunch, for: .launcherUpdate)
                helper.executableURL = installed.appending(path: "Contents/MacOS/MacbonkUpdater")
                helper.arguments = [String(ProcessInfo.processInfo.processIdentifier), installed.path, stage.path]
                do {
                    try helper.run()
                } catch {
                    try? FileManager.default.removeItem(at: stage)
                    throw UpdateError.helper
                }
                NSApplication.shared.terminate(nil)
            } catch {
                let problem: LauncherDiagnostics.Problem = switch error {
                case UpdateError.release: .githubRelease
                case UpdateError.download: .updateDownloadFailed
                case UpdateError.archive: .updateArchive
                case UpdateError.location: .updateLocation
                case UpdateError.bundle: .updateBundle
                case UpdateError.helper: .helperStart
                case is URLError: .githubConnection
                default: .helperFailed
                }
                diagnostics.record(problem, for: .launcherUpdate)
                isInstalling = false
                failed = true
                message = updateMessage(error)
            }
        }
    }

    private func updateMessage(_ error: Error) -> String {
        (error as? UpdateError)?.errorDescription ?? "Macbonk couldn’t reach GitHub or finish the update. Try again."
    }
}
