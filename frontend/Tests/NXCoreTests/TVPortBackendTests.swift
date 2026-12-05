import Darwin
import Foundation
import XCTest
@testable import NXCore

final class TVPortBackendTests: XCTestCase {
    private let title = "0100000000010000"
    private let bundle = "dev.tvport.demo.g0100000000010000"

    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    func testRegistrationAndPinAreSeparateFromNxnative() throws {
        let store = UpstreamEngineStore(root: try temporary())
        let tree = try XCTUnwrap(store.directory(for: .tvport))
        XCTAssertEqual(tree.lastPathComponent, TVPortBackend.commit)
        XCTAssertEqual(tree.deletingLastPathComponent().lastPathComponent, "tvport")
        XCTAssertNil(store.directory(for: .nxnative))
        XCTAssertTrue(EngineUpstreamKind.tvport.supportsTVOS)
        XCTAssertFalse(EngineUpstreamKind.tvport.supportsIOS)
        XCTAssertFalse(EngineUpstreamKind.tvport.supportsMac)
        XCTAssertFalse(EngineUpstream.availableOnMac().contains(.tvport))

        for name in EngineUpstream.descriptor(for: .tvport).requiredTools {
            let url = tree.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        let backend = TVPortBackend(tree: tree, data: tree.appendingPathComponent("runtime"), python: "/usr/bin/python3")
        let old = UpstreamVersionReceipt(commit: "0b0c2d657d73119afe402592401d7d8861a8e691", version: "v1.0", installedAt: "")
        try UpstreamVersion.writeReceipt(old, to: tree)
        XCTAssertThrowsError(try backend.launch(["devices"], timeout: 10))
        XCTAssertNil(store.usableDirectory(for: .tvport))

        let pinned = UpstreamVersionReceipt(commit: TVPortBackend.commit, version: TVPortBackend.version, installedAt: "")
        try UpstreamVersion.writeReceipt(pinned, to: tree)
        XCTAssertEqual(store.usableDirectory(for: .tvport)?.path, tree.path)
        let launch = try backend.launch(["devices"], timeout: 10,
                                        environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin", "DM_GAME": "other"])
        let dotnet = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".dotnet").path
        XCTAssertEqual(launch.environment?["PATH"], "/usr/bin:/opt/homebrew/bin:/usr/local/bin:/usr/local/share/dotnet:\(dotnet):/bin:/usr/sbin:/sbin")
        XCTAssertEqual(launch.arguments, ["-I", tree.appendingPathComponent(TVPortBackend.script).path, "devices"])
        XCTAssertEqual(launch.groupPython, "/usr/bin/python3")
        XCTAssertEqual(launch.environment?["TVPORT_DATA"], tree.appendingPathComponent("runtime").path)
        XCTAssertNil(launch.environment?["DM_GAME"])
    }

    func testSystemPythonProbeRequiresSelectedXcode() throws {
        let root = try temporary()
        let runner = FakeProcessRunner()
        runner.answer = { _ in ProcessResult(status: 1) }
        XCTAssertThrowsError(try TVPortBackend.resolvePython(data: root, runner: runner, candidates: ["/usr/bin/python3"], resources: nil))
        XCTAssertEqual(runner.launches.map(\.executable), ["/usr/bin/xcode-select"])

        runner.answer = { _ in ProcessResult() }
        XCTAssertEqual(try TVPortBackend.resolvePython(data: root, runner: runner, candidates: [], resources: nil), "/usr/bin/python3")
        XCTAssertEqual(runner.launches.suffix(2).map(\.executable), ["/usr/bin/xcode-select", "/usr/bin/python3"])
        XCTAssertTrue(try XCTUnwrap(runner.launches.last?.arguments.last).contains("(3, 9)"))
    }

    func testBuildArgumentsSeparateSigningFromInstallation() throws {
        var settings = TVPortBackend.Settings()
        settings.docked = true
        settings.fps = 30
        settings.players = "One, Two"
        settings.renderScale = 0.75
        settings.thermalCap = false
        let args = settings.buildArguments(folder: URL(fileURLWithPath: "/tmp/game path"), keys: URL(fileURLWithPath: "/tmp/key path"),
                                           team: "ABCD012345", signForDevice: "tv")
        XCTAssertEqual(args, ["build", "/tmp/game path", "--keys", "/tmp/key path", "--team", "ABCD012345",
                              "--mode", "docked", "--texture-cap", "512", "--render-scale", "0.75", "--fps-target", "30",
                              "--sign-for-device", "tv", "--no-thermal-cap", "--players", "One, Two"])
    }

    func testDeviceContractAndUnverifiedHardware() throws {
        let raw = """
        {"result":{"devices":[
          {"hardwareProperties":{"udid":"1","platform":"tvOS","reality":"physical","productType":"AppleTV6,2"},"connectionProperties":{"pairingState":"paired","tunnelState":"disconnected"},"deviceProperties":{"osVersionNumber":"26.6.1"}},
          {"properties":{"hardware":{"udid":"2","platform":"tvOS","reality":"physical","productType":"AppleTV14,1"},"connection":{"pairingState":"paired","tunnelState":"connected"},"software":{"osVersionNumber":{"stringValue":"27.2"},"developerModeStatus":"enabled"}}},
          {"hardwareProperties":{"udid":"3","platform":"tvOS","reality":"physical","productType":"AppleTV99,9"},"deviceProperties":{"osVersionNumber":"38.1"}},
          {"hardwareProperties":{"udid":"4","platform":"tvOS","reality":"simulated","productType":"AppleTV14,1"}}
        ]}}
        """
        let devices = try TVPortBackend.devices(Data(raw.utf8))
        XCTAssertEqual(devices.map(\.hardware), [.a10x, .a15, .unverified])
        XCTAssertEqual(devices.map(\.compatible), [false, true, false])
        XCTAssertEqual(devices.map(\.paired), [true, true, false])
        XCTAssertEqual(devices.map(\.available), [false, true, false])
        XCTAssertTrue(devices[1].developerMode)
    }

    func testBackendErrorsAndBrokenContract() throws {
        for detail in ["No signing team", "The Apple TV did not answer.", "The Apple TV did not confirm the game files."] {
            let bytes = try JSONSerialization.data(withJSONObject: ["error": detail])
            XCTAssertThrowsError(try TVPortBackend.response(TVPortBackend.LaunchReceipt.self,
                                                           result: ProcessResult(status: 1, out: String(decoding: bytes, as: UTF8.self)))) {
                XCTAssertEqual($0.localizedDescription, detail)
            }
        }
        XCTAssertThrowsError(try TVPortBackend.response(TVPortBackend.LaunchReceipt.self, result: ProcessResult(out: "unexpected console log")))
        XCTAssertThrowsError(try TVPortBackend.response(TVPortBackend.LaunchReceipt.self, result: ProcessResult(timedOut: true)))
    }

    func testStagingLeavesOldBuildAndInputsOutsideTVPortAlone() throws {
        let root = try temporary()
        let base = root.appendingPathComponent("base [v0].nsp")
        let update = root.appendingPathComponent("update [v65536].nsp")
        try Data([1]).write(to: base)
        try Data([2]).write(to: update)
        let workspace = root.appendingPathComponent("tvport")
        let folder = try TVPortBackend.stage(sources: [base, update], titleID: title, root: workspace)
        XCTAssertEqual(try TVPortBackend.stage(sources: [base, update], titleID: title, root: workspace).path, folder.path)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["base [v0].nsp", "update [v65536].nsp"])
        try Data([3, 4]).write(to: update)
        let newFolder = try TVPortBackend.stage(sources: [base, update], titleID: title, root: workspace)
        XCTAssertNotEqual(folder, newFolder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(title + "_build").path))
        XCTAssertThrowsError(try TVPortBackend.stage(sources: [base, base], titleID: title, root: workspace))
    }

    func testArtifactRejectsIOSAndUnrelatedPaths() throws {
        let folder = try temporary()
        let app = TVPortBackend.artifactPath(folder: folder, titleID: title)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let executable = app.appendingPathComponent("DmIOS")
        try Data([1]).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        func writePlist(platform: String) throws {
            let fields: [String: Any] = ["CFBundleIdentifier": bundle, "CFBundleSupportedPlatforms": [platform], "CFBundleExecutable": "DmIOS"]
            try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0).write(to: app.appendingPathComponent("Info.plist"))
        }
        let bytes = try JSONSerialization.data(withJSONObject: ["event": "done", "app": app.path, "bundle_id": bundle])
        let event = try JSONDecoder().decode(TVPortBackend.Event.self, from: bytes)
        try writePlist(platform: "iPhoneOS")
        XCTAssertThrowsError(try TVPortBackend.artifact(event: event, folder: folder, titleID: title))
        try writePlist(platform: "AppleTVOS")
        XCTAssertEqual(try TVPortBackend.artifact(event: event, folder: folder, titleID: title).path, app.path)
        XCTAssertThrowsError(try TVPortBackend.artifact(event: event, folder: folder, titleID: "0100000000020000"))
    }

    func testBackupKeepsPlayerIdentityAndRejectsChanges() throws {
        let root = try temporary()
        let source = root.appendingPathComponent("incoming")
        let player = source.appendingPathComponent("save.p-player-two")
        try FileManager.default.createDirectory(at: player, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: player.appendingPathComponent("progress"))
        let identity = TVPortSaveArchive.Identity(titleID: title, bundleID: bundle)
        let archives = root.appendingPathComponent("archives")
        try Data(#"{"save.p-player-two/progress":[3,null]}"#.utf8).write(to: source.appendingPathComponent("tvport-manifest.json"))
        let archive = try TVPortSaveArchive.export(from: source, to: archives, identity: identity, expectedCount: 1)
        try TVPortSaveArchive.validate(archive, identity: identity)
        XCTAssertThrowsError(try TVPortSaveArchive.validate(archive, identity: .init(titleID: title, bundleID: bundle + ".other")))
        let progress = archive.appendingPathComponent("save.p-player-two/progress")
        XCTAssertEqual(try Data(contentsOf: progress), Data([1, 2, 3]))
        try Data([1, 2, 4]).write(to: progress)
        XCTAssertThrowsError(try TVPortSaveArchive.validate(archive, identity: identity))
        try FileManager.default.createSymbolicLink(at: player.appendingPathComponent("outside"), withDestinationURL: progress)
        XCTAssertThrowsError(try TVPortSaveArchive.export(from: source, to: archives, identity: identity, expectedCount: 2))
    }

    func testPinnedSourceArchiveCLI() throws {
        guard let path = ProcessInfo.processInfo.environment["NX_TVPORT_TEST_ARCHIVE"] else {
            throw XCTSkip("Set NX_TVPORT_TEST_ARCHIVE to the pinned TVPort source ZIP")
        }
        let root = try temporary()
        let store = UpstreamEngineStore(root: root.appendingPathComponent("upstreams"))
        let engine = try store.install(zip: URL(fileURLWithPath: path), kind: .tvport)
        XCTAssertEqual(store.usableDirectory(for: .tvport), engine)
        let data = root.appendingPathComponent("runtime")
        let backend = TVPortBackend(tree: engine, data: data, python: try TVPortBackend.resolvePython(data: data))
        let runner = SystemProcessRunner()
        let flags = [
            "build": ["--sign-for-device", "--keys", "--team", "--texture-cap", "--fps-target", "--players"],
            "install": ["--device", "--bundle"], "launch": ["--device", "--bundle"],
            "backup": ["--device", "--bundle"], "inspect": ["folder"], "doctor": ["usage:"]
        ]
        for (command, expected) in flags {
            let result = runner.capture(try backend.launch([command, "--help"], timeout: 15))
            XCTAssertTrue(result.ok, result.err)
            for flag in expected { XCTAssertTrue(result.out.contains(flag), flag) }
        }
        let badCLI = runner.capture(try backend.launch(["build"], timeout: 15))
        XCTAssertEqual(badCLI.status, 2)
        XCTAssertTrue(badCLI.out.isEmpty)
        XCTAssertTrue(badCLI.err.contains("folder"))
    }

    func testProcessDeadlineTerminatesChildAndKeepsStderrSeparate() throws {
        let root = try temporary()
        let python = try TVPortBackend.resolvePython(data: root)
        let stopped = root.appendingPathComponent("child-stopped")
        let code = """
        import subprocess, sys
        p = subprocess.Popen([sys.executable, "-c", "import pathlib,signal,sys,time; signal.signal(signal.SIGTERM, lambda *_: (pathlib.Path(sys.argv[1]).touch(), sys.exit(0))); print('ready',flush=True); time.sleep(30)", sys.argv[1]], stdout=subprocess.PIPE)
        print(p.stdout.readline().decode().strip(),flush=True)
        print("diagnostic",file=sys.stderr,flush=True)
        p.wait()
        """
        let result = SystemProcessRunner().capture(ProcessLaunch(executable: python, arguments: ["-I", "-c", code, stopped.path],
                                                                 groupPython: python, timeout: 2))
        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.out, "ready\n")
        XCTAssertEqual(result.err, "diagnostic\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stopped.path))
    }
}
