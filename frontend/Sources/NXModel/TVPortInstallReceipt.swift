import Foundation
import NXCore

struct TVPortInstallReceipt: Codable {
    let device: String
    let bundle: String
    let workspace: String
    let revision: String
    let app: [Stamp]
    let romfs: Stamp

    struct Stamp: Codable, Equatable {
        let length: UInt64
        let modified: Date
        let inode: UInt64

        init(_ url: URL) throws {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  let size = attrs[.size] as? NSNumber, let date = attrs[.modificationDate] as? Date,
                  let inode = attrs[.systemFileNumber] as? NSNumber else { throw TVPortBackend.Failure.invalidArtifact }
            self.length = size.uint64Value
            self.modified = date
            self.inode = inode.uint64Value
        }
    }

    private static func appStamps(_ app: URL) throws -> [Stamp] {
        try ["Info.plist", "DmIOS"].map { try Stamp(app.appendingPathComponent($0)) }
    }

    static func romfsFile(_ folder: URL, title: String) throws -> URL? {
        let build = folder.appendingPathComponent(title + "_build")
        guard FileManager.default.fileExists(atPath: build.path) else { return nil }
        let packages = try FileManager.default.contentsOfDirectory(at: build, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { $0.lastPathComponent.hasPrefix("patched_") && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        guard let last = packages.map(\.lastPathComponent).max() else { return nil }
        return build.appendingPathComponent("extract").appendingPathComponent(String(last.dropFirst("patched_".count)))
            .appendingPathComponent("RomFS.img")
    }

    init(device: String, bundle: String, folder: URL, title: String, artifact: URL) throws {
        guard let image = try Self.romfsFile(folder, title: title) else { throw TVPortBackend.Failure.invalidArtifact }
        self.device = device
        self.bundle = bundle
        workspace = folder.lastPathComponent
        revision = TVPortBackend.commit
        app = try Self.appStamps(artifact)
        romfs = try Stamp(image)
    }

    func matches(device: String, bundle: String?, folder: URL, title: String) throws -> Bool {
        guard self.device == device, bundle == nil || self.bundle == bundle, ShellInstall.isValidBundleID(self.bundle),
              workspace == folder.lastPathComponent, revision == TVPortBackend.commit else { return false }
        let artifact = TVPortBackend.artifactPath(folder: folder, titleID: title)
        let fm = FileManager.default
        // Local cleanup may remove the original app or image. A replacement that is present must match.
        if fm.fileExists(atPath: artifact.path) {
            guard TVPortBackend.validArtifact(artifact, bundle: self.bundle),
                  try Self.appStamps(artifact) == app else { return false }
        }
        if let image = try Self.romfsFile(folder, title: title), fm.fileExists(atPath: image.path),
           try Stamp(image) != romfs { return false }
        return true
    }
}
