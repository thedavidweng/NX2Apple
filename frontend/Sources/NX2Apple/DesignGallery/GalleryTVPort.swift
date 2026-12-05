import Foundation
import SwiftUI
import NXCore
import NXModel

extension GalleryFixtures {
    func tvportSheet(game: LibraryGame, stores: LauncherStores, selectedDevice: String) -> AnyView {
        let upstreams = directory.appendingPathComponent("upstreams")
        let install = UpstreamEngineStore(root: upstreams)
        guard let engine = install.directory(for: .tvport) else { preconditionFailure("TVPort needs an external engine tree") }

        var game = game
        let source = directory.appendingPathComponent("Synthetic.nsp")
        let keys = directory.appendingPathComponent("prod.keys")
        let launcherPython = directory.appendingPathComponent("tvport/runtime/\(TVPortBackend.commit)/venv/bin/python3")
        let markers = EngineUpstream.descriptor(for: .tvport).requiredTools + ["dm/games/\(game.titleID)/game.tsv"]
        do {
            for file in markers.map({ engine.appendingPathComponent($0) }) + [source, keys, launcherPython] {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: file)
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcherPython.path)
            try UpstreamVersion.writeReceipt(.init(commit: TVPortBackend.commit, version: TVPortBackend.version, installedAt: ""), to: engine)
        } catch {
            preconditionFailure("Could not stage the TVPort gallery fixture: \(error.localizedDescription)")
        }
        game.inputs["base"] = [source.path]
        game.inputs["keys"] = [keys.path]
        let bundle = "dev.tvport.demo.game"
        stores.deviceStore.teams = [.init(id: "DEMO123456", identity: "", name: "Gallery Team")]
        stores.deviceStore.signingTeam = "DEMO123456"
        return AnyView(TVPortSheet(game: game, build: stores.build, signing: stores.deviceStore, engineRoot: upstreams,
                                   galleryDevice: selectedDevice, runner: TVPortGalleryRunner(titleID: game.titleID, bundle: bundle)))
    }
}

private final class TVPortGalleryRunner: GalleryProcessRunner {
    let titleID: String
    let bundle: String

    init(titleID: String, bundle: String) {
        self.titleID = titleID
        self.bundle = bundle
    }

    override func capture(_ launch: ProcessLaunch) -> ProcessResult {
        let args = launch.arguments
        if args.contains("devicectl"), let output = args.firstIndex(of: "--json-output") {
            let json: [String: Any]
            if args.contains("devices") {
                let devices: [[String: Any]] = [
                    device(id: "a10x", name: "Living Room · A10X", product: "AppleTV6,2", os: "27.2"),
                    device(id: "a15-old", name: "Den · A15", product: "AppleTV14,1", os: "26.6"),
                    device(id: "a15", name: "Office · A15", product: "AppleTV14,1", os: "27.2")
                ]
                json = ["result": ["devices": devices]]
            } else {
                json = ["result": ["apps": [["bundleIdentifier": bundle, "name": "Gallery Game"]]]]
            }
            do {
                try JSONSerialization.data(withJSONObject: json).write(to: URL(fileURLWithPath: args[output + 1]))
                return ProcessResult()
            } catch { return .failedToStart(error.localizedDescription) }
        }
        switch args.dropFirst(2).first {
        case "doctor":
            return ProcessResult(out: #"{"checks":[{"name":"Python","ok":false,"detail":"TVPort’s build environment is missing.","fix":"","command":""}],"ready":false,"can_set_up":true}"#)
        case "inspect":
            return ProcessResult(out: #"{"title_id":"\#(titleID)","bundle_id":"\#(bundle)","prepared":true,"render_scale":true,"frame_step":true,"fps_target":30}"#)
        default:
            return args.prefix(2) == ["-I", "-c"] ? ProcessResult() : super.capture(launch)
        }
    }

    private func device(id: String, name: String, product: String, os: String) -> [String: Any] {
        [
            "hardwareProperties": ["platform": "tvOS", "reality": "physical", "udid": id, "productType": product, "marketingName": "Apple TV 4K"],
            "connectionProperties": ["pairingState": "paired", "tunnelState": "connected"],
            "deviceProperties": ["name": name, "osVersionNumber": os, "developerModeStatus": "enabled"]
        ]
    }
}
