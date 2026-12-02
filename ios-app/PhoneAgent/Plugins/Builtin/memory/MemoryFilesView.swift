import MarkdownUI
import SwiftUI
import UIKit

struct MemoryFilesView: View {
    let memory: MarkdownMemory

    var body: some View {
        MemoryFileLoadView(errorTitle: String(localized: "Could not load memory files"), load: { try await memory.files() }) { files in
            List {
                if files.isEmpty {
                    ContentUnavailableView(String(localized: "No memory files yet"), systemImage: "doc.text")
                        .listRowBackground(Color.clear)
                }
                ForEach(files) { file in
                    NavigationLink {
                        MemoryFileDetail(memory: memory, file: file, files: files)
                    } label: {
                        Text(verbatim: file.title)
                    }
                }
            }
        }
        .navigationTitle(String(localized: "Memory"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct MemoryFileDetail: View {
    let memory: MarkdownMemory
    let file: MarkdownMemory.File
    let files: [MarkdownMemory.File]
    @State private var linkedFile: MarkdownMemory.File?

    var body: some View {
        MemoryFileLoadView(errorTitle: String(localized: "Could not read the file"), load: { try await memory.contents(of: file) }) { text in
            ScrollView {
                Markdown(text, baseURL: file.url)
                    .markdownTheme(.basic)
                    .markdownImageProvider(MemoryFileImages())
                    .markdownInlineImageProvider(MemoryFileImages())
                    .textSelection(.enabled)
                    .contextMenu {
                        Button(String(localized: "Copy"), systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
                    }
                    .environment(\.openURL, OpenURLAction { url in
                        if url.isFileURL, let target = files.first(where: { $0.url.standardizedFileURL == url.standardizedFileURL }) {
                            linkedFile = target
                            return .handled
                        }
                        return .systemAction
                    })
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
        }
        .navigationTitle(file.title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $linkedFile) { target in
            MemoryFileDetail(memory: memory, file: target, files: files)
        }
    }
}

private struct MemoryFileImages: MarkdownUI.ImageProvider, MarkdownUI.InlineImageProvider {
    func makeImage(url: URL?) -> some View {
        if let url {
            if let image = localImage(at: url) {
                image.resizable().scaledToFit()
            } else {
                Link(url.lastPathComponent.isEmpty ? url.absoluteString : url.lastPathComponent, destination: url)
            }
        }
    }

    func image(with url: URL, label: String) async throws -> Image {
        localImage(at: url) ?? Image(systemName: "photo")
    }

    private func localImage(at url: URL) -> Image? {
        guard url.isFileURL, let image = UIImage(contentsOfFile: url.path(percentEncoded: false)) else { return nil }
        return Image(uiImage: image)
    }
}

private struct MemoryFileLoadView<Value: Sendable, Content: View>: View {
    let errorTitle: String
    let load: () async throws -> Value
    @ViewBuilder let content: (Value) -> Content
    @State private var result: Result<Value, Error>?
    @State private var attempt = 0

    var body: some View {
        Group {
            switch result {
            case .success(let value):
                content(value)
            case .failure:
                ContentUnavailableView {
                    Label(errorTitle, systemImage: "exclamationmark.triangle")
                } actions: {
                    Button(String(localized: "Try again")) { attempt += 1 }
                }
            case nil:
                ProgressView()
            }
        }
        .task(id: attempt) { await reload() }
        .refreshable { await reload() }
    }

    private func reload() async {
        do {
            let value = try await load()
            if !Task.isCancelled { result = .success(value) }
        } catch {
            if !Task.isCancelled { result = .failure(error) }
        }
    }
}
