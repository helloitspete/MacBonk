import Combine
import Foundation

@MainActor
final class LauncherDiagnostics: ObservableObject {
    enum Activity: String, CaseIterable {
        case steamSignIn = "Steam sign-in"
        case cloudSync = "Steam Cloud sync"
        case gameDownload = "Megabonk download"
        case gameUpdateCheck = "Megabonk update check"
        case gameUpdate = "Megabonk update install"
        case launcherUpdateCheck = "Macbonk update check"
        case launcherUpdate = "Macbonk update install"
        case runtimeSetup = "MetalSharp Wine setup"
        case gameLaunch = "Megabonk launch"

        init?(sessionAction: String) {
            switch sessionAction {
            case "cloud-login": self = .steamSignIn
            case "cloud-sync", "cloud-pull", "cloud-push": self = .cloudSync
            case "download": self = .gameDownload
            case "game-check": self = .gameUpdateCheck
            case "update-game": self = .gameUpdate
            case "install-runtime": self = .runtimeSetup
            case "play": self = .gameLaunch
            default: return nil
            }
        }
    }

    enum Stage: String {
        case starting = "Starting"
        case privateSession = "Preparing a private Steam session"
        case steamConnection = "Connecting to Steam"
        case savedSession = "Using the saved Steam session"
        case requestQR = "Requesting a Steam QR code"
        case waitForQR = "Waiting for Steam QR approval"
        case authenticate = "Authenticating with Steam"
        case finishSignIn = "Finalizing an authorized Steam session"
        case checkLicense = "Checking the Steam game license"
        case compareSaves = "Checking local and Steam Cloud saves"
        case downloadSave = "Downloading the Steam Cloud save"
        case importSave = "Importing the local save"
        case backupSave = "Backing up the Steam Cloud save"
        case uploadSave = "Uploading the local save"
        case verifySave = "Verifying the Steam Cloud upload"
        case keychain = "Updating the saved session in Keychain"
        case gameDownload = "Downloading Megabonk"
        case gameInstall = "Installing Megabonk"
        case steamRelease = "Checking the Steam depot"
        case githubRelease = "Checking the GitHub release"
        case updateDownload = "Downloading the Macbonk update"
        case updateRelaunch = "Replacing and reopening Macbonk"
        case runtimeDownload = "Downloading MetalSharp Wine"
        case runtimeVerify = "Verifying MetalSharp Wine"
        case runtimeInstall = "Installing MetalSharp Wine"
        case launch = "Starting Megabonk through MetalSharp Wine"

        init?(sessionSignal: String) {
            switch sessionSignal {
            case "private-session": self = .privateSession
            case "connecting": self = .steamConnection
            case "game-check": self = .steamRelease
            case "qr": self = .requestQR
            case "login": self = .authenticate
            case "file list": self = .compareSaves
            case "download": self = .downloadSave
            case "local import": self = .importSave
            case "cloud backup": self = .backupSave
            case "upload": self = .uploadSave
            case "upload verification": self = .verifySave
            case "runtime-download": self = .runtimeDownload
            case "runtime-verify": self = .runtimeVerify
            case "runtime-install": self = .runtimeInstall
            case "playing": self = .launch
            default: return nil
            }
        }
    }

    enum Problem: String, CaseIterable {
        case helperStart = "Could not start the helper"
        case helperFailed = "The helper did not complete the operation"
        case stalled = "No progress for an extended period"
        case privateCleanup = "Could not clean up the private Steam session"
        case steamAuthentication = "Steam authentication failed"
        case steamExpired = "Steam rejected the saved sign-in"
        case signInResultMissing = "Steam sign-in completed without a usable session result"
        case signInHelperShutdown = "Steam authorized sign-in, but the helper exited before finishing"
        case steamConnection = "Connection to Steam interrupted"
        case licenseDenied = "Steam did not grant access to Megabonk"
        case keychain = "Could not update Keychain"
        case cloudUnavailable = "Steam Cloud was unavailable"
        case localSaveInvalid = "The local save was incomplete or could not be read"
        case remoteSaveInvalid = "The Steam Cloud save was incomplete or unsupported"
        case cloudChanged = "The Steam Cloud save changed during transfer"
        case saveIntegrity = "The downloaded save failed integrity checks"
        case uploadFailed = "The Steam Cloud upload failed"
        case uploadUnverified = "Could not verify the Steam Cloud upload"
        case steamRelease = "Could not determine the Steam depot version"
        case githubRelease = "Could not verify the GitHub release information"
        case githubConnection = "The GitHub request could not be completed"
        case updateArchive = "The Macbonk update archive failed download or verification"
        case updateLocation = "Could not stage the Macbonk update"
        case updateBundle = "The downloaded Macbonk app failed verification"
        case updateRelaunch = "Macbonk fell back to the previous version"
        case runtimeInvalid = "MetalSharp Wine was missing or failed validation"
        case gameProcess = "Megabonk did not exit successfully"

        init?(cloudResult: String) {
            switch cloudResult {
            case "cloud:sign-in-required": self = .steamExpired
            case "cloud:incomplete-local": self = .localSaveInvalid
            case "cloud:incomplete-cloud", "cloud:unsupported-file": self = .remoteSaveInvalid
            case "cloud:changed": self = .cloudChanged
            case "cloud:integrity-failed": self = .saveIntegrity
            case "cloud:upload-failed": self = .uploadFailed
            case "cloud:upload-unverified": self = .uploadUnverified
            case _ where cloudResult.hasPrefix("cloud:login-failed ("): self = .steamAuthentication
            case _ where cloudResult.hasPrefix("cloud:unavailable ("): self = .cloudUnavailable
            default: return nil
            }
        }
    }

    private struct Attempt {
        var stage = Stage.starting
        var issues: [Problem] = []
        var lastProgress = ProcessInfo.processInfo.systemUptime
        var helperResult: HelperResult?
    }

    private enum HelperResult {
        case exit(UInt8)
        case signal(UInt8)

        var description: String {
            switch self {
            case .exit(let code): "Helper exit code: \(code)"
            case .signal(let number): "Helper interrupted by signal: \(number)"
            }
        }
    }

    // Store only the latest attempt per feature. No worker output or identifiers enter this store.
    @Published private var attempts: [Activity: Attempt] = [:]

    func begin(_ activity: Activity, at stage: Stage = .starting) {
        attempts[activity] = Attempt(stage: stage)
    }

    func stage(_ stage: Stage, for activity: Activity) {
        guard let attempt = attempts[activity], attempt.stage != stage else { return }
        attempts[activity]?.stage = stage
        progress(activity)
    }

    func progress(_ activity: Activity) {
        attempts[activity]?.lastProgress = ProcessInfo.processInfo.systemUptime
    }

    func record(_ problem: Problem, for activity: Activity) {
        if attempts[activity] == nil { begin(activity) }
        if attempts[activity]?.issues.contains(problem) == false {
            attempts[activity]?.issues.append(problem)
        }
    }

    func recordStall(for activity: Activity, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let attempt = attempts[activity], now - attempt.lastProgress >= 90 else { return }
        record(.stalled, for: activity)
    }

    func recordFailureIfUnexplained(for activity: Activity) {
        guard let attempt = attempts[activity],
              attempt.issues.allSatisfy({ $0 == .stalled || $0 == .steamConnection }) else { return }
        record(.helperFailed, for: activity)
    }

    func recordHelperResult(status: Int32, interrupted: Bool, for activity: Activity) {
        guard let value = UInt8(exactly: status) else { return }
        attempts[activity]?.helperResult = interrupted ? .signal(value) : .exit(value)
    }

    func report() -> String? {
        let sections = Activity.allCases.compactMap { activity -> String? in
            guard let attempt = attempts[activity], !attempt.issues.isEmpty else { return nil }
            // Bound the GitHub draft URL even when every feature has seen a failure.
            let issues = attempt.issues.suffix(3).map { "- \($0.rawValue)" }
            let result = attempt.helperResult.map { [$0.description] } ?? []
            return (["**\(activity.rawValue)**", "Last stage: \(attempt.stage.rawValue)"] + issues + result)
                .joined(separator: "\n")
        }
        return sections.isEmpty ? nil : sections.joined(separator: "\n\n")
    }
}

enum MacbonkBugReport {
    static func url(diagnostics: String?) -> URL {
        var components = URLComponents(string: "https://github.com/helloitspete/MacBonk/issues/new")!
        var body = "### What happened?\n\n\n### Steps to reproduce\n\n\n### What did you expect?\n"
        if let diagnostics, !diagnostics.isEmpty {
            body += "\n### Macbonk diagnostics\n\n" + diagnostics + "\n"
        }
        components.queryItems = [URLQueryItem(name: "body", value: body)]
        return components.url!
    }
}
