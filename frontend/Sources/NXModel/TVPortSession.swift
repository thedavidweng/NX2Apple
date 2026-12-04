import Foundation
import NXCore

@MainActor package final class TVPortSession: ObservableObject {
    @Published package private(set) var busy = false
    @Published package private(set) var devices: [TVPortBackend.Device] = []
    @Published package private(set) var doctor: TVPortBackend.Doctor?
    @Published package private(set) var inspection: TVPortBackend.Inspection?
    @Published package private(set) var artifact: URL?
    @Published package private(set) var status = ""
    @Published package private(set) var progress: Double?
    @Published package private(set) var log = ""
    @Published package private(set) var backup: URL?
    @Published package private(set) var installation: Installation?
    @Published package private(set) var deviceApps: Set<String>?

    package struct Installation: Equatable {
        package let device: String
        package let bundle: String
        package var launched = false
    }

    private let titleID: String
    private let sources: [URL]
    private let root: URL
    private let runner: ProcessRunner
    private var backend: TVPortBackend?
    private var folder: URL?
    private var process: RunningProcess?
    private var cancelled = false
    private var receivedError: String?
    private var lastEvent: TVPortBackend.Event?
    private var invalidStream = false
    private var buffer = ""
    private var outputDecoder = UTF8StreamDecoder()
    private var errorDecoder = UTF8StreamDecoder()

    package init(titleID: String, sources: [URL], root: URL, runner: ProcessRunner = SystemProcessRunner()) {
        self.titleID = titleID.uppercased()
        self.sources = sources
        self.root = root
        self.runner = runner
    }

    package func refresh(engine: URL) {
        guard !busy else { return }
        busy = true
        status = ""
        doctor = nil
        artifact = nil
        inspection = nil
        let runner = runner, root = root, sources = sources, titleID = titleID
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                guard TVPortBackend.isCompatible(UpstreamVersion.readReceipt(in: engine)) else {
                    throw TVPortBackend.Failure.incompatibleVersion
                }
                guard TVPortBackend.titleIsSupported(titleID, in: engine) else {
                    throw TVPortBackend.Failure.invalidSource("The selected game has no profile in this TVPort version.")
                }
                let data = root.appendingPathComponent("runtime").appendingPathComponent(TVPortBackend.commit)
                let python = try TVPortBackend.resolvePython(data: data, runner: runner)
                let backend = TVPortBackend(tree: engine, data: data, python: python)
                let folder = try TVPortBackend.stage(sources: sources, titleID: titleID, root: root.appendingPathComponent("games"))
                let doctor = try TVPortBackend.response(TVPortBackend.Doctor.self,
                    result: runner.capture(backend.launch(["doctor"], timeout: 45)))
                guard let data = DeviceTools.discoveryJSON(timeout: 15, runner: runner) else {
                    throw TVPortBackend.Failure.command("Apple TV discovery failed. Check Xcode's Devices and Simulators window.")
                }
                let devices = try TVPortBackend.devices(data)
                let info = try TVPortBackend.response(TVPortBackend.Inspection.self,
                    result: runner.capture(backend.launch(["inspect", folder.path], timeout: 20)))
                guard info.titleID.isEmpty || info.titleID == titleID else {
                    throw TVPortBackend.Failure.invalidSource("The prepared files belong to a different game.")
                }
                return (backend, folder, doctor, devices, info)
            }
            hop { [weak self] in
                guard let self else { return }
                self.busy = false
                switch result {
                case .success(let (backend, folder, doctor, devices, info)):
                    self.backend = backend
                    self.folder = folder
                    self.doctor = doctor
                    self.devices = devices
                    self.inspection = info
                    let app = TVPortBackend.artifactPath(folder: folder, titleID: titleID)
                    if let bundle = info.bundleID, TVPortBackend.validArtifact(app, bundle: bundle) { self.artifact = app }
                case .failure(let error):
                    self.status = error.localizedDescription
                }
            }
        }
    }

    package func preparePython() {
        guard let backend else { return }
        run(["setup"], timeout: 600) { [weak self] _ in
            self?.refresh(engine: backend.tree)
        }
    }

    package func build(keys: String, team: String, settings: TVPortBackend.Settings, device: TVPortBackend.Device?) {
        guard let backend, let folder, let doctor, doctor.checks.allSatisfy({ $0.ok || $0.name == "Apple ID" }),
              team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil,
              FileManager.default.isReadableFile(atPath: keys) else { return }
        artifact = nil
        installation = nil
        let args = settings.buildArguments(folder: folder, keys: URL(fileURLWithPath: keys), team: team,
                                           signForDevice: device.flatMap { $0.available && $0.compatible && $0.developerMode ? $0.id : nil })
        run(args, timeout: 10_800) { [weak self] event in
            guard let self else { return }
            _ = try TVPortBackend.artifact(event: event, folder: folder, titleID: self.titleID)
            self.refresh(engine: backend.tree)
        }
    }

    package func install(on device: TVPortBackend.Device) {
        guard device.available, device.compatible, device.developerMode,
              artifact != nil, let folder, let bundle = inspection?.bundleID else { return }
        installation = nil
        deviceApps = nil
        run(["install", folder.path, "--device", device.id, "--bundle", bundle], timeout: 3_900) { [weak self] event in
            guard event.bundleID == bundle, event.installed == true else { throw TVPortBackend.Failure.malformedOutput }
            self?.installation = Installation(device: device.id, bundle: bundle)
        }
    }

    package func refreshInstalled(on device: TVPortBackend.Device?) {
        deviceApps = nil
        guard let device, device.available else { return }
        let runner = runner
        DispatchQueue.global(qos: .utility).async {
            let json = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
            defer { try? FileManager.default.removeItem(at: json) }
            let control = DeviceControl.xcrun("/usr/bin/xcrun", runner: runner)
            let output = control.run(InstalledApps.listArguments(device: device.id, json: json.path))
            let apps = output.ok ? (try? Data(contentsOf: json)).flatMap(InstalledApps.parse) : nil
            hop { [weak self] in
                guard let self, self.deviceSelection == device.id else { return }
                self.deviceApps = apps.map { Set($0.map(\.bundle)) }
            }
        }
    }

    private var deviceSelection: String?
    package func selectDevice(_ device: TVPortBackend.Device?) {
        deviceSelection = device?.id
        refreshInstalled(on: device)
    }

    package func canAccess(_ device: TVPortBackend.Device) -> Bool {
        guard device.available, device.compatible, device.developerMode, let bundle = inspection?.bundleID else { return false }
        return installation?.device == device.id && installation?.bundle == bundle
            || (deviceSelection == device.id && deviceApps?.contains(bundle) == true)
    }

    package func canLaunch(_ device: TVPortBackend.Device) -> Bool {
        canAccess(device) && installation?.device == device.id && installation?.bundle == inspection?.bundleID
    }

    package func launch(on device: TVPortBackend.Device) {
        guard canLaunch(device), let bundle = inspection?.bundleID else { return }
        request(["launch", "--device", device.id, "--bundle", bundle], timeout: 35) { [weak self] (_: (), response: TVPortBackend.LaunchReceipt) in
            guard response.launched == bundle else { throw TVPortBackend.Failure.malformedOutput }
            self?.installation = Installation(device: device.id, bundle: bundle, launched: true)
        } transform: { _ in () }
    }

    package var backupsDirectory: URL { root.appendingPathComponent("backups").appendingPathComponent(titleID) }

    package func backUp(on device: TVPortBackend.Device) {
        guard canAccess(device), let folder, let bundle = inspection?.bundleID else { return }
        let titleID = titleID
        let identity = TVPortSaveArchive.Identity(titleID: titleID, bundleID: bundle)
        let output = backupsDirectory
        request(["backup", folder.path, "--device", device.id, "--bundle", bundle], timeout: 650) { [weak self] result, _ in
            self?.backup = result
        } transform: { (response: TVPortBackend.Backup) in
            guard ["backed-up", "unchanged"].contains(response.state), let path = response.folder else {
                throw TVPortBackend.Failure.command("TVPort could not back up this save (\(response.state)).")
            }
            let source = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            let expected = folder.resolvingSymlinksInPath().appendingPathComponent("\(titleID)_build/save-backups")
            guard source.deletingLastPathComponent().path == expected.path else { throw TVPortBackend.Failure.malformedOutput }
            let archive = try TVPortSaveArchive.export(from: source, to: output, identity: identity, expectedCount: response.files)
            try TVPortSaveArchive.validate(archive, identity: identity)
            return archive
        }
    }

    package func showDiagnostics(on device: TVPortBackend.Device) {
        guard canAccess(device), let bundle = inspection?.bundleID else { return }
        request(["diagnose", "--device", device.id, "--bundle", bundle], timeout: 50) { [weak self] (_: (), report: TVPortBackend.Diagnostics) in
            self?.log = (report.verdicts + [report.log]).joined(separator: "\n")
        } transform: { _ in () }
    }

    private func request<Value: Decodable, Output>(_ arguments: [String], timeout: TimeInterval,
                                                    completion: @escaping (Output, Value) throws -> Void,
                                                    transform: @escaping (Value) throws -> Output) {
        guard !busy, let backend else { return }
        do {
            let launch = try backend.launch(arguments, timeout: timeout)
            let runner = runner
            busy = true
            status = ""
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result {
                    let response = try TVPortBackend.response(Value.self, result: runner.capture(launch))
                    return (try transform(response), response)
                }
                hop { [weak self] in
                    guard let self else { return }
                    self.busy = false
                    do {
                        let (output, response) = try result.get()
                        try completion(output, response)
                    } catch {
                        self.status = error.localizedDescription
                    }
                }
            }
        } catch {
            status = error.localizedDescription
        }
    }

    private func run(_ arguments: [String], timeout: TimeInterval, completed: @escaping (TVPortBackend.Event) throws -> Void) {
        guard !busy, let backend else { return }
        busy = true
        cancelled = false
        invalidStream = false
        receivedError = nil
        lastEvent = nil
        buffer = ""
        log = ""
        status = ""
        progress = nil
        outputDecoder = UTF8StreamDecoder()
        errorDecoder = UTF8StreamDecoder()
        do {
            var launch = try backend.launch(arguments, timeout: timeout)
            launch.onDiagnostic = { [weak self] data in
                hop {
                    guard let self else { return }
                    let text = self.errorDecoder.decode(data)
                    self.appendLog(text)
                }
            }
            process = try runner.start(launch, onOutput: { [weak self] data in
                hop { self?.receive(data) }
            }, onExit: { [weak self] code in
                hop {
                    guard let self else { return }
                    self.process = nil
                    self.busy = false
                    self.appendLog(self.errorDecoder.finish())
                    self.buffer += self.outputDecoder.finish()
                    if !self.buffer.isEmpty { self.handle(self.buffer) }
                    if self.cancelled { self.status = "Stopped"; return }
                    if code == 124 { self.status = "TVPort reached its time limit."; return }
                    if let error = self.receivedError { self.status = error; return }
                    if code != 0 { self.status = "TVPort exited with status \(code). See the log."; return }
                    do {
                        guard !self.invalidStream, let event = self.lastEvent else { throw TVPortBackend.Failure.malformedOutput }
                        self.progress = nil
                        self.status = ""
                        try completed(event)
                    } catch {
                        self.status = error.localizedDescription
                    }
                }
            })
        } catch {
            busy = false
            status = error.localizedDescription
        }
    }

    package var canCancel: Bool { process != nil && !cancelled }

    package func cancel() {
        guard let process, !cancelled else { return }
        cancelled = true
        ProcessGroups.endGroup(process.processIdentifier)
    }

    private func receive(_ data: Data) {
        buffer += outputDecoder.decode(data)
        while let newline = buffer.firstIndex(of: "\n") {
            let line = String(buffer[..<newline])
            buffer.removeSubrange(...newline)
            handle(line)
        }
    }

    private func appendLog(_ text: String) {
        guard !text.isEmpty else { return }
        log = String((log + text).suffix(32_000))
    }

    private func handle(_ line: String) {
        guard let event = try? JSONDecoder().decode(TVPortBackend.Event.self, from: Data(line.utf8)),
              lastEvent == nil else { invalidStream = true; return }
        switch event.event {
        case "stage":
            status = event.name ?? ""
            progress = nil
        case "progress":
            if let value = event.value, (0...1).contains(value) { progress = value }
        case "log":
            if let text = event.line { appendLog(text + "\n") }
        case "error":
            receivedError = event.message ?? "TVPort reported an error."
        case "done":
            lastEvent = event
        default:
            invalidStream = true
        }
    }
}
