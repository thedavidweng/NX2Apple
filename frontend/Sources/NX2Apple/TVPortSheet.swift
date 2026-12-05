import AppKit
import SwiftUI
import NXCore
import NXModel
import NXLauncher

struct TVPortSheet: View {
    let game: LibraryGame
    @ObservedObject var build: BuildStore
    @ObservedObject var signing: DeviceStore
    private let engineRoot: URL
    @StateObject private var session: TVPortSession
    @State private var settings = TVPortBackend.Settings()
    @State private var deviceID = ""
    @State private var team = ""
    @State private var optionsExpanded = false
    private let galleryDevice: String?
    @EnvironmentObject private var loc: Localizer
    @EnvironmentObject private var pad: PadFocus
    @Environment(\.dismiss) private var dismiss

    init(game: LibraryGame, build: BuildStore, signing: DeviceStore, engineRoot: URL? = nil, galleryDevice: String? = nil, runner: ProcessRunner? = nil) {
        self.game = game
        self.build = build
        self.signing = signing
        self.galleryDevice = galleryDevice
        _optionsExpanded = State(initialValue: galleryDevice != nil)
        _deviceID = State(initialValue: galleryDevice ?? "")
        let engineRoot = engineRoot ?? build.upstreamsRootURL
        self.engineRoot = engineRoot
        let paths = [game.inputs["base"]?.first].compactMap { $0 }
            + Array(TitleNameLookup.updatePackages(of: game).prefix(1)) + (game.inputs["dlc"] ?? [])
        let sources = paths.map { URL(fileURLWithPath: $0) }
        let root = engineRoot.deletingLastPathComponent().appendingPathComponent("tvport")
        _session = StateObject(wrappedValue: TVPortSession(titleID: game.titleID, sources: sources, root: root, runner: runner ?? build.runner))
    }

    private var engine: URL? {
        let store = UpstreamEngineStore(root: engineRoot)
        return store.usableDirectory(for: .tvport)
    }

    private var keys: String { game.inputs["keys"]?.first ?? build.savedKeys }
    private var selectedTV: TVPortBackend.Device? { session.devices.first { $0.id == deviceID } }
    private var canInstall: Bool {
        guard let selectedTV else { return false }
        return !session.busy && session.artifact != nil && selectedTV.available && selectedTV.compatible && selectedTV.developerMode
    }
    private var canBuild: Bool {
        !session.busy && !team.isEmpty && FileManager.default.isReadableFile(atPath: keys)
            && session.doctor?.checks.allSatisfy { $0.ok || $0.name == "Apple ID" } == true
    }

    var body: some View {
        DSSheet(title: loc.t("tvport.title"), message: game.displayName(loc.lang)) {
            if engine == nil { engineSetup }
            else {
                requirements
                destination
                options
                saves
            }
            if session.busy {
                if let progress = session.progress { ProgressView(value: progress) }
                else { ProgressView().controlSize(.small) }
            }
            if !session.status.isEmpty {
                Text(session.status).font(DS.Font.callout).textSelection(.enabled)
            }
            if !session.log.isEmpty {
                DisclosureGroup(loc.t("tvport.log")) {
                    ScrollView {
                        Text(session.log).font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: 130)
                }
            }
        } buttons: {
            Button(loc.t("launch.done")) { dismiss() }.disabled(session.busy)
                .keyboardShortcut(.cancelAction)
            if session.canCancel {
                Button(loc.t("tvport.stop")) { session.cancel() }
            }
            if engine != nil {
                Button(loc.t("tvport.build")) {
                    session.build(keys: keys, team: team, settings: settings, device: selectedTV)
                }
                .disabled(!canBuild)
                .buttonStyle(DSPrimaryButtonStyle())
            }
        }
        .padScope("tvport", pad)
        .interactiveDismissDisabled(session.busy)
        .onAppear {
            team = signing.signingTeam
            refresh()
        }
        .onChange(of: engine) { _ in refresh() }
        .onChange(of: session.busy) { busy in if !busy { session.selectDevice(selectedTV) } }
        .onChange(of: deviceID) { _ in session.selectDevice(selectedTV) }
        .onChange(of: session.devices.map(\.id)) { ids in
            if !ids.contains(deviceID) { deviceID = galleryDevice ?? (ids.count == 1 ? ids[0] : "") }
            session.selectDevice(selectedTV)
        }
    }

    private var engineSetup: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(loc.t("tvport.summary")).font(DS.Font.callout)
            let state = build.upstreamState(.tvport)
            if case .failed = state {
                Text(loc.t("tvport.downloadFailed")).font(DS.Font.callout)
            }
            if state.isBusy {
                if case .downloading(let fraction, _) = state, let fraction { ProgressView(value: fraction) }
                else { ProgressView().controlSize(.small) }
                Button(loc.t("saves.cancel")) { build.cancelUpstreamDownload(.tvport) }
            } else {
                Button(loc.t("tvport.download")) { build.downloadUpstream(.tvport) }
                    .disabled(build.running)
            }
        }
    }

    private var requirements: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(loc.t("tvport.requirements")).font(DS.Font.headline)
                Spacer()
                Button(loc.t("tvport.refresh")) { refresh() }.disabled(session.busy)
            }
            if let doctor = session.doctor {
                ForEach(doctor.checks.filter { !$0.ok && $0.name != "Apple ID" }, id: \.name) { check in
                    Text([check.name, check.detail, check.fix, check.command].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(DS.Font.callout).textSelection(.enabled)
                }
                if doctor.canSetUp && doctor.checks.contains(where: { $0.name == "Python" && !$0.ok }) {
                    Button(loc.t("tvport.setupPython")) { session.preparePython() }.disabled(session.busy)
                }
            }
            if keys.isEmpty || !FileManager.default.isReadableFile(atPath: keys) {
                Text(loc.t("tvport.keys")).font(DS.Font.callout)
            }
            Picker(loc.t("tvport.team"), selection: $team) {
                Text(loc.t("tvport.selectTeam")).tag("")
                ForEach(signing.teams) { item in
                    Text(item.label(personalTeam: loc.t("dev.personalTeam"))).tag(item.id)
                }
                if !team.isEmpty && !signing.teams.contains(where: { $0.id == team }) { Text(team).tag(team) }
            }.disabled(session.busy)
        }
    }

    private var destination: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker(loc.t("tvport.platform"), selection: $deviceID) {
                Text(loc.t("tvport.buildOnly")).tag("")
                ForEach(session.devices) { device in Text(device.name).tag(device.id) }
            }.disabled(session.busy)
            if let device = selectedTV {
                Text(deviceSummary(device)).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
            }
            HStack {
                if let app = session.artifact {
                    Button(loc.t("tvport.showApp")) { NSWorkspace.shared.activateFileViewerSelecting([app]) }
                    Button(loc.t("tvport.install")) { if let selectedTV { session.install(on: selectedTV) } }
                        .disabled(!canInstall)
                }
                if let selectedTV, session.canAccess(selectedTV) {
                    Button(loc.t("tvport.launch")) { session.launch(on: selectedTV) }
                        .disabled(session.busy || !session.canLaunch(selectedTV))
                        .help(loc.t("tvport.launchHelp"))
                    Button(loc.t("tvport.diagnostics")) { session.showDiagnostics(on: selectedTV) }.disabled(session.busy)
                }
            }
        }
    }

    private func deviceSummary(_ device: TVPortBackend.Device) -> String {
        var parts = [
            device.model ?? loc.t("tvport.unknownModel"),
            device.available ? loc.t("tvport.available") : loc.t(device.paired ? "tvport.pairedOffline" : "tvport.discovered"),
            loc.t(device.compatibilityKey)
        ]
        if !device.developerMode { parts.append(loc.t("tvport.developerMode")) }
        if session.installation?.device == device.id && session.installation?.launched == true {
            parts.append(loc.t("tvport.launched"))
        } else if session.canAccess(device) { parts.append(loc.t("tvport.installed")) }
        return parts.joined(separator: " · ")
    }

    private var options: some View {
        DisclosureGroup(loc.t("tvport.options"), isExpanded: $optionsExpanded) {
            Picker(loc.t("tvport.mode"), selection: $settings.docked) {
                Text(loc.t("tvport.handheld")).tag(false)
                Text(loc.t("tvport.docked")).tag(true)
            }
            Picker(loc.t("tvport.textures"), selection: $settings.textureCap) {
                Text(loc.t("tvport.full")).tag(0)
                ForEach([1024, 512, 256], id: \.self) { Text("\($0)").tag($0) }
            }
            if session.inspection?.renderScale == true {
                Picker(loc.t("tvport.scale"), selection: $settings.renderScale) {
                    ForEach([1.0, 0.75, 0.5], id: \.self) { value in Text("\(Int(value * 100))%").tag(value) }
                }
            }
            if let info = session.inspection, info.fpsTarget > 0 || info.frameStep {
                Picker(loc.t("tvport.frameRate"), selection: $settings.fps) {
                    Text(loc.t("tvport.profileDefault")).tag(0)
                    Text("30").tag(30)
                    Text("60").tag(60)
                }
            }
            if session.inspection?.frameStep == true { Toggle(loc.t("tvport.thermal"), isOn: $settings.thermalCap) }
            Toggle(loc.t("tvport.showFPS"), isOn: $settings.showFPS)
            TextField(loc.t("tvport.players"), text: $settings.players)
        }.disabled(session.busy)
    }

    private var saves: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(loc.t("tvport.saves")).font(DS.Font.headline)
            HStack {
                Button(loc.t("tvport.backup")) { if let selectedTV { session.backUp(on: selectedTV) } }
                    .disabled(session.busy || selectedTV.map(session.canAccess) != true)
                let backup = session.backup ?? session.backupsDirectory
                if FileManager.default.fileExists(atPath: backup.path) {
                    Button(loc.t("tvport.showBackup")) { NSWorkspace.shared.activateFileViewerSelecting([backup]) }
                }
            }
            Text(loc.t("tvport.restorePending")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
        }
    }

    private func refresh() {
        guard let engine else { return }
        session.refresh(engine: engine)
    }
}
