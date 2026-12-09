import SwiftUI
import UniformTypeIdentifiers

struct SFTPBrowserView: View {
    @ObservedObject var model: SFTPBrowserModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .frame(minWidth: 180)
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard model.isRemote, model.service != nil else { return false }
            loadDroppedURLs(providers) { urls in
                model.upload(urls, to: model.rootPath)
            }
            return true
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "externaldrive.connected.to.line.below")
                .foregroundColor(.accentColor)
                .font(.caption)
            Text(headerTitle)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.head)
            Spacer()
            if model.isRemote {
                Button { model.goUp() } label: {
                    Image(systemName: "arrow.up").font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Parent directory")
                .disabled(model.rootPath == "/")

                Button { model.goHome() } label: {
                    Image(systemName: "house").font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Home")

                Button { model.refresh() } label: {
                    Image(systemName: "arrow.clockwise").font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Refresh")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: .separatorColor).opacity(0.2))
    }

    private var headerTitle: String {
        guard model.isRemote else { return "SFTP" }
        let name = model.bookmarkName ?? "SFTP"
        return "\(name): \(model.rootPath)"
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if !model.isRemote {
            centered("SFTP is available when connected over SSH")
        } else if model.connecting {
            VStack(spacing: 8) {
                Spacer()
                ProgressView()
                Text("Connecting…").font(.caption).foregroundColor(.secondary)
                Spacer()
            }
        } else if let error = model.errorMessage, (model.children[model.rootPath]?.isEmpty ?? true) {
            centered(error)
        } else {
            List {
                if let error = model.errorMessage {
                    Text(error).font(.caption).foregroundColor(.red)
                }
                let roots = model.children[model.rootPath] ?? []
                ForEach(roots) { file in
                    SFTPRow(file: file, model: model)
                }
                if model.isLoading(model.rootPath) && roots.isEmpty {
                    HStack { ProgressView().controlSize(.small); Text("Loading…").font(.caption) }
                }
            }
            .listStyle(.sidebar)
        }
    }

    private func centered(_ text: String) -> some View {
        VStack {
            Spacer()
            Text(text)
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
            Spacer()
        }
    }

    // MARK: - Drop helper

    private func loadDroppedURLs(_ providers: [NSItemProvider], completion: @escaping ([URL]) -> Void) {
        var urls: [URL] = []
        let group = DispatchGroup()
        for provider in providers {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { urls.append(url) }
                group.leave()
            }
        }
        group.notify(queue: .main) { if !urls.isEmpty { completion(urls) } }
    }
}

struct SFTPRow: View {
    let file: RemoteFile
    @ObservedObject var model: SFTPBrowserModel

    var body: some View {
        Group {
            if file.isDirectory {
                DisclosureGroup(isExpanded: expandedBinding) {
                    let kids = model.children[file.path] ?? []
                    ForEach(kids) { child in
                        SFTPRow(file: child, model: model)
                    }
                    if model.isLoading(file.path) && kids.isEmpty {
                        HStack { ProgressView().controlSize(.small); Text("Loading…").font(.caption) }
                    }
                } label: { label }
            } else {
                label
            }
        }
        .id(file.path)
    }

    private var expandedBinding: Binding<Bool> {
        Binding(
            get: { model.isExpanded(file) },
            set: { _ in model.toggleExpand(file) }
        )
    }

    private var label: some View {
        Label {
            Text(file.name).font(.system(size: 12)).lineLimit(1)
        } icon: {
            Image(systemName: iconName)
                .foregroundColor(file.isDirectory ? .accentColor : .secondary)
        }
        .contextMenu {
            if !file.isDirectory {
                Button("Download…") { promptDownload() }
            }
        }
    }

    private var iconName: String {
        if file.isSymlink { return file.isDirectory ? "folder.badge.gearshape" : "link" }
        return file.isDirectory ? "folder.fill" : "doc"
    }

    private func promptDownload() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = file.name
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            model.download(file, to: url)
        }
    }
}
