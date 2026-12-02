import Foundation

/// Files available to the settings viewer for one specific skill installation.
struct SkillFiles: Sendable {
    struct Entry: Hashable, Identifiable {
        let path: String
        let isDirectory: Bool
        var id: String { path }
        var name: String { (path as NSString).lastPathComponent }
    }

    let directory: URL?
    let documents: [String: String]

    @concurrent func entries(in folder: String) async throws -> [Entry] {
        let prefix = folder.isEmpty ? "" : folder + "/"
        let entries: [Entry]
        if let directory {
            let parent = folder.isEmpty ? directory : directory.appendingPathComponent(folder, isDirectory: true)
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
            let children = try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: Array(keys),
                                                                       options: [.skipsHiddenFiles])
            entries = try children.compactMap { child in
                let info = try child.resourceValues(forKeys: keys)
                guard info.isSymbolicLink != true, info.isDirectory == true || info.isRegularFile == true else { return nil }
                return Entry(path: prefix + child.lastPathComponent, isDirectory: info.isDirectory == true)
            }
        } else {
            let children = documents.keys.compactMap { path -> Entry? in
                guard path.hasPrefix(prefix) else { return nil }
                let parts = path.dropFirst(prefix.count).split(separator: "/", maxSplits: 1)
                guard let name = parts.first else { return nil }
                return Entry(path: prefix + name, isDirectory: parts.count == 2)
            }
            entries = Array(Set(children))
        }
        return entries.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    @concurrent func text(at path: String) async throws -> String {
        if let text = documents[path] { return text }
        guard let directory else { throw AppError.invalid(String(localized: "This version does not contain this document")) }
        let data = try Data(contentsOf: directory.appendingPathComponent(path), options: .mappedIfSafe)
        if data.starts(with: [0xfe, 0xff]) || data.starts(with: [0xff, 0xfe]),
           let text = String(data: data, encoding: .utf16) { return text }
        if !data.contains(0), let text = String(data: data, encoding: .utf8) { return text }
        throw AppError.invalid(String(localized: "This file cannot be displayed as text."))
    }
}
