import SwiftUI
import UniformTypeIdentifiers

/// MobaXterm-style SFTP panel: a toolbar, an editable path bar, a sortable
/// column header, and a flat single-directory file list. Folders are entered by
/// double-click (navigate in place), not expanded as a tree.
struct SFTPBrowserView: View {
    @ObservedObject var model: SFTPBrowserModel

    @State private var renameTarget: RemoteFile?
    @State private var renameText = ""
    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var deleteTargets: [RemoteFile] = []

    // Column widths shared by the header and the rows so they line up.
    private let sizeWidth: CGFloat = 60
    private let dateWidth: CGFloat = 86

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if model.isRemote {
                toolbar
                Divider()
            }
            content
            if model.isRemote {
                Divider()
                statusBar
            }
        }
        .frame(minWidth: 220)
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard model.isRemote, model.service != nil else { return false }
            loadDroppedURLs(providers) { urls in
                model.upload(urls, to: model.currentPath)
            }
            return true
        }
        .alert("New Folder", isPresented: $showNewFolder) {
            TextField("Folder name", text: $newFolderName)
            Button("Create") { model.createDirectory(named: newFolderName); newFolderName = "" }
            Button("Cancel", role: .cancel) { newFolderName = "" }
        }
        .alert("Rename", isPresented: Binding(get: { renameTarget != nil },
                                              set: { if !$0 { renameTarget = nil } })) {
            TextField("New name", text: $renameText)
            Button("Rename") {
                if let t = renameTarget { model.rename(t, to: renameText) }
                renameTarget = nil
            }
            Button("Cancel", role: .cancel) { renameTarget = nil }
        }
        .alert("Delete \(deleteTargets.count) item\(deleteTargets.count == 1 ? "" : "s")?",
               isPresented: Binding(get: { !deleteTargets.isEmpty },
                                    set: { if !$0 { deleteTargets = [] } })) {
            Button("Delete", role: .destructive) { model.delete(deleteTargets); deleteTargets = [] }
            Button("Cancel", role: .cancel) { deleteTargets = [] }
        } message: {
            Text(deleteMessage)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "externaldrive.connected.to.line.below")
                .foregroundColor(.accentColor)
                .font(.caption)
            Text(model.isRemote ? (model.bookmarkName ?? "SFTP") : "SFTP")
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            if model.loading { ProgressView().controlSize(.small) }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: .separatorColor).opacity(0.2))
    }

    // MARK: - Toolbar + path bar

    private var toolbar: some View {
        HStack(spacing: 4) {
            toolButton("arrow.up", "Parent directory", disabled: !model.canGoUp) { model.goUp() }
            toolButton("house", "Home") { model.goHome() }
            toolButton("arrow.clockwise", "Refresh") { model.refresh() }
            toolButton("folder.badge.plus", "New folder") { newFolderName = ""; showNewFolder = true }
            toolButton("square.and.arrow.up", "Upload files…") { promptUpload() }
            pathMenu
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }

    /// Clickable path bar: shows the current directory and, on click, drops down
    /// the full ancestor chain so any parent is one click away (MobaXterm-style).
    private var pathMenu: some View {
        Menu {
            // Deepest first so parents are easy to reach going down the menu.
            ForEach(model.pathComponents.reversed(), id: \.path) { comp in
                Button {
                    model.navigate(to: comp.path)
                } label: {
                    Label(comp.path == "/" ? "/" : comp.name,
                          systemImage: comp.path == model.currentPath ? "folder.fill" : "folder")
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "chevron.down").font(.system(size: 8))
                Text(model.currentPath)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .menuStyle(.borderlessButton)
        .help("Jump to a parent directory")
    }

    private func toolButton(_ icon: String, _ help: String, disabled: Bool = false,
                            _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.caption) }
            .buttonStyle(.borderless)
            .disabled(disabled)
            .help(help)
    }

    // MARK: - Column header

    private var columnHeader: some View {
        HStack(spacing: 6) {
            sortLabel("Name", .name).frame(maxWidth: .infinity, alignment: .leading)
            sortLabel("Size", .size).frame(width: sizeWidth, alignment: .trailing)
            sortLabel("Modified", .modified).frame(width: dateWidth, alignment: .leading)
        }
        .font(.system(size: 10).weight(.medium))
        .foregroundColor(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(Color(nsColor: .separatorColor).opacity(0.12))
    }

    private func sortLabel(_ title: String, _ key: SFTPBrowserModel.SortKey) -> some View {
        Button { model.toggleSort(key) } label: {
            HStack(spacing: 2) {
                Text(title)
                if model.sortKey == key {
                    Image(systemName: model.sortAscending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 7))
                }
            }
        }
        .buttonStyle(.plain)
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
        } else if let error = model.errorMessage, model.entries.isEmpty {
            centered(error)
        } else {
            VStack(spacing: 0) {
                columnHeader
                Divider()
                fileList
            }
        }
    }

    private var fileList: some View {
        List(selection: $model.selection) {
            if model.canGoUp {
                upRow
            }
            ForEach(model.sortedEntries) { file in
                fileRow(file)
                    .tag(file.path)
            }
        }
        .listStyle(.inset)
        .environment(\.defaultMinListRowHeight, 22)
    }

    private var upRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.turn.left.up").foregroundColor(.accentColor)
            Text("..").font(.system(size: 12))
            Spacer()
        }
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture(count: 2).onEnded { model.goUp() })
    }

    private func fileRow(_ file: RemoteFile) -> some View {
        HStack(spacing: 6) {
            Image(systemName: iconName(file))
                .foregroundColor(file.isDirectory ? .accentColor : .secondary)
                .frame(width: 14)
            Text(file.name)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(file.sizeText)
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .frame(width: sizeWidth, alignment: .trailing)
            Text(file.modified)
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .frame(width: dateWidth, alignment: .leading)
        }
        .contentShape(Rectangle())
        .help("\(file.permissions)  \(file.owner):\(file.group)")
        .simultaneousGesture(TapGesture(count: 2).onEnded {
            if file.isDirectory { model.open(file) } else { promptDownload(file) }
        })
        .contextMenu { rowMenu(file) }
    }

    @ViewBuilder
    private func rowMenu(_ file: RemoteFile) -> some View {
        let targets = contextTargets(for: file)
        if file.isDirectory {
            Button("Open") { model.open(file) }
        } else if targets.count == 1 {
            Button("Download…") { promptDownload(file) }
        }
        if targets.count == 1 {
            Button("Rename…") { renameText = file.name; renameTarget = file }
        }
        Button("Delete", role: .destructive) { deleteTargets = targets }
        Divider()
        Button("New Folder…") { newFolderName = ""; showNewFolder = true }
        Button("Upload Files…") { promptUpload() }
        Button("Refresh") { model.refresh() }
    }

    /// Right-clicking a row acts on the whole selection when the row is part of a
    /// multi-selection, otherwise just on that row.
    private func contextTargets(for file: RemoteFile) -> [RemoteFile] {
        if model.selection.contains(file.path), model.selection.count > 1 {
            return model.selectedFiles()
        }
        return [file]
    }

    // MARK: - Status bar

    private var statusBar: some View {
        HStack {
            Text("\(model.entries.count) item\(model.entries.count == 1 ? "" : "s")")
            if !model.selection.isEmpty {
                Text("· \(model.selection.count) selected")
            }
            Spacer()
        }
        .font(.system(size: 10))
        .foregroundColor(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
    }

    // MARK: - Helpers

    private func iconName(_ file: RemoteFile) -> String {
        if file.isSymlink { return file.isDirectory ? "folder.badge.gearshape" : "link" }
        return file.isDirectory ? "folder.fill" : "doc"
    }

    private var deleteMessage: String {
        if deleteTargets.count == 1 { return "“\(deleteTargets[0].name)” will be removed from the server." }
        return "These items will be removed from the server."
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
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func promptDownload(_ file: RemoteFile) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = file.name
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            model.download(file, to: url)
        }
    }

    private func promptUpload() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            model.upload(panel.urls, to: model.currentPath)
        }
    }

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
