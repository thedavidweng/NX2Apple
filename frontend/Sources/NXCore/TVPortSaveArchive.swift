import Foundation

package enum TVPortSaveArchive {
    package struct Identity: Codable, Equatable, Sendable {
        let titleID: String
        let bundleID: String
        let platform: String
        let engine: EngineUpstreamKind

        package init(titleID: String, bundleID: String) {
            self.titleID = titleID.uppercased()
            self.bundleID = bundleID
            self.platform = BuildTarget.tvos
            self.engine = .tvport
        }
    }

    private struct Manifest: Codable {
        let game: Identity
        let revision: String
        let files: [String: String]
    }

    private struct TVPortFile: Decodable {
        let length: UInt64

        init(from decoder: Decoder) throws {
            var fields = try decoder.unkeyedContainer()
            length = try fields.decode(UInt64.self)
        }
    }

    private static let manifestName = "nx2apple-tvport.json"

    private static func files(in folder: URL, fm: FileManager) throws -> [SaveArchive.PlannedCopy] {
        let allowed = #"^save(\.p-[a-z0-9-]+)?(_device)?$"#
        var result: [SaveArchive.PlannedCopy] = []
        var count = 0
        var bytes: UInt64 = 0
        for name in try fm.contentsOfDirectory(atPath: folder.path).sorted()
            where name.range(of: allowed, options: .regularExpression) != nil {
            try SaveArchive.collectFilesSafely(root: folder.appendingPathComponent(name), targetFolder: name, prefix: "",
                                               entryCount: &count, totalBytes: &bytes, out: &result, fm: fm)
        }
        return result
    }

    package static func export(from source: URL, to root: URL, identity: Identity, expectedCount: Int) throws -> URL {
        let fm = FileManager.default
        let sourceFiles = try files(in: source, fm: fm)
        let listing = try Data(contentsOf: source.appendingPathComponent("tvport-manifest.json"))
        let expected = try JSONDecoder().decode([String: TVPortFile].self, from: listing)
        guard !sourceFiles.isEmpty, sourceFiles.count == expectedCount, expected.count == expectedCount else {
            throw SaveArchive.Failure.nothingToExport
        }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let staging = root.appendingPathComponent(".copy-" + id)
        let destination = root.appendingPathComponent(id)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }

        var budget = JKSVArchive.maxTotalBytes
        var checksums: [String: String] = [:]
        for file in sourceFiles {
            let name = file.targetFolder + "/" + file.relativePath
            guard expected[name]?.length == file.byteCount else { throw SaveArchive.Failure.unsafePath(name) }
            let target = staging.appendingPathComponent(name)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try SaveArchive.copyRegularFileSafely(from: file.sourceURL, to: target, remainingBudget: &budget)
            guard try target.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(file.byteCount),
                  let hash = NxkitBuilder.sha256(of: target) else { throw CocoaError(.fileReadUnknown) }
            checksums[name] = hash
        }
        let manifest = Manifest(game: identity, revision: TVPortBackend.commit, files: checksums)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: staging.appendingPathComponent(manifestName), options: .atomic)
        try fm.moveItem(at: staging, to: destination)
        return destination
    }

    package static func validate(_ folder: URL, identity: Identity) throws {
        let data = try Data(contentsOf: folder.appendingPathComponent(manifestName))
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        let directories = Set(manifest.files.keys.compactMap { $0.split(separator: "/", maxSplits: 1).first.map(String.init) })
        let archiveEntries = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
        guard manifest.game == identity, archiveEntries == directories.union([manifestName]) else { throw SaveArchive.Failure.unsafePath(manifestName) }
        let archiveFiles = try files(in: folder, fm: .default)
        guard !archiveFiles.isEmpty, archiveFiles.count == manifest.files.count else { throw SaveArchive.Failure.nothingToImport }
        for file in archiveFiles {
            let name = file.targetFolder + "/" + file.relativePath
            guard let checksum = manifest.files[name], NxkitBuilder.sha256(of: file.sourceURL) == checksum else {
                throw SaveArchive.Failure.unsafePath(name)
            }
        }
    }
}
