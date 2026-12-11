import Foundation

/// A process-wide clipboard for SFTP copy/paste. Holds the source session and the
/// files that were copied, so a later paste (into the same server, another remote
/// directory, or a different server's tab) knows where to read them from.
@MainActor
final class SFTPClipboard {
    static let shared = SFTPClipboard()
    private(set) weak var sourceService: SFTPService?
    private(set) var files: [RemoteFile] = []

    var isEmpty: Bool { sourceService == nil || files.isEmpty }

    func set(_ files: [RemoteFile], from service: SFTPService) {
        self.files = files
        self.sourceService = service
    }
}

/// View model backing the SFTP browser panel (MobaXterm-style single-directory
/// view). Bound to the active tab's SFTP session; shows the contents of one
/// remote directory at a time and navigates in place rather than building a tree.
/// Main-actor bound to match SFTPService.
@MainActor
final class SFTPBrowserModel: ObservableObject {
    enum SortKey: String { case name, size, modified }

    @Published private(set) var service: SFTPService?
    @Published var bookmarkName: String?
    @Published var currentPath = "/"
    @Published private(set) var entries: [RemoteFile] = []
    @Published var selection: Set<String> = []
    @Published var connecting = false
    @Published var loading = false
    @Published var errorMessage: String?
    /// false = active tab is a local shell (no SFTP available).
    @Published private(set) var isRemote = false
    @Published var sortKey: SortKey = .name
    @Published var sortAscending = true

    private weak var boundTab: TerminalTab?

    /// Entries ordered by the current sort column, directories always grouped first.
    var sortedEntries: [RemoteFile] {
        let ordered = entries.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            let result: Bool
            switch sortKey {
            case .name:     result = a.name.localizedStandardCompare(b.name) == .orderedAscending
            case .size:     result = a.size == b.size
                ? a.name.localizedStandardCompare(b.name) == .orderedAscending
                : a.size < b.size
            case .modified: result = a.modified.localizedStandardCompare(b.modified) == .orderedAscending
            }
            return sortAscending ? result : !result
        }
        return ordered
    }

    var canGoUp: Bool { isRemote && currentPath != "/" }

    // MARK: - Binding to the active tab

    func attach(_ tab: TerminalTab?) {
        guard let tab, let bookmark = tab.bookmark else {
            boundTab = nil
            service = nil
            isRemote = false
            bookmarkName = nil
            reset()
            return
        }
        // Same tab already bound — nothing to do.
        if boundTab === tab, service != nil { return }

        boundTab = tab
        isRemote = true
        bookmarkName = bookmark.name

        if tab.sftp == nil {
            tab.sftp = SFTPService(bookmark: bookmark)
        }
        let svc = tab.sftp!
        service = svc
        reset()
        Task { await connectAndLoadRoot(svc) }
    }

    private func reset() {
        entries = []
        selection = []
        errorMessage = nil
    }

    // MARK: - Loading

    private func connectAndLoadRoot(_ svc: SFTPService) async {
        connecting = true
        errorMessage = nil
        do {
            try await svc.connect()
            guard service === svc else { return } // tab switched mid-connect
            currentPath = svc.homePath
            await load(svc, currentPath)
        } catch {
            if service === svc { errorMessage = error.localizedDescription }
        }
        connecting = false
    }

    private func load(_ svc: SFTPService, _ path: String) async {
        loading = true
        errorMessage = nil
        do {
            let files = try await svc.list(path)
            guard service === svc else { return }
            currentPath = path
            entries = files
            selection = []
        } catch {
            if service === svc {
                // Surface the failure instead of silently keeping the old listing.
                currentPath = path
                entries = []
                selection = []
                errorMessage = error.localizedDescription
            }
        }
        if service === svc { loading = false }
    }

    /// Ancestor paths from root down to the current directory, for the path menu.
    /// e.g. "/home/user" -> ["/", "/home", "/home/user"].
    var pathComponents: [(name: String, path: String)] {
        var result: [(String, String)] = [("/", "/")]
        var acc = ""
        for part in currentPath.split(separator: "/") {
            acc += "/" + part
            result.append((String(part), acc))
        }
        return result
    }

    // MARK: - Navigation

    func navigate(to path: String) {
        guard let svc = service else { return }
        Task { await load(svc, path) }
    }

    func open(_ file: RemoteFile) {
        guard file.isDirectory else { return }
        navigate(to: file.path)
    }

    func goUp() {
        guard canGoUp else { return }
        navigate(to: SFTPService.parentPath(currentPath))
    }

    func goHome() {
        guard let svc = service else { return }
        navigate(to: svc.homePath)
    }

    func refresh() {
        guard let svc = service else { return }
        Task { await load(svc, currentPath) }
    }

    func toggleSort(_ key: SortKey) {
        if sortKey == key { sortAscending.toggle() }
        else { sortKey = key; sortAscending = true }
    }

    // MARK: - File operations

    func download(_ file: RemoteFile, to local: URL) {
        guard let svc = service else { return }
        Task {
            do { try await svc.download(remote: file.path, to: local, recursive: file.isDirectory) }
            catch { errorMessage = error.localizedDescription }
        }
    }

    func upload(_ locals: [URL], to remoteDir: String) {
        guard let svc = service else { return }
        Task {
            for url in locals {
                let remote = SFTPService.joinPath(remoteDir, url.lastPathComponent)
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                do { try await svc.upload(local: url, to: remote, recursive: isDir) }
                catch { errorMessage = error.localizedDescription }
            }
            await load(svc, currentPath)
        }
    }

    func delete(_ files: [RemoteFile]) {
        guard let svc = service, !files.isEmpty else { return }
        Task {
            for file in files {
                do { try await svc.remove(file) }
                catch { errorMessage = error.localizedDescription }
            }
            await load(svc, currentPath)
        }
    }

    func createDirectory(named name: String) {
        guard let svc = service else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let path = SFTPService.joinPath(currentPath, trimmed)
        Task {
            do { try await svc.makeDirectory(path) }
            catch { errorMessage = error.localizedDescription }
            await load(svc, currentPath)
        }
    }

    func rename(_ file: RemoteFile, to newName: String) {
        guard let svc = service else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != file.name else { return }
        let dest = SFTPService.joinPath(SFTPService.parentPath(file.path), trimmed)
        Task {
            do { try await svc.rename(file.path, to: dest) }
            catch { errorMessage = error.localizedDescription }
            await load(svc, currentPath)
        }
    }

    func selectedFiles() -> [RemoteFile] {
        entries.filter { selection.contains($0.path) }
    }

    // MARK: - Copy / paste

    /// True when there is something on the SFTP clipboard to paste here.
    var canPaste: Bool { service != nil && !SFTPClipboard.shared.isEmpty }

    /// Copy the current selection to the SFTP clipboard for a later paste.
    func copySelection() {
        guard let svc = service else { return }
        let files = selectedFiles()
        guard !files.isEmpty else { return }
        SFTPClipboard.shared.set(files, from: svc)
    }

    /// Paste the clipboard's files into the current directory. Works within one
    /// server, across directories, or between two servers' tabs: each file is
    /// staged through a temporary local copy (download from source, upload to
    /// destination), which also covers the plain same-session copy case.
    func paste() {
        let clip = SFTPClipboard.shared
        guard let dst = service, let src = clip.sourceService, !clip.files.isEmpty else { return }
        let files = clip.files
        let destDir = currentPath
        Task {
            loading = true
            let base = FileManager.default.temporaryDirectory
                .appendingPathComponent("MacTerminal-SFTP-Paste", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
                for file in files {
                    var remoteDest = SFTPService.joinPath(destDir, file.name)
                    // Pasting into the same directory would overwrite the source;
                    // give the copy a distinct name instead.
                    if src === dst, remoteDest == file.path {
                        remoteDest = SFTPService.joinPath(destDir, Self.copyName(file.name))
                    }
                    let staged = base.appendingPathComponent(file.name)
                    try await src.download(remote: file.path, to: staged, recursive: file.isDirectory)
                    try await dst.upload(local: staged, to: remoteDest, recursive: file.isDirectory)
                }
            } catch {
                errorMessage = error.localizedDescription
            }
            try? FileManager.default.removeItem(at: base)
            await load(dst, destDir)
        }
    }

    /// "report.txt" -> "report copy.txt", "notes" -> "notes copy".
    private static func copyName(_ name: String) -> String {
        let ns = name as NSString
        let ext = ns.pathExtension
        guard !ext.isEmpty else { return "\(name) copy" }
        return "\(ns.deletingPathExtension) copy.\(ext)"
    }

    // MARK: - Drag-out support

    /// Download `file` (recursively for a directory) straight to `url`, for an
    /// `NSFilePromiseProvider` fulfilling a drag to Finder.
    func writePromise(_ file: RemoteFile, to url: URL) async throws {
        guard let svc = service else { throw SFTPError.notConnected }
        try await svc.download(remote: file.path, to: url, recursive: file.isDirectory)
    }
}
