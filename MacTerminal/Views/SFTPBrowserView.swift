import SwiftUI
import AppKit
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
    /// Editable text of the path bar; mirrors model.currentPath and is navigated on Enter.
    @State private var pathField = ""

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
        .onAppear { pathField = model.currentPath }
        .onChange(of: model.currentPath) { pathField = $0 }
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
            pathBar
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }

    /// Editable path bar: type a directory and press Enter to jump there, or use
    /// the chevron to pick any ancestor from a dropdown (MobaXterm-style).
    private var pathBar: some View {
        HStack(spacing: 2) {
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
                Image(systemName: "chevron.down").font(.system(size: 8))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Jump to a parent directory")

            TextField("Path", text: $pathField)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(1)
                .onSubmit { submitPath() }
                .help("Type a path and press Return to go there")
        }
    }

    private func submitPath() {
        let path = pathField.trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty else { pathField = model.currentPath; return }
        guard path != model.currentPath else { return }
        model.navigate(to: path)
    }

    private func toolButton(_ icon: String, _ help: String, disabled: Bool = false,
                            _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.caption) }
            .buttonStyle(.borderless)
            .disabled(disabled)
            .help(help)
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
            // A native table so multi-selection, multi-file drag-out to Finder,
            // copy/paste and column sorting all behave like a real file browser.
            SFTPFileTable(
                model: model,
                onDownload: { promptDownload($0) },
                onRename: { file in renameText = file.name; renameTarget = file },
                onNewFolder: { newFolderName = ""; showNewFolder = true },
                onDelete: { deleteTargets = $0 },
                onUpload: { promptUpload() }
            )
        }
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

// MARK: - Native file table

/// An NSTableView-backed file list. SwiftUI's `List`/`onDrag` can only drag a
/// single item and does not coexist well with per-row gestures, so the list is
/// AppKit: native multi-selection, multi-file drag-out via file promises,
/// double-click, column sorting and ⌘C/⌘V copy/paste.
struct SFTPFileTable: NSViewRepresentable {
    @ObservedObject var model: SFTPBrowserModel
    var onDownload: (RemoteFile) -> Void
    var onRename: (RemoteFile) -> Void
    var onNewFolder: () -> Void
    var onDelete: ([RemoteFile]) -> Void
    var onUpload: () -> Void

    static let nameID = NSUserInterfaceItemIdentifier("name")
    static let sizeID = NSUserInterfaceItemIdentifier("size")
    static let dateID = NSUserInterfaceItemIdentifier("modified")

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = SFTPTableView()
        table.delegate = context.coordinator
        table.dataSource = context.coordinator
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.rowHeight = 20
        table.intercellSpacing = NSSize(width: 0, height: 1)
        table.usesAlternatingRowBackgroundColors = false
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        if #available(macOS 11.0, *) { table.style = .inset }

        let nameCol = NSTableColumn(identifier: Self.nameID)
        nameCol.title = "Name"
        nameCol.minWidth = 120
        nameCol.width = 180
        nameCol.resizingMask = [.autoresizingMask, .userResizingMask]
        nameCol.sortDescriptorPrototype = NSSortDescriptor(key: "name", ascending: true)
        table.addTableColumn(nameCol)

        let sizeCol = NSTableColumn(identifier: Self.sizeID)
        sizeCol.title = "Size"
        sizeCol.minWidth = 50
        sizeCol.width = 64
        sizeCol.resizingMask = .userResizingMask
        sizeCol.sortDescriptorPrototype = NSSortDescriptor(key: "size", ascending: true)
        table.addTableColumn(sizeCol)

        let dateCol = NSTableColumn(identifier: Self.dateID)
        dateCol.title = "Modified"
        dateCol.minWidth = 70
        dateCol.width = 100
        dateCol.resizingMask = .userResizingMask
        dateCol.sortDescriptorPrototype = NSSortDescriptor(key: "modified", ascending: true)
        table.addTableColumn(dateCol)

        table.sortDescriptors = [NSSortDescriptor(key: model.sortKey.rawValue,
                                                  ascending: model.sortAscending)]

        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))

        // Drag out to Finder (copy); accept file drops in (upload).
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.registerForDraggedTypes([.fileURL])

        table.onCopy = { [weak coordinator = context.coordinator] in
            guard let c = coordinator else { return }
            MainActor.assumeIsolated { c.parent.model.copySelection() }
        }
        table.onPaste = { [weak coordinator = context.coordinator] in
            guard let c = coordinator else { return }
            MainActor.assumeIsolated { c.parent.model.paste() }
        }

        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        context.coordinator.table = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.rows = model.sortedEntries
        context.coordinator.table?.reloadData()
        context.coordinator.applySelection(model.selection)
    }

    static func iconName(_ file: RemoteFile) -> String {
        if file.isSymlink { return file.isDirectory ? "folder.badge.gearshape" : "link" }
        return file.isDirectory ? "folder.fill" : "doc"
    }

    // MARK: Coordinator

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate,
                             NSMenuDelegate, NSFilePromiseProviderDelegate {
        var parent: SFTPFileTable
        weak var table: SFTPTableView?
        var rows: [RemoteFile] = []
        private var isSyncingSelection = false
        private let promiseQueue = OperationQueue()

        init(_ parent: SFTPFileTable) { self.parent = parent }

        // MARK: Data

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?,
                       row: Int) -> NSView? {
            guard let col = tableColumn, row < rows.count else { return nil }
            let file = rows[row]
            let id = col.identifier
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView)
                ?? makeCell(id: id)
            switch id {
            case SFTPFileTable.nameID:
                cell.textField?.stringValue = file.name
                let img = NSImage(systemSymbolName: SFTPFileTable.iconName(file),
                                  accessibilityDescription: nil)
                cell.imageView?.image = img
                cell.imageView?.contentTintColor = file.isDirectory
                    ? .controlAccentColor : .secondaryLabelColor
            case SFTPFileTable.sizeID:
                cell.textField?.stringValue = file.sizeText
            default:
                cell.textField?.stringValue = file.modified
            }
            return cell
        }

        private func makeCell(id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
            let cell = NSTableCellView()
            cell.identifier = id
            let tf = NSTextField(labelWithString: "")
            tf.translatesAutoresizingMaskIntoConstraints = false
            tf.cell?.lineBreakMode = id == SFTPFileTable.nameID ? .byTruncatingMiddle : .byTruncatingTail
            cell.textField = tf
            cell.addSubview(tf)

            if id == SFTPFileTable.nameID {
                tf.font = .systemFont(ofSize: 12)
                tf.alignment = .left
                let iv = NSImageView()
                iv.translatesAutoresizingMaskIntoConstraints = false
                cell.imageView = iv
                cell.addSubview(iv)
                NSLayoutConstraint.activate([
                    iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    iv.widthAnchor.constraint(equalToConstant: 14),
                    iv.heightAnchor.constraint(equalToConstant: 14),
                    tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 5),
                    tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                    tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                ])
            } else {
                tf.font = .systemFont(ofSize: 11)
                tf.textColor = .secondaryLabelColor
                tf.alignment = id == SFTPFileTable.sizeID ? .right : .left
                NSLayoutConstraint.activate([
                    tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                    tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                ])
            }
            return cell
        }

        // MARK: Sorting

        func tableView(_ tableView: NSTableView,
                       sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard let d = tableView.sortDescriptors.first, let key = d.key else { return }
            MainActor.assumeIsolated {
                switch key {
                case "name":     parent.model.sortKey = .name
                case "size":     parent.model.sortKey = .size
                case "modified": parent.model.sortKey = .modified
                default:         break
                }
                parent.model.sortAscending = d.ascending
            }
        }

        // MARK: Selection

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncingSelection, let table else { return }
            let paths = Set(table.selectedRowIndexes.compactMap {
                $0 < rows.count ? rows[$0].path : nil
            })
            MainActor.assumeIsolated {
                if parent.model.selection != paths { parent.model.selection = paths }
            }
        }

        func applySelection(_ paths: Set<String>) {
            guard let table else { return }
            let wanted = IndexSet(rows.enumerated().compactMap {
                paths.contains($1.path) ? $0 : nil
            })
            guard table.selectedRowIndexes != wanted else { return }
            isSyncingSelection = true
            table.selectRowIndexes(wanted, byExtendingSelection: false)
            isSyncingSelection = false
        }

        // MARK: Double-click

        @objc func doubleClicked(_ sender: Any?) {
            guard let table, table.clickedRow >= 0, table.clickedRow < rows.count else { return }
            let file = rows[table.clickedRow]
            MainActor.assumeIsolated {
                if file.isDirectory { parent.model.open(file) } else { parent.onDownload(file) }
            }
        }

        // MARK: Drag out (file promises)

        func tableView(_ tableView: NSTableView,
                       pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard row < rows.count else { return nil }
            let file = rows[row]
            let type: UTType = file.isDirectory
                ? .folder
                : (UTType(filenameExtension: (file.name as NSString).pathExtension) ?? .data)
            let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
            provider.userInfo = file
            return provider
        }

        func filePromiseProvider(_ p: NSFilePromiseProvider,
                                 fileNameForType fileType: String) -> String {
            (p.userInfo as? RemoteFile)?.name ?? "download"
        }

        func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
            promiseQueue
        }

        func filePromiseProvider(_ p: NSFilePromiseProvider, writePromiseTo url: URL,
                                 completionHandler: @escaping (Error?) -> Void) {
            guard let file = p.userInfo as? RemoteFile else { completionHandler(nil); return }
            Task { @MainActor in
                do {
                    try await self.parent.model.writePromise(file, to: url)
                    completionHandler(nil)
                } catch {
                    completionHandler(error)
                }
            }
        }

        // MARK: Drop in (upload)

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo,
                       proposedRow row: Int,
                       proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
            // Our own rows are a drag-out, not an upload.
            if info.draggingSource as AnyObject? === tableView { return [] }
            tableView.setDropRow(-1, dropOperation: .on)
            return info.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: nil)
                ? .copy : []
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
                       row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            guard let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                                 options: nil) as? [URL],
                  !urls.isEmpty else { return false }
            MainActor.assumeIsolated { parent.model.upload(urls, to: parent.model.currentPath) }
            return true
        }

        // MARK: Context menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table else { return }
            let clicked = table.clickedRow
            MainActor.assumeIsolated {
                let model = parent.model
                if clicked >= 0, clicked < rows.count {
                    let file = rows[clicked]
                    if !model.selection.contains(file.path) {
                        table.selectRowIndexes(IndexSet(integer: clicked), byExtendingSelection: false)
                    }
                    let targets = contextTargets(for: file, in: model)
                    if file.isDirectory {
                        addItem(menu, "Open", #selector(menuOpen(_:)), file)
                    } else if targets.count == 1 {
                        addItem(menu, "Download…", #selector(menuDownload(_:)), file)
                    }
                    if targets.count == 1 {
                        addItem(menu, "Rename…", #selector(menuRename(_:)), file)
                    }
                    addItem(menu, "Copy", #selector(menuCopy(_:)), nil)
                    addItem(menu, targets.count > 1 ? "Delete \(targets.count) Items" : "Delete",
                            #selector(menuDelete(_:)), targets)
                    menu.addItem(.separator())
                }
                addItem(menu, "Paste", #selector(menuPaste(_:)), nil, enabled: model.canPaste)
                menu.addItem(.separator())
                addItem(menu, "New Folder…", #selector(menuNewFolder(_:)), nil)
                addItem(menu, "Upload Files…", #selector(menuUpload(_:)), nil)
                addItem(menu, "Refresh", #selector(menuRefresh(_:)), nil)
            }
        }

        private func addItem(_ menu: NSMenu, _ title: String, _ action: Selector,
                             _ represented: Any?, enabled: Bool = true) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = represented
            item.isEnabled = enabled
            menu.addItem(item)
        }

        @MainActor
        private func contextTargets(for file: RemoteFile, in model: SFTPBrowserModel) -> [RemoteFile] {
            if model.selection.contains(file.path), model.selection.count > 1 {
                return model.selectedFiles()
            }
            return [file]
        }

        @objc private func menuOpen(_ s: NSMenuItem) {
            guard let f = s.representedObject as? RemoteFile else { return }
            MainActor.assumeIsolated { parent.model.open(f) }
        }
        @objc private func menuDownload(_ s: NSMenuItem) {
            guard let f = s.representedObject as? RemoteFile else { return }
            MainActor.assumeIsolated { parent.onDownload(f) }
        }
        @objc private func menuRename(_ s: NSMenuItem) {
            guard let f = s.representedObject as? RemoteFile else { return }
            MainActor.assumeIsolated { parent.onRename(f) }
        }
        @objc private func menuDelete(_ s: NSMenuItem) {
            guard let t = s.representedObject as? [RemoteFile] else { return }
            MainActor.assumeIsolated { parent.onDelete(t) }
        }
        @objc private func menuCopy(_ s: NSMenuItem) {
            MainActor.assumeIsolated { parent.model.copySelection() }
        }
        @objc private func menuPaste(_ s: NSMenuItem) {
            MainActor.assumeIsolated { parent.model.paste() }
        }
        @objc private func menuNewFolder(_ s: NSMenuItem) {
            MainActor.assumeIsolated { parent.onNewFolder() }
        }
        @objc private func menuUpload(_ s: NSMenuItem) {
            MainActor.assumeIsolated { parent.onUpload() }
        }
        @objc private func menuRefresh(_ s: NSMenuItem) {
            MainActor.assumeIsolated { parent.model.refresh() }
        }
    }
}

/// NSTableView subclass that routes ⌘C / ⌘V to the copy/paste handlers.
final class SFTPTableView: NSTableView {
    var onCopy: () -> Void = {}
    var onPaste: () -> Void = {}

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command),
           let c = event.charactersIgnoringModifiers?.lowercased() {
            if c == "c" { onCopy(); return }
            if c == "v" { onPaste(); return }
        }
        super.keyDown(with: event)
    }
}
