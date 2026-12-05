import CryptoKit
import Foundation

package struct TVPortBackend: Sendable {
    package static let script = "tvport/backend.py"
    package static let version = "a3272fd"
    package static let commit = "a3272fd215de1472e254f37f9f7153a40c740a65"
    package static let archiveDigest = "b0beca8e1f4c75145136ab9363111c84df08659366dd9db7b83393d06c517d8d"
    private static let source = URL(string: "https://codeload.github.com/68hctmzzjf-svg/TVPort/zip")!
    // The separate install and device-signing commands are pending their first upstream release.
    package static let releaseURL: URL? = nil
    package static let commitURL = source.appendingPathComponent(commit)

    package let tree: URL
    package let data: URL
    package let python: String

    package init(tree: URL, data: URL, python: String) {
        self.tree = tree
        self.data = data
        self.python = python
    }

    package enum Failure: LocalizedError {
        case incompatibleVersion
        case missingPython
        case invalidSource(String)
        case invalidArtifact
        case malformedOutput
        case command(String)

        package var errorDescription: String? {
            switch self {
            case .incompatibleVersion: return "Install TVPort \(TVPortBackend.version) from the launcher. This engine revision is incompatible."
            case .missingPython: return "TVPort needs Python 3.9 or later to start. Select Xcode or install Python, then try again."
            case .invalidSource(let detail): return detail
            case .invalidArtifact: return "TVPort did not produce a valid appletvos app for the selected game."
            case .malformedOutput: return "TVPort returned an unexpected response. Reinstall the supported engine version."
            case .command(let detail): return detail
            }
        }
    }

    package static func isCompatible(_ receipt: UpstreamVersionReceipt?) -> Bool {
        receipt?.commit == commit
    }

    package static func resolvePython(data: URL, runner: ProcessRunner = SystemProcessRunner(),
                                      candidates: [String] = Toolchain.pythonCandidates(),
                                      resources: URL? = BundledTools.resources) throws -> String {
        let venv = data.appendingPathComponent("venv/bin/python3").path
        let system = "/usr/bin/python3"
        let preferred = [venv] + (BundledTools.python(in: resources).map { [$0] } ?? []) + candidates
        var seen = Set<String>()
        func works(_ path: String) -> Bool {
            FileManager.default.isExecutableFile(atPath: path) &&
                runner.capture(ProcessLaunch(executable: path,
                    arguments: ["-I", "-c", "import sys; sys.exit(sys.version_info < (3, 9))"], timeout: 5)).ok
        }
        if let python = preferred.first(where: { $0 != system && seen.insert($0).inserted && works($0) }) { return python }
        if runner.capture(ProcessLaunch(executable: "/usr/bin/xcode-select", arguments: ["-p"], timeout: 5)).ok,
           works(system) { return system }
        throw Failure.missingPython
    }

    package func launch(_ arguments: [String], timeout: TimeInterval,
                        environment inherited: [String: String] = ProcessInfo.processInfo.environment) throws -> ProcessLaunch {
        guard Self.isCompatible(UpstreamVersion.readReceipt(in: tree)),
              UpstreamEngineStore.isUsableTree(tree.path, kind: .tvport) else { throw Failure.incompatibleVersion }
        var environment = inherited.filter { key, _ in
            !key.hasPrefix("DM_") && !key.hasPrefix("TVPORT_")
        }
        environment["TVPORT_DATA"] = data.path
        let toolPaths = [URL(fileURLWithPath: python).deletingLastPathComponent().path,
                         "/opt/homebrew/bin", "/usr/local/bin", "/usr/local/share/dotnet",
                         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".dotnet").path]
        let inheritedPaths = (environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        var seen = Set<String>()
        environment["PATH"] = (toolPaths + inheritedPaths).filter { seen.insert($0).inserted }.joined(separator: ":")
        return ProcessLaunch(executable: python, arguments: ["-I", tree.appendingPathComponent(Self.script).path] + arguments,
                             environment: environment, directory: tree.path, groupPython: python, timeout: timeout)
    }

    package struct Settings: Equatable, Sendable {
        package var docked = false
        package var textureCap = 512
        package var renderScale = 1.0
        package var fps = 0
        package var thermalCap = true
        package var showFPS = false
        package var players = ""
        package init() {}

        package func buildArguments(folder: URL, keys: URL, team: String, signForDevice: String? = nil) -> [String] {
            var args = ["build", folder.path, "--keys", keys.path, "--team", team,
                        "--mode", docked ? "docked" : "handheld", "--texture-cap", String(textureCap),
                        "--render-scale", String(renderScale), "--fps-target", String(fps)]
            if let signForDevice { args += ["--sign-for-device", signForDevice] }
            if !thermalCap { args.append("--no-thermal-cap") }
            if showFPS { args.append("--fps") }
            if !players.isEmpty { args += ["--players", players] }
            return args
        }
    }

    package struct Device: Identifiable, Sendable {
        package let id: String
        package let name: String
        package let model: String?
        package let os: String?
        package let paired: Bool
        package let connected: Bool
        package let developerMode: Bool
        package let hardware: Hardware

        package enum Hardware: Equatable, Sendable { case a10x, a15, unverified }

        package var compatibilityKey: String {
            switch hardware {
            case .a10x: return "tvport.requiresA15"
            case .unverified: return "tvport.unverified"
            case .a15:
                guard let major = os?.split(separator: ".").first.flatMap({ Int($0) }) else { return "tvport.unverified" }
                return major >= 27 ? "tvport.compatible" : "tvport.requiresTVOS27"
            }
        }

        package var compatible: Bool { compatibilityKey == "tvport.compatible" }

        package var available: Bool { paired && connected }
    }

    package static func devices(_ data: Data) throws -> [Device] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let listing = result["devices"] as? [[String: Any]] else { throw Failure.malformedOutput }
        return listing.compactMap { device in
            let properties = device["properties"] as? [String: Any] ?? [:]
            func block(_ legacy: String, _ name: String) -> [String: Any] {
                (device[legacy] as? [String: Any] ?? [:]).merging(properties[name] as? [String: Any] ?? [:]) { old, _ in old }
            }
            let hardware = block("hardwareProperties", "hardware")
            let connection = block("connectionProperties", "connection")
            let state = block("deviceProperties", "state")
            let software = block("deviceProperties", "software")
            guard hardware["platform"] as? String == "tvOS", hardware["reality"] as? String == "physical",
                  let udid = hardware["udid"] as? String, !udid.isEmpty else { return nil }
            let chip: Device.Hardware
            switch hardware["productType"] as? String {
            case "AppleTV6,2": chip = .a10x
            case "AppleTV14,1": chip = .a15
            default: chip = .unverified
            }
            let os = software["osVersionNumber"] as? String
                ?? (software["osVersionNumber"] as? [String: Any])?["stringValue"] as? String
            return Device(id: udid, name: state["name"] as? String ?? hardware["marketingName"] as? String ?? "Apple TV",
                          model: hardware["marketingName"] as? String, os: os,
                          paired: connection["pairingState"] as? String == "paired",
                          connected: connection["tunnelState"] as? String == "connected",
                          developerMode: (state["developerModeStatus"] ?? software["developerModeStatus"]) as? String == "enabled",
                          hardware: chip)
        }
    }

    package struct Doctor: Decodable, Sendable {
        package struct Check: Decodable, Sendable {
            package let name: String
            package let ok: Bool
            package let detail: String
            package let fix: String
            package let command: String
        }
        package let checks: [Check]
        package let ready: Bool
        package let canSetUp: Bool
        private enum CodingKeys: String, CodingKey {
            case checks, ready
            case canSetUp = "can_set_up"
        }
    }

    package struct Inspection: Decodable, Sendable {
        package let titleID: String
        package let renderScale: Bool
        package let frameStep: Bool
        package let fpsTarget: Int
        package let prepared: Bool
        package let bundleID: String?
        private enum CodingKeys: String, CodingKey {
            case titleID = "title_id"
            case bundleID = "bundle_id"
            case renderScale = "render_scale"
            case frameStep = "frame_step"
            case fpsTarget = "fps_target"
            case prepared
        }
    }

    package struct Event: Decodable, Sendable {
        package let event: String
        package let name: String?
        package let line: String?
        package let message: String?
        package let value: Double?
        package let app: String?
        package let bundleID: String?
        package let installed: Bool?
        private enum CodingKeys: String, CodingKey {
            case event, name, line, message, value, app, installed
            case bundleID = "bundle_id"
        }
    }

    package struct Backup: Decodable, Sendable {
        package let state: String
        package let folder: String?
        package let files: Int
    }

    package struct LaunchReceipt: Decodable, Sendable { package let launched: String }

    package struct Diagnostics: Decodable, Sendable {
        package let verdicts: [String]
        package let log: String
    }

    private struct ErrorResponse: Decodable { let error: String }

    package static func response<T: Decodable>(_ type: T.Type, result: ProcessResult) throws -> T {
        if result.timedOut { throw Failure.command("TVPort did not respond within the time limit.") }
        let bytes = Data(result.out.utf8)
        if let error = try? JSONDecoder().decode(ErrorResponse.self, from: bytes) { throw Failure.command(error.error) }
        guard result.ok else {
            let detail = result.started ? result.err : result.out
            throw Failure.command(detail.isEmpty ? "TVPort exited with status \(result.status)." : detail)
        }
        guard let response = try? JSONDecoder().decode(type, from: bytes) else { throw Failure.malformedOutput }
        return response
    }

    package static func titleIsSupported(_ titleID: String, in tree: URL) -> Bool {
        guard let id = MacNativeGamesBuilder.normalizedHex16(titleID) else { return false }
        return FileManager.default.fileExists(atPath: tree.appendingPathComponent("dm/games/\(id)/game.tsv").path)
    }

    package static func stage(sources: [URL], titleID: String, root: URL) throws -> URL {
        let fm = FileManager.default
        let filenames = sources.map { $0.lastPathComponent.lowercased() }
        guard let title = MacNativeGamesBuilder.normalizedHex16(titleID), !sources.isEmpty,
              Set(filenames).count == sources.count else {
            throw Failure.invalidSource("Select a base game and give each package a distinct filename.")
        }
        var digest = SHA256()
        for source in sources {
            guard ["nsp", "xci", "nsz", "xcz"].contains(source.pathExtension.lowercased()) else {
                throw Failure.invalidSource("TVPort needs NSP, XCI, NSZ or XCZ game packages.")
            }
            let values = try source.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
            guard values.isRegularFile == true, let size = values.fileSize, let date = values.contentModificationDate else {
                throw Failure.invalidSource("A selected game package is missing or unreadable.")
            }
            for field in [source.path, String(size), String(date.timeIntervalSince1970)] {
                digest.update(data: Data(field.utf8))
                digest.update(data: Data([0]))
            }
        }
        let signature = digest.finalize().map { String(format: "%02x", $0) }.joined()
        let folder = root.appendingPathComponent(Self.commit).appendingPathComponent(title).appendingPathComponent(signature)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for source in sources {
            let target = folder.appendingPathComponent(source.lastPathComponent)
            if (try? fm.destinationOfSymbolicLink(atPath: target.path)) == source.path { continue }
            try fm.createSymbolicLink(at: target, withDestinationURL: source)
        }
        return folder
    }

    package static func artifact(event: Event, folder: URL, titleID: String) throws -> URL {
        guard event.event == "done", let path = event.app, let bundle = event.bundleID else { throw Failure.invalidArtifact }
        let app = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let expected = artifactPath(folder: folder, titleID: titleID)
        guard app.path == expected.path, validArtifact(app, bundle: bundle) else { throw Failure.invalidArtifact }
        return app
    }

    package static func artifactPath(folder: URL, titleID: String) -> URL {
        folder.resolvingSymlinksInPath().appendingPathComponent("\(titleID.uppercased())_build/tvport-derived/Build/Products/Release-appletvos/DmIOS.app")
    }

    package static func validArtifact(_ app: URL, bundle: String) -> Bool {
        guard ShellInstall.isValidBundleID(bundle) else { return false }
        let plist = app.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == bundle,
              info["CFBundleSupportedPlatforms"] as? [String] == ["AppleTVOS"],
              let executable = info["CFBundleExecutable"] as? String, executable == URL(fileURLWithPath: executable).lastPathComponent,
              FileManager.default.isExecutableFile(atPath: app.appendingPathComponent(executable).path) else {
            return false
        }
        return true
    }
}
