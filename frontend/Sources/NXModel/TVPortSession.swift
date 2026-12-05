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
    private let home: URL
    private let endGroup: (Int32) -> Void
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

    package init(titleID: String, sources: [URL], root: URL, runner: ProcessRunner = SystemProcessRunner(),
                 home: URL = FileManager.default.homeDirectoryForCurrentUser,
                 endGroup: @escaping (Int32) -> Void = ProcessGroups.endGroup) {
        self.titleID = titleID.uppercased()
        self.sources = sources
        self.root = root
        self.runner = runner
        self.home = home
        self.endGroup = endGroup
    }

    package func refresh(engine: URL) {
        guard !busy else { return }
        busy = true
        status = ""
        backend = nil
        folder = nil
        doctor = nil
        artifact = nil
        inspection = nil
        deviceApps = nil
        appQuery &+= 1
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
                let devices = DeviceTools.discoveryJSON(timeout: 15, runner: runner)
                    .flatMap { try? TVPortBackend.devices($0) }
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
                    self.devices = devices ?? []
                    if devices == nil {
                        self.status = "Apple TV discovery failed. Check Xcode’s Devices and Simulators window and refresh. You can still build without a device."
                    }
                    self.inspection = info
                    let app = TVPortBackend.artifactPath(folder: folder, titleID: titleID)
                    if let bundle = info.bundleID, TVPortBackend.validArtifact(app, bundle: bundle) { self.artifact = app }
                case .failure(let error):
                    self.devices = []
                    self.installation = nil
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
              FileManager.default.isReadableFile(atPath: keys), !busy else { return }
        do { try removeReceipt(at: receiptsDirectory) }
        catch { status = error.localizedDescription; return }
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

    private var receiptsDirectory: URL { root.appendingPathComponent("installs").appendingPathComponent(titleID) }

    private func receiptURL(_ device: String) -> URL {
        receiptsDirectory.appendingPathComponent(Data(device.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_") + ".json")
    }

    private func removeReceipt(at path: URL) throws {
        do { try FileManager.default.removeItem(at: path) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
    }

    package func install(on device: TVPortBackend.Device) {
        guard !busy, device.available, device.compatible, device.developerMode,
              let artifact, let folder, let bundle = inspection?.bundleID else { return }
        let path = receiptURL(device.id)
        let receipt: TVPortInstallReceipt
        do {
            receipt = try TVPortInstallReceipt(device: device.id, bundle: bundle, folder: folder, title: titleID, artifact: artifact)
            try removeReceipt(at: path)
        } catch {
            status = error.localizedDescription
            return
        }
        installation = nil
        deviceApps = nil
        appQuery &+= 1
        run(["install", folder.path, "--device", device.id, "--bundle", bundle], timeout: 3_900) { [weak self] event in
            guard let self else { return }
            guard event.bundleID == bundle, event.installed == true,
                  try receipt.matches(device: device.id, bundle: bundle, folder: folder, title: self.titleID) else {
                throw TVPortBackend.Failure.malformedOutput
            }
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(receipt).write(to: path, options: .atomic)
            self.installation = Installation(device: device.id, bundle: bundle)
        }
    }

    package func refreshInstalled(on device: TVPortBackend.Device?) {
        deviceApps = nil
        appQuery &+= 1
        let query = appQuery
        guard let device, device.available else { return }
        let runner = runner
        DispatchQueue.global(qos: .utility).async {
            let json = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
            defer { try? FileManager.default.removeItem(at: json) }
            let control = DeviceControl.xcrun("/usr/bin/xcrun", runner: runner)
            let output = control.run(InstalledApps.listArguments(device: device.id, json: json.path))
            let apps = output.ok ? (try? Data(contentsOf: json)).flatMap(InstalledApps.parse) : nil
            hop { [weak self] in
                guard let self, self.appQuery == query, self.deviceSelection == device.id else { return }
                self.deviceApps = apps.map { Set($0.map(\.bundle)) }
                self.restoreInstallation(for: device.id)
            }
        }
    }

    private func restoreInstallation(for device: String) {
        let previous = installation
        installation = nil
        guard let folder, let deviceApps else { return }
        let path = receiptURL(device)
        do {
            let receipt = try JSONDecoder().decode(TVPortInstallReceipt.self, from: Data(contentsOf: path))
            guard deviceApps.contains(receipt.bundle),
                  try receipt.matches(device: device, bundle: inspection?.bundleID, folder: folder, title: titleID) else {
                try removeReceipt(at: path)
                return
            }
            installation = previous?.device == device && previous?.bundle == receipt.bundle
                ? previous : Installation(device: device, bundle: receipt.bundle)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return
        } catch {
            status = error.localizedDescription
        }
    }

    private var deviceSelection: String?
    private var appQuery: UInt64 = 0
    package func selectDevice(_ device: TVPortBackend.Device?) {
        if deviceSelection != device?.id { installation = nil }
        deviceSelection = device?.id
        refreshInstalled(on: device)
    }

    private func bundle(for device: TVPortBackend.Device) -> String? {
        guard device.available, device.compatible, device.developerMode else { return nil }
        if installation?.device == device.id { return installation?.bundle }
        guard deviceSelection == device.id, let bundle = inspection?.bundleID, deviceApps?.contains(bundle) == true else { return nil }
        return bundle
    }

    package func canAccess(_ device: TVPortBackend.Device) -> Bool { bundle(for: device) != nil }

    package func canLaunch(_ device: TVPortBackend.Device) -> Bool {
        canAccess(device) && installation?.device == device.id
    }

    package func launch(on device: TVPortBackend.Device) {
        guard canLaunch(device), let bundle = bundle(for: device) else { return }
        request(["launch", "--device", device.id, "--bundle", bundle], timeout: 35) { [weak self] (_: (), response: TVPortBackend.LaunchReceipt) in
            guard response.launched == bundle else { throw TVPortBackend.Failure.malformedOutput }
            self?.installation = Installation(device: device.id, bundle: bundle, launched: true)
        } transform: { _ in () }
    }

    package var backupsDirectory: URL { root.appendingPathComponent("backups").appendingPathComponent(titleID) }

    package func backUp(on device: TVPortBackend.Device) {
        guard let folder, let bundle = bundle(for: device) else { return }
        let titleID = titleID
        let identity = TVPortSaveArchive.Identity(titleID: titleID, bundleID: bundle)
        let output = backupsDirectory
        let cloud = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/TVPort Saves").appendingPathComponent(titleID)
        request(["backup", folder.path, "--device", device.id, "--bundle", bundle], timeout: 650) { [weak self] result, _ in
            self?.backup = result
        } transform: { (response: TVPortBackend.Backup) in
            switch response.state {
            case "none": throw TVPortBackend.Failure.command("This game has no committed saves on the Apple TV yet.")
            case "unavailable": throw TVPortBackend.Failure.command("The Apple TV could not be reached. Reconnect it and try again.")
            case "busy": throw TVPortBackend.Failure.command("The game saved during the backup. Wait for it to finish saving and try again.")
            case "backed-up", "unchanged": break
            default: throw TVPortBackend.Failure.malformedOutput
            }
            guard let path = response.folder, path.hasPrefix("/") else { throw TVPortBackend.Failure.malformedOutput }
            let source = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            let local = folder.appendingPathComponent("\(titleID)_build/save-backups")
            let allowed = [local, cloud].map { $0.resolvingSymlinksInPath().path }
            guard allowed.contains(source.deletingLastPathComponent().path) else { throw TVPortBackend.Failure.malformedOutput }
            let archive = try TVPortSaveArchive.export(from: source, to: output, identity: identity, expectedCount: response.files)
            try TVPortSaveArchive.validate(archive, identity: identity)
            return archive
        }
    }

    package func showDiagnostics(on device: TVPortBackend.Device) {
        guard let bundle = bundle(for: device) else { return }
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
        endGroup(process.processIdentifier)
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
