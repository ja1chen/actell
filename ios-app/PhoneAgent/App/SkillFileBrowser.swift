import SwiftUI

struct SkillFileBrowser: View {
    let files: SkillFiles
    @State private var selection = "SKILL.md"
    @State private var choosingFile = false
    @State private var folders: [String] = []

    var body: some View {
        VStack(spacing: 0) {
            Button {
                choosingFile = true
            } label: {
                HStack {
                    Image(systemName: "folder")
                    Text(verbatim: selection).lineLimit(2).truncationMode(.middle)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
                .padding(.horizontal).padding(.vertical, 12).contentShape(Rectangle())
            }
            .accessibilityLabel(String(localized: "Choose a file"))
            .accessibilityValue(selection)
            .accessibilityIdentifier("chooseSkillFile")
            Divider()
            SkillTextPreview(files: files, path: selection).id(selection)
        }
        .sheet(isPresented: $choosingFile) {
            NavigationStack(path: $folders) {
                folder("")
                    .navigationDestination(for: String.self) { folder($0) }
            }
        }
    }

    private func folder(_ path: String) -> some View {
        SkillFolderView(files: files, path: path, selection: selection) { file in
            selection = file
            choosingFile = false
        }
        .navigationTitle(path.isEmpty ? String(localized: "Choose a file") : (path as NSString).lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button(String(localized: "Close")) { choosingFile = false } }
        }
    }
}

private struct SkillFolderView: View {
    let files: SkillFiles
    let path: String
    let selection: String
    let select: (String) -> Void
    @State private var result: Result<[SkillFiles.Entry], Error>?

    var body: some View {
        Group {
            switch result {
            case .success(let entries) where entries.isEmpty:
                ContentUnavailableView(String(localized: "This folder is empty"), systemImage: "folder")
            case .success(let entries):
                List(entries) { entry in
                    let label = Label { Text(verbatim: entry.name) } icon: { Image(systemName: entry.isDirectory ? "folder" : "doc.text") }
                    if entry.isDirectory {
                        NavigationLink(value: entry.path) { label }
                    } else {
                        Button { select(entry.path) } label: {
                            HStack {
                                label
                                Spacer()
                                if entry.path == selection { Image(systemName: "checkmark").foregroundStyle(.tint) }
                            }
                        }
                        .foregroundStyle(.primary)
                        .accessibilityAddTraits(entry.path == selection ? .isSelected : [])
                    }
                }
            case .failure(let error):
                ContentUnavailableView(String(localized: "Could not read the skill"), systemImage: "folder",
                                       description: Text(error.localizedDescription))
            case nil:
                ProgressView()
            }
        }
        .task(id: path) {
            do { result = .success(try await files.entries(in: path)) }
            catch { result = .failure(error) }
        }
    }
}

private struct SkillTextPreview: View {
    let files: SkillFiles
    let path: String
    @State private var result: Result<String, Error>?

    var body: some View {
        Group {
            switch result {
            case .success(let text):
                ScrollView {
                    Text(verbatim: text).font(.body.monospaced()).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding()
                }
                .accessibilityIdentifier("skillDocument")
            case .failure(let error):
                ContentUnavailableView(String(localized: "Could not display the file"), systemImage: "doc.text",
                                       description: Text(error.localizedDescription))
            case nil:
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: files.documents[path]) {
            do {
                let text = try await files.text(at: path)
                if !Task.isCancelled { result = .success(text) }
            } catch {
                if !Task.isCancelled { result = .failure(error) }
            }
        }
    }
}
