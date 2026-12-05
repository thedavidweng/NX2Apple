import Foundation
import XCTest
@testable import NXCore
@testable import NXModel

@MainActor
final class TVPortSessionTests: XCTestCase {
    nonisolated private static let title = "0100000000010000"
    nonisolated private static let bundle = "dev.tvport.demo.g0100000000010000"


    private final class BuildProcess: RunningProcess {
        let processIdentifier: Int32 = 4242
        let isRunning = true
    }

    private final class State: @unchecked Sendable {
        var doctorReady = true
        var discovery = ProcessResult()
        var installed = true
        var reportedBundle: String? = TVPortSessionTests.bundle
        var backup = ProcessResult(status: 1)
        var send: ((Data) -> Void)?
        var finish: ((Int32) -> Void)?
        var stopped: [Int32] = []
    }

    private struct Fixture {
        let root: URL
        let tree: URL
        let source: URL
        let folder: URL
        let app: URL
        let romfs: URL
        let runner: FakeProcessRunner
        let state: State

        @MainActor func session(titleID: String = TVPortSessionTests.title) -> TVPortSession {
            TVPortSession(titleID: titleID, sources: [source], root: root, runner: runner,
                          home: root.appendingPathComponent("home"), endGroup: { state.stopped.append($0) })
        }

        func send(_ line: String) { state.send?(Data((line + "\n").utf8)) }

        func backupFolder(cloud: Bool) -> URL {
            let parent = cloud
                ? root.appendingPathComponent("home/Library/Mobile Documents/com~apple~CloudDocs/TVPort Saves/\(TVPortSessionTests.title)")
                : folder.appendingPathComponent("\(TVPortSessionTests.title)_build/save-backups")
            return parent.appendingPathComponent("2026-12-01-120000")
        }
    }

    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tvport-session-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        func write(_ path: URL, _ data: Data = Data([1])) throws {
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: path)
        }
        let tree = root.appendingPathComponent("engine")
        for name in EngineUpstream.descriptor(for: .tvport).requiredTools + ["dm/games/\(Self.title)/game.tsv"] {
            try write(tree.appendingPathComponent(name))
        }
        try UpstreamVersion.writeReceipt(.init(commit: TVPortBackend.commit, version: TVPortBackend.version, installedAt: ""), to: tree)
        let source = root.appendingPathComponent("base.nsp")
        try write(source)
        let python = root.appendingPathComponent("runtime/\(TVPortBackend.commit)/venv/bin/python3")
        try write(python)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        let folder = try TVPortBackend.stage(sources: [source], titleID: Self.title, root: root.appendingPathComponent("games"))
        let app = TVPortBackend.artifactPath(folder: folder, titleID: Self.title)
        let executable = app.appendingPathComponent("DmIOS")
        try write(executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let plist: [String: Any] = ["CFBundleIdentifier": Self.bundle, "CFBundleSupportedPlatforms": ["AppleTVOS"], "CFBundleExecutable": "DmIOS"]
        try write(app.appendingPathComponent("Info.plist"), PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0))
        let built = folder.appendingPathComponent(Self.title + "_build")
        try FileManager.default.createDirectory(at: built.appendingPathComponent("patched_v0"), withIntermediateDirectories: true)
        let romfs = built.appendingPathComponent("extract/v0/RomFS.img")
        try write(romfs)

        let runner = FakeProcessRunner()
        let state = State()
        let title = Self.title, bundle = Self.bundle
        runner.answer = { command in
            let args = command.arguments
            if args.contains("devicectl") {
                guard let index = args.firstIndex(of: "--json-output") else { return ProcessResult(status: 1) }
                let json: String
                if args.contains("devices") {
                    guard state.discovery.ok else { return state.discovery }
                    json = #"{"result":{"devices":[{"hardwareProperties":{"platform":"tvOS","reality":"physical","udid":"tv-a","productType":"AppleTV14,1"},"connectionProperties":{"pairingState":"paired","tunnelState":"connected"},"deviceProperties":{"name":"Test TV","osVersionNumber":"27.2","developerModeStatus":"enabled"}}]}}"#
                } else {
                    let apps = state.installed ? #"{"bundleIdentifier":"\#(bundle)","name":"Game"}"# : ""
                    json = #"{"result":{"apps":[\#(apps)]}}"#
                }
                do { try Data(json.utf8).write(to: URL(fileURLWithPath: args[index + 1])); return ProcessResult() }
                catch { return ProcessResult(status: 1, err: error.localizedDescription) }
            }
            switch args.dropFirst(2).first {
            case "doctor":
                let ok = state.doctorReady
                return ProcessResult(out: #"{"ready":\#(ok),"can_set_up":true,"checks":[{"name":"Python","ok":\#(ok),"detail":"","fix":"","command":""}]}"#)
            case "inspect":
                let result: [String: Any] = ["title_id": title, "frame_step": true, "render_scale": true,
                                             "prepared": true, "fps_target": 30, "bundle_id": state.reportedBundle as Any? ?? NSNull()]
                return ProcessResult(out: String(decoding: try! JSONSerialization.data(withJSONObject: result), as: UTF8.self))
            case "launch": return ProcessResult(out: #"{"launched":"\#(bundle)"}"#)
            case "diagnose": return ProcessResult(out: #"{"verdicts":["Running"],"log":"Test log"}"#)
            case "backup": return state.backup
            default: return ProcessResult()
            }
        }
        runner.startAnswer = { _, send, finish in
            state.send = send
            state.finish = finish
            return BuildProcess()
        }
        return Fixture(root: root, tree: tree, source: source, folder: folder, app: app, romfs: romfs, runner: runner, state: state)
    }

    private func waitFor(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<250 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Session operation did not complete", file: file, line: line)
    }

    private func refresh(_ session: TVPortSession, _ fixture: Fixture) async {
        session.refresh(engine: fixture.tree)
        await waitFor { !session.busy }
    }

    private func select(_ session: TVPortSession) async throws -> TVPortBackend.Device {
        let device = try XCTUnwrap(session.devices.first)
        session.selectDevice(device)
        await waitFor { session.deviceApps != nil }
        return device
    }

    func testRefreshLoadsRequirementsAndArtifact() async throws {
        let f = try fixture(), s = f.session()
        await refresh(s, f)
        XCTAssertEqual(s.doctor?.ready, true)
        XCTAssertEqual(s.artifact?.path, f.app.path)
        XCTAssertEqual(s.inspection?.titleID, Self.title)
        XCTAssertEqual(s.devices.map(\.name), ["Test TV"])
    }

    func testDiscoveryTimeoutKeepsBuildOnlyAndSetupAvailable() async throws {
        let f = try fixture(), s = f.session()
        f.state.discovery = ProcessResult(timedOut: true)
        f.state.doctorReady = false
        await refresh(s, f)
        XCTAssertTrue(s.devices.isEmpty)
        XCTAssertTrue(s.status.contains("discovery failed"))
        XCTAssertEqual(s.doctor?.canSetUp, true)
        XCTAssertEqual(s.inspection?.titleID, Self.title)
        XCTAssertEqual(s.artifact?.path, f.app.path)

        s.preparePython()
        XCTAssertEqual(f.runner.launches.last?.arguments.last, "setup")
        f.state.doctorReady = true
        f.send(#"{"event":"done"}"#)
        f.state.finish?(0)
        await waitFor { !s.busy && s.doctor?.ready == true }
        s.build(keys: f.source.path, team: "ABCD012345", settings: .init(), device: nil)
        XCTAssertTrue(s.busy)
        XCTAssertFalse(f.runner.launches.last?.arguments.contains("--sign-for-device") ?? true)
        f.state.finish?(1)
        await waitFor { !s.busy }
    }

    func testRejectsIncompatibleEngineAndUnknownTitleBeforeInvokingBackend() async throws {
        let f = try fixture()
        let unsupported = f.session(titleID: "0100000000020000")
        await refresh(unsupported, f)
        XCTAssertTrue(unsupported.status.contains("no profile"))
        try UpstreamVersion.writeReceipt(.init(commit: "old", version: "old", installedAt: ""), to: f.tree)
        let incompatible = f.session()
        await refresh(incompatible, f)
        XCTAssertTrue(incompatible.status.contains("incompatible"))
        XCTAssertTrue(f.runner.launches.isEmpty)
    }

    func testBuildStreamsStageProgressLogAndValidatesDone() async throws {
        let f = try fixture(), s = f.session()
        await refresh(s, f)
        s.build(keys: f.source.path, team: "ABCD012345", settings: .init(), device: s.devices.first)
        XCTAssertTrue(f.runner.launches.last?.arguments.contains("--sign-for-device") == true)
        f.send(#"{"event":"stage","name":"Compiling"}"#)
        f.send(#"{"event":"progress","value":0.42}"#)
        f.send(#"{"event":"log","line":"Compiler output"}"#)
        await waitFor { s.progress == 0.42 && s.log.contains("Compiler output") }
        XCTAssertEqual(s.status, "Compiling")
        let done = try JSONSerialization.data(withJSONObject: ["event": "done", "app": f.app.path, "bundle_id": Self.bundle])
        f.state.send?(done)
        f.state.finish?(0)
        await waitFor { !s.busy && s.artifact != nil }
        XCTAssertEqual(s.artifact?.path, f.app.path)
    }

    func testBuildReportsStructuredFailureMalformedJSONTimeoutAndCancellation() async throws {
        let f = try fixture(), s = f.session()
        await refresh(s, f)
        for (line, code, wanted) in [
            (#"{"event":"error","message":"Signing failed"}"#, Int32(1), "Signing failed"),
            ("broken JSON", 0, "unexpected response"),
            ("", 124, "time limit"),
        ] {
            s.build(keys: f.source.path, team: "ABCD012345", settings: .init(), device: nil)
            if !line.isEmpty { f.send(line) }
            if code == 0 { f.send(#"{"event":"done"}"#) }
            f.state.finish?(code)
            await waitFor { !s.busy }
            XCTAssertTrue(s.status.contains(wanted), s.status)
        }
        s.build(keys: f.source.path, team: "ABCD012345", settings: .init(), device: nil)
        XCTAssertTrue(s.canCancel)
        XCTAssertNotNil(f.runner.launches.last?.groupPython)
        s.cancel()
        s.cancel()
        XCTAssertEqual(f.state.stopped, [4242])
        f.state.finish?(15)
        await waitFor { !s.busy }
        XCTAssertEqual(s.status, "Stopped")
    }

    func testInstallReceiptSurvivesReopenAndLocalCleanupUntilAppIsRemoved() async throws {
        let f = try fixture(), s = f.session()
        await refresh(s, f)
        let device = try await select(s)
        XCTAssertFalse(s.canLaunch(device))
        s.install(on: device)
        XCTAssertTrue(s.busy, s.status)
        f.send(#"{"event":"done","bundle_id":"\#(Self.bundle)","installed":true}"#)
        f.state.finish?(0)
        await waitFor { !s.busy }
        XCTAssertTrue(s.canLaunch(device), s.status)

        try FileManager.default.removeItem(at: f.app)
        f.state.reportedBundle = nil
        let reopened = f.session()
        await refresh(reopened, f)
        let selected = try await select(reopened)
        XCTAssertNil(reopened.artifact)
        XCTAssertTrue(reopened.canLaunch(selected), reopened.status)
        reopened.launch(on: selected)
        await waitFor { !reopened.busy }
        XCTAssertEqual(reopened.installation?.launched, true)
        reopened.showDiagnostics(on: selected)
        await waitFor { !reopened.busy }
        XCTAssertEqual(reopened.log, "Running\nTest log")
        XCTAssertEqual(f.runner.launches.filter { $0.arguments.dropFirst(2).first == "install" }.count, 1)

        f.state.installed = false
        _ = try await select(reopened)
        XCTAssertFalse(reopened.canAccess(selected))
        f.state.installed = true
        _ = try await select(reopened)
        XCTAssertFalse(reopened.canLaunch(selected), "An absent app must invalidate the persisted receipt")
    }

    func testChangedLocalRomFSInvalidatesReceipt() async throws {
        let f = try fixture(), s = f.session()
        await refresh(s, f)
        let device = try await select(s)
        s.install(on: device)
        f.send(#"{"event":"done","bundle_id":"\#(Self.bundle)","installed":true}"#)
        f.state.finish?(0)
        await waitFor { !s.busy }
        XCTAssertTrue(s.canLaunch(device), s.status)
        try Data([1, 2]).write(to: f.romfs)
        let reopened = f.session()
        await refresh(reopened, f)
        let selected = try await select(reopened)
        XCTAssertTrue(reopened.canAccess(selected))
        XCTAssertFalse(reopened.canLaunch(selected))
    }

    func testARebuildInvalidatesTheReceiptEvenIfNoArtifactIsPublished() async throws {
        let f = try fixture(), s = f.session()
        await refresh(s, f)
        let device = try await select(s)
        s.install(on: device)
        f.send(#"{"event":"done","bundle_id":"\#(Self.bundle)","installed":true}"#)
        f.state.finish?(0)
        await waitFor { !s.busy }
        XCTAssertTrue(s.canLaunch(device), s.status)

        s.build(keys: f.source.path, team: "ABCD012345", settings: .init(), device: device)
        f.state.finish?(124)
        await waitFor { !s.busy }
        let reopened = f.session()
        await refresh(reopened, f)
        let selected = try await select(reopened)
        XCTAssertTrue(reopened.canAccess(selected))
        XCTAssertFalse(reopened.canLaunch(selected))
    }

    func testLocalAndUnchangedICloudBackupsAndArchiveValidation() async throws {
        let f = try fixture(), s = f.session()
        await refresh(s, f)
        let device = try await select(s)
        let identity = TVPortSaveArchive.Identity(titleID: Self.title, bundleID: Self.bundle)
        for cloud in [false, true] {
            let folder = f.backupFolder(cloud: cloud)
            let data = folder.appendingPathComponent("save.p-player/progress")
            try FileManager.default.createDirectory(at: data.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1, 2, 3]).write(to: data)
            try Data(#"{"save.p-player/progress":[3,null]}"#.utf8).write(to: folder.appendingPathComponent("tvport-manifest.json"))
            f.state.backup = try backupResponse(cloud ? "unchanged" : "backed-up", folder)
            s.backUp(on: device)
            await waitFor { !s.busy }
            XCTAssertEqual(s.status, "")
            let archive = try XCTUnwrap(s.backup)
            try TVPortSaveArchive.validate(archive, identity: identity)
            XCTAssertThrowsError(try TVPortSaveArchive.validate(archive, identity: .init(titleID: Self.title, bundleID: Self.bundle + ".other")))
            try Data([3, 2, 1]).write(to: archive.appendingPathComponent("save.p-player/progress"))
            XCTAssertThrowsError(try TVPortSaveArchive.validate(archive, identity: identity))
            try Data([1]).write(to: data)
            s.backUp(on: device)
            await waitFor { !s.busy }
            XCTAssertFalse(s.status.isEmpty, "A truncated source must not be exported")
        }
    }

    func testBackupReportsStatesAndRejectsForeignOrEscapingPaths() async throws {
        let f = try fixture(), s = f.session()
        await refresh(s, f)
        let device = try await select(s)
        for (state, message) in [("none", "no committed saves"), ("busy", "finish saving"), ("unavailable", "could not be reached")] {
            f.state.backup = try backupResponse(state, nil)
            s.backUp(on: device)
            await waitFor { !s.busy }
            XCTAssertTrue(s.status.contains(message), s.status)
            XCTAssertNil(s.backup)
        }
        let cloud = f.backupFolder(cloud: true)
        try FileManager.default.createDirectory(at: cloud.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: cloud, withDestinationURL: f.root)
        for path in [f.root, cloud] {
            f.state.backup = try backupResponse("unchanged", path)
            s.backUp(on: device)
            await waitFor { !s.busy }
            XCTAssertTrue(s.status.contains("unexpected response"))
            XCTAssertNil(s.backup)
        }
    }

    private func backupResponse(_ state: String, _ folder: URL?) throws -> ProcessResult {
        let bytes = try JSONSerialization.data(withJSONObject: ["state": state, "folder": folder?.path as Any? ?? NSNull(), "files": folder == nil ? 0 : 1])
        return ProcessResult(out: String(decoding: bytes, as: UTF8.self))
    }
}
