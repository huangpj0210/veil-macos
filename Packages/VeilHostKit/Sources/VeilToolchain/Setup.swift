import Foundation
import VeilSystem

/// One kind of setup step (§7.8).
public enum SetupAction: String, Codable, Sendable, Equatable { case install, login, update, configure }

/// What a probe found missing, in toolchain terms.
public enum SetupNeed: Sendable, Equatable { case notInstalled, notLoggedIn, outdated, nothing }

/// A command Veil runs in a visible terminal. `display` is exactly what the
/// user confirmed (requirements §7.3 C8); `executable` is resolved when the
/// step runs, so a CLI installed a moment ago is found.
public struct SetupStep: Codable, Sendable, Equatable {
    public var action: SetupAction
    public var display: String
    public var executable: String
    public var arguments: [String]
    /// Run through `/bin/sh -c` (official installers are shell pipelines).
    public var viaShell: Bool
    /// Whether the running command accepts interactive terminal input.
    public var acceptsTerminalInput: Bool = true
}

/// The single next thing to do for an agent (§5.4), from the manifest only.
public struct SetupPlan: Codable, Sendable, Equatable {
    public var action: SetupAction
    /// Install is followed by the official login, as one continuous flow.
    public var steps: [SetupStep]
    /// Where downloads come from, shown before anything runs.
    public var domains: [String]
    public var documentID: String
    /// Veil cannot prove it owns the install: show the command to copy instead.
    public var manual: Bool

    /// Every command in the order it runs, for the confirmation page.
    public var commands: [String] { steps.map(\.display) }
}

public enum SetupPlanner {
    public static func plan(entry: ManifestEntry, need: SetupNeed, executablePath: String?, fileManager: FileManager = .default) -> SetupPlan? {
        switch need {
        case .notInstalled:
            return installation(entry, login: entry.loginCommand.flatMap { command(.login, $0, acceptsTerminalInput: entry.loginAcceptsTerminalInput) })
        case .notLoggedIn:
            guard let login = entry.loginCommand.flatMap({ command(.login, $0, acceptsTerminalInput: entry.loginAcceptsTerminalInput) }) else { return nil }
            return SetupPlan(action: .login, steps: [login], domains: [], documentID: entry.documentID, manual: false)
        case .outdated:
            switch updateResolution(entry: entry, executablePath: executablePath, fileManager: fileManager) {
            case let .automatic(step, domains):
                return SetupPlan(action: .update, steps: [step], domains: domains, documentID: entry.documentID, manual: false)
            case let .manual(text):
                guard let step = command(.update, text, acceptsTerminalInput: false) else { return nil }
                return SetupPlan(action: .update, steps: [step], domains: [], documentID: entry.documentID, manual: true)
            }
        case .nothing:
            return nil
        }
    }

    private static func installation(_ entry: ManifestEntry, login: SetupStep?) -> SetupPlan {
        let install = SetupStep(action: .install, display: entry.installCommand, executable: "/bin/sh",
                                arguments: ["-c", entry.installCommand], viaShell: true, acceptsTerminalInput: true)
        return SetupPlan(action: .install, steps: [install] + (login.map { [$0] } ?? []), domains: entry.installDomains,
                         documentID: entry.documentID, manual: false)
    }

    /// An explicit account choice applies to the login step of a fresh install
    /// as well as to an existing installation, including one already in use.
    /// Never splice a client string into the command.
    public static func login(_ entry: ManifestEntry, target: String, installFirst: Bool = false) -> SetupPlan? {
        guard let literal = entry.loginVariants?[target],
              let step = command(.login, literal, acceptsTerminalInput: entry.loginAcceptsTerminalInput) else { return nil }
        if installFirst { return installation(entry, login: step) }
        return SetupPlan(action: .login, steps: [step], domains: [], documentID: entry.documentID, manual: false)
    }

    public static func configure(_ entry: ManifestEntry) -> SetupPlan? {
        let text = ([entry.executable] + entry.configureArguments).joined(separator: " ")
        guard let step = command(.configure, text, acceptsTerminalInput: true) else { return nil }
        return SetupPlan(action: .configure, steps: [step], domains: [], documentID: entry.documentID, manual: false)
    }

    /// How one install may be updated (§7.8). Veil runs the update itself only
    /// when the install's owner is provable: the CLI's own updater for a
    /// standalone install, `brew upgrade` for Homebrew, the install's own npm
    /// for npm. Anything else — unknown, read-only, pinned by a version
    /// manager — gets the vendor's update command to run by hand.
    public enum UpdateResolution: Equatable, Sendable {
        case automatic(step: SetupStep, domains: [String])
        case manual(command: String)
    }

    public static func updateResolution(entry: ManifestEntry, executablePath: String?, fileManager: FileManager = .default) -> UpdateResolution {
        guard let executablePath else { return .manual(command: entry.updateCommand) }
        switch InstallOwnership.detect(executable: executablePath, fileManager: fileManager) {
        case .standalone:
            if let step = command(.update, entry.updateCommand, acceptsTerminalInput: false) { return .automatic(step: step, domains: entry.updateDomains) }
        case .homebrew:
            if let brew = entry.homebrewUpdateCommand, let step = command(.update, brew, acceptsTerminalInput: false) {
                // Casks and bottles download from the vendor plus Homebrew's own infrastructure.
                return .automatic(step: step, domains: entry.updateDomains + ["ghcr.io"])
            }
        case let .packageManager(root):
            if let package = entry.npmPackage, let npm = npmExecutable(near: executablePath, root: root, fileManager: fileManager) {
                let display = "\(npm) install -g \(package)@latest"
                let step = SetupStep(action: .update, display: display, executable: npm,
                                     arguments: ["install", "-g", "\(package)@latest"], viaShell: false, acceptsTerminalInput: false)
                return .automatic(step: step, domains: entry.updateDomains + ["registry.npmjs.org"])
            }
        case .versionManager, .unknown:
            break
        }
        return .manual(command: entry.updateCommand)
    }

    /// The npm that owns an npm-installed CLI: next to the executable first,
    /// then in the install prefix the resolved path points into. Never a npm
    /// from elsewhere — that one would install into its own prefix instead.
    static func npmExecutable(near executablePath: String, root: String, fileManager: FileManager) -> String? {
        let besideBinary = ((executablePath as NSString).deletingLastPathComponent as NSString).appendingPathComponent("npm")
        let besideRoot = (((root as NSString).deletingLastPathComponent) as NSString).appendingPathComponent("bin/npm")
        return [besideBinary, besideRoot].first { candidate in
            var isDir: ObjCBool = false
            return fileManager.fileExists(atPath: candidate, isDirectory: &isDir) && !isDir.boolValue && fileManager.isExecutableFile(atPath: candidate)
        }
    }

    /// `codex login` → run `codex` (resolved later) with `login`.
    static func command(_ action: SetupAction, _ text: String, acceptsTerminalInput: Bool = true) -> SetupStep? {
        let words = text.split(separator: " ").map(String.init)
        guard let name = words.first else { return nil }
        return SetupStep(action: action, display: text, executable: name, arguments: Array(words.dropFirst()),
                         viaShell: false, acceptsTerminalInput: acceptsTerminalInput)
    }

    /// The executable for a step: absolute paths as they are, names looked up
    /// on the user's PATH and the manifest's default locations.
    public static func resolve(_ step: SetupStep, entry: ManifestEntry, path: String?) -> String? {
        if step.executable.hasPrefix("/") {
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: step.executable, isDirectory: &isDir) && !isDir.boolValue
                && FileManager.default.isExecutableFile(atPath: step.executable) ? step.executable : nil
        }
        return ExecutableLocator.find(step.executable, path: path, extraDirectories: entry.defaultDirectories)
    }
}

/// A bounded terminal transcript: the newest bytes win.
public struct Transcript: Sendable, Equatable {
    public private(set) var data = Data()
    public let limit: Int

    public init(limit: Int = 256 * 1024) { self.limit = limit }

    public mutating func append(_ chunk: Data) {
        data.append(chunk)
        if data.count > limit { data = Data(data.suffix(limit)) }
    }

    public mutating func reset() { data = Data() }
}
