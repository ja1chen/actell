import Foundation
import Combine
import CryptoKit

struct SkillPackage: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let summary: String
    let version: String
    let revision: String
    let documents: [String: String]
    var enabled: Bool
    var displayVersion: String? {
        let value = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != "未标注" else { return nil }
        return value.hasPrefix("v") ? value : "v" + value
    }
    var resources: [String] { documents.keys.sorted() }
    static func validResource(_ path: String) -> Bool {
        !path.isEmpty && path.utf8.count <= 240 && !path.hasPrefix("/") && !path.contains("\\") && !path.contains(":") &&
        path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") } &&
        ["md", "txt", "markdown"].contains((path as NSString).pathExtension.lowercased())
    }
    static func make(documents: [String: String]) throws -> SkillPackage {
        guard let main = documents["SKILL.md"] else {
            throw AppError.invalid(String(localized: "A skill needs SKILL.md at its root."))
        }
        guard documents.keys.allSatisfy(validResource) else {
            throw AppError.invalid(String(localized: "The skill package contains an invalid path or symbolic link"))
        }
        let lines = main.components(separatedBy: .newlines)
        guard lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") else { throw AppError.invalid(String(localized: "SKILL.md needs a metadata section between --- lines with name and description")) }
        var metadata: [String: String] = [:], index = 1
        while index < end {
            let line = lines[index]; index += 1
            if line.trimmingCharacters(in: .whitespaces).isEmpty || line.hasPrefix("#") { continue }
            guard !line.hasPrefix(" "), let colon = line.firstIndex(of: ":") else { throw AppError.invalid(String(localized: "Invalid skill metadata. Use simple text fields or indented | / > multiline text.")) }
            let key = String(line[..<colon]), raw = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard metadata[key] == nil else { throw AppError.invalid(String(localized: "Duplicate skill metadata field")) }
            var value = raw
            if ["|", ">", "|-", ">-"].contains(raw) {
                var parts: [String] = []
                while index < end && (lines[index].hasPrefix(" ") || lines[index].isEmpty) {
                    parts.append(lines[index].trimmingCharacters(in: .whitespaces)); index += 1
                }
                value = parts.joined(separator: raw.hasPrefix(">") ? " " : "\n")
            } else if value.count >= 2, (value.first == "\"" && value.last == "\"" || value.first == "'" && value.last == "'") {
                value = String(value.dropFirst().dropLast())
            }
            metadata[key] = value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let name = metadata["name"], !name.isEmpty, name.count <= 80,
              let summary = metadata["description"], !summary.isEmpty, summary.count <= 1_000 else {
            throw AppError.invalid(String(localized: "A skill name must contain 1–80 characters and its description 1–1000 characters"))
        }
        let version = metadata["version"] ?? "未标注"
        guard version.count <= 80 else { throw AppError.invalid(String(localized: "Skill version text is too long")) }
        let canonical = documents.keys.sorted().map { "\($0.utf8.count):\($0)\(documents[$0]!.utf8.count):\(documents[$0]!)" }.joined()
        let revision = SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
        return SkillPackage(id: UUID(), name: name, summary: summary, version: version, revision: revision, documents: documents, enabled: true)
    }
}

@MainActor final class SkillStore: ObservableObject {
    @Published private(set) var packages: [SkillPackage] = []
    @Published private(set) var warning: String?
    let directory: URL?
    private let builtinRoot: URL?
    private var locations: [UUID: URL] = [:]
    private var writable = true
    static let disabledIDsKey = "disabledSkillIDs"
    private let defaults: UserDefaults?
    private var disabledIDs: Set<UUID> = []
    private struct Archive: Codable { let version: Int; let packages: [SkillPackage] }
    static var localDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("skills", isDirectory: true)
    }
    init(directory: URL? = nil, inMemory: Bool = false, legacyDirectory: URL? = nil, defaults: UserDefaults? = .standard,
         builtinDirectory: URL? = nil) {
        self.defaults = inMemory ? nil : defaults
        self.directory = inMemory ? nil : directory ?? Self.localDirectory
        self.builtinRoot = builtinDirectory ?? Bundle.main.url(forResource: "Skills", withExtension: nil)
        reloadDisabledIDs()
        guard let root = self.directory else { return }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
            let legacy = legacyDirectory ?? (directory == nil
                ? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("PhoneAgent/Skills") : root)
            try migrateArchive(at: legacy.appendingPathComponent("skills-v1.json"), to: root)
            try migrateDisabledMarkers(in: root)
            refresh()
        } catch {
            writable = false
            warning = String(localized: "Skills could not be read. Existing files were kept. Check the skills folder and try again.")
        }
    }
    // Shipped references are immutable and never written into user directories.
    static let builtinID = UUID(uuidString: "8098422E-79C6-49BF-9205-E58F166F42D5")!
    static let creatorID = UUID(uuidString: "E6C42B35-1664-47CE-8595-1E368668267B")!
    var builtinEntries: [(package: SkillPackage, directory: URL)] { Self.loadBuiltinEntries(at: builtinRoot) }
    var builtinPackages: [SkillPackage] { builtinEntries.map(\.package) }
    func directory(forUserSkill id: UUID) -> URL? { locations[id] }
    static func loadBuiltinEntries(at root: URL?) -> [(package: SkillPackage, directory: URL)] {
        guard let root, let folders = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        let ordered = folders.sorted { lhs, rhs in
            let rank: (String) -> Int = { name in
                switch name {
                case "ios-operation": return 0
                case "skill-creator": return 1
                default: return 2
                }
            }
            let leftRank = rank(lhs.lastPathComponent), rightRank = rank(rhs.lastPathComponent)
            if leftRank != rightRank { return leftRank < rightRank }
            return lhs.lastPathComponent < rhs.lastPathComponent
        }
        return ordered.compactMap { folder in
            let id: UUID
            switch folder.lastPathComponent {
            case "ios-operation": id = builtinID
            case "skill-creator": id = creatorID
            default:
                let hash = Array(SHA256.hash(data: Data(("builtin-skill/" + folder.lastPathComponent).utf8)).prefix(16))
                let uuid = hash.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) }
                id = UUID(uuid: uuid)
            }
            return resourceEntry(at: folder, id: id)
        }
    }
    static func resourceEntry(at folder: URL, id: UUID? = nil) -> (package: SkillPackage, directory: URL)? {
        guard let info = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              info.isDirectory == true, info.isSymbolicLink != true,
              let documents = try? readDocuments(folder),
              let checked = try? SkillPackage.make(documents: documents) else { return nil }
        let identity = id ?? directoryID("plugin-skill/" + checked.name)
        return (identify(checked, id: identity, enabled: true), folder)
    }
    var enabledSnapshot: [SkillPackage] {
        refresh()
        return builtinPackages + packages.filter(\.enabled)
    }
    func skill(named name: String, pluginEntries: [(package: SkillPackage, directory: URL)] = []) throws -> (package: SkillPackage, directory: URL?) {
        refresh()
        if let builtin = Self.loadBuiltinEntries(at: builtinRoot).first(where: { $0.package.name == name }) {
            return (builtin.package, builtin.directory)
        }
        let matches = packages.filter { $0.name == name }
        if let package = matches.first(where: \.enabled) { return (package, locations[package.id]) }
        if let entry = pluginEntries.first(where: { $0.package.name == name }) { return (entry.package, entry.directory) }
        guard let package = matches.first else { throw AppError.invalid(String(localized: "Skill not found")) }
        return (package, locations[package.id])
    }
    /// Refresh discovery metadata and resolve loads against the current files.
    func refresh() {
        guard let directory, writable else { return }
        reloadDisabledIDs()
        do {
            let reservedIDs = Set([Self.builtinID, Self.creatorID] + builtinPackages.map(\.id))
            let folders = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]).sorted { $0.lastPathComponent < $1.lastPathComponent }
            var next: [SkillPackage] = [], paths: [UUID: URL] = [:], invalid = false
            for folder in folders {
                guard (try folder.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true else { continue }
                guard FileManager.default.fileExists(atPath: folder.appendingPathComponent("SKILL.md").path) else { continue }
                do {
                    let checked = try SkillPackage.make(documents: Self.readDocuments(folder))
                    let id = Self.directoryID(folder.lastPathComponent)
                    guard paths[id] == nil, !reservedIDs.contains(id) else { throw AppError.invalid(String(localized: "Skill content verification failed")) }
                    next.append(Self.identify(checked, id: id, enabled: !disabledIDs.contains(id)))
                    paths[id] = folder
                } catch { invalid = true }
            }
            if packages != next { packages = next }
            locations = paths
            warning = invalid ? String(localized: "Some skills could not be loaded. Check their SKILL.md files.") : nil
        } catch {
            packages = []; locations = [:]
            warning = String(localized: "Skills could not be read. Existing files were kept. Check the skills folder and try again.")
        }
    }
    private static func identify(_ package: SkillPackage, id: UUID, enabled: Bool) -> SkillPackage {
        SkillPackage(id: id, name: package.name, summary: package.summary, version: package.version,
                     revision: package.revision, documents: package.documents, enabled: enabled)
    }
    private static func directoryID(_ name: String) -> UUID {
        if let id = UUID(uuidString: name) { return id }
        let hex = SHA256.hash(data: Data(name.utf8)).prefix(16).map { String(format: "%02x", $0) }
        return UUID(uuidString: hex[0..<4].joined() + "-" + hex[4..<6].joined() + "-" + hex[6..<8].joined() + "-" + hex[8..<10].joined() + "-" + hex[10..<16].joined())!
    }
    @discardableResult func add(documents: [String: String]) throws -> SkillPackage {
        try requireWritable()
        let candidate = try SkillPackage.make(documents: documents)
        refresh()
        if let existing = packages.first(where: { $0.revision == candidate.revision }) { return existing }
        if let directory {
            try Self.write(candidate, to: directory.appendingPathComponent(candidate.id.uuidString))
            refresh()
        } else { packages.append(candidate) }
        return candidate
    }
    @discardableResult func importPackage(_ url: URL) throws -> SkillPackage {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        try requireWritable()
        let info = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard info.isSymbolicLink != true else { throw AppError.invalid(String(localized: "Symbolic links are not supported for skills")) }
        guard info.isDirectory == true else {
            guard url.lastPathComponent == "SKILL.md" else {
                throw AppError.invalid(String(localized: "Select SKILL.md or a skill folder containing it"))
            }
            return try add(documents: ["SKILL.md": Self.readEntrypoint(url)])
        }
        guard let directory else { return try add(documents: Self.readDocuments(url)) }

        refresh()
        let files = FileManager.default
        let staging = directory.appendingPathComponent(".import-" + UUID().uuidString)
        defer { try? files.removeItem(at: staging) }
        try files.copyItem(at: url, to: staging)
        let candidate = try SkillPackage.make(documents: Self.readDocuments(staging))
        if let existing = packages.first(where: { package in
            guard package.revision == candidate.revision, let location = locations[package.id] else { return false }
            return files.contentsEqual(atPath: location.path, andPath: staging.path)
        }) { return existing }

        try Task.checkCancellation()
        try files.moveItem(at: staging, to: directory.appendingPathComponent(candidate.id.uuidString))
        refresh()
        return candidate
    }
    private static func readEntrypoint(_ file: URL) throws -> String {
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true,
              let text = String(data: try Data(contentsOf: file), encoding: .utf8) else {
            throw AppError.invalid(String(localized: "SKILL.md must be a regular UTF-8 text file."))
        }
        return text
    }
    private static func readDocuments(_ url: URL) throws -> [String: String] {
        let rootInfo = try url.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard rootInfo.isSymbolicLink != true else { throw AppError.invalid(String(localized: "Symbolic links are not supported for skills")) }
        let entrypoint = url.appendingPathComponent("SKILL.md")
        guard FileManager.default.fileExists(atPath: entrypoint.path) else {
            throw AppError.invalid(String(localized: "A skill needs SKILL.md at its root."))
        }
        var documents = ["SKILL.md": try readEntrypoint(entrypoint)]
        let root = url.standardizedFileURL.path + "/"
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return documents }
        for case let file as URL in enumerator {
            try Task.checkCancellation()
            let path = file.standardizedFileURL.path
            guard path.hasPrefix(root) else { continue }
            let resource = String(path.dropFirst(root.count))
            guard resource != "SKILL.md", SkillPackage.validResource(resource),
                  let info = try? file.resourceValues(forKeys: keys), info.isRegularFile == true, info.isSymbolicLink != true,
                  let data = try? Data(contentsOf: file), let text = String(data: data, encoding: .utf8) else { continue }
            documents[resource] = text
        }
        return documents
    }
    func setEnabled(_ enabled: Bool, id: UUID) throws {
        try requireWritable(); refresh()
        guard let index = packages.firstIndex(where: { $0.id == id }) else { throw AppError.invalid(String(localized: "Skill not found")) }
        setDisabled(!enabled, id: id)
        packages[index].enabled = enabled
    }
    func remove(_ id: UUID) throws {
        try requireWritable(); refresh()
        guard ![Self.builtinID, Self.creatorID].contains(id),
              !builtinPackages.contains(where: { $0.id == id }) else {
            throw AppError.invalid(String(localized: "Built-in skills cannot be deleted"))
        }
        if let folder = locations[id] { try FileManager.default.removeItem(at: folder) }
        setDisabled(false, id: id)
        packages.removeAll { $0.id == id }; locations[id] = nil
    }
    private func reloadDisabledIDs() {
        if let defaults {
            disabledIDs = Set((defaults.stringArray(forKey: Self.disabledIDsKey) ?? []).compactMap(UUID.init(uuidString:)))
        }
    }
    private func setDisabled(_ disabled: Bool, id: UUID) {
        if disabled { disabledIDs.insert(id) } else { disabledIDs.remove(id) }
        guard let defaults else { return }
        if disabledIDs.isEmpty { defaults.removeObject(forKey: Self.disabledIDsKey) }
        else { defaults.set(disabledIDs.map(\.uuidString).sorted(), forKey: Self.disabledIDsKey) }
    }
    private func migrateDisabledMarkers(in root: URL) throws {
        let folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        for folder in folders {
            guard (try folder.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true else { continue }
            let marker = folder.appendingPathComponent(".disabled")
            guard FileManager.default.fileExists(atPath: marker.path) else { continue }
            setDisabled(true, id: Self.directoryID(folder.lastPathComponent))
            try FileManager.default.removeItem(at: marker)
        }
    }
    private func requireWritable() throws {
        try Task.checkCancellation()
        guard writable else { throw AppError.unavailable(warning ?? String(localized: "Skills are read-only")) }
    }
    private static func write(_ package: SkillPackage, to destination: URL) throws {
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".import-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        for (path, text) in package.documents {
            try Task.checkCancellation()
            let file = staging.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file, options: .completeFileProtection)
        }
        try FileManager.default.moveItem(at: staging, to: destination)
    }
    private func migrateArchive(at archiveURL: URL, to root: URL) throws {
        guard FileManager.default.fileExists(atPath: archiveURL.path) else { return }
        let info = try archiveURL.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey])
        guard info.isSymbolicLink != true, (info.fileSize ?? Int.max) <= 16 * 1_024 * 1_024 else { throw AppError.invalid(String(localized: "Invalid skill archive")) }
        let archive = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: archiveURL))
        guard archive.version == 1, Set(archive.packages.map(\.id)).count == archive.packages.count else { throw AppError.invalid(String(localized: "Unsupported skill archive version")) }
        // Validate every package before changing storage. A failed migration keeps the archive.
        for package in archive.packages {
            let checked = try SkillPackage.make(documents: package.documents)
            guard checked.revision == package.revision, checked.name == package.name, checked.summary == package.summary, checked.version == package.version else { throw AppError.invalid(String(localized: "Skill content verification failed")) }
        }
        for package in archive.packages {
            let destination = root.appendingPathComponent(package.id.uuidString)
            if FileManager.default.fileExists(atPath: destination.path) {
                let existing = try SkillPackage.make(documents: Self.readDocuments(destination))
                guard existing.revision == package.revision else { throw AppError.invalid(String(localized: "Skill content verification failed")) }
            } else { try Self.write(package, to: destination) }
        }
        for package in archive.packages {
            setDisabled(!package.enabled, id: package.id)
            let marker = root.appendingPathComponent(package.id.uuidString).appendingPathComponent(".disabled")
            if FileManager.default.fileExists(atPath: marker.path) { try FileManager.default.removeItem(at: marker) }
        }
        try FileManager.default.removeItem(at: archiveURL)
    }
}
