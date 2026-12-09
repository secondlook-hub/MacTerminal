import Foundation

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
            do { try await svc.download(remote: file.path, to: local) }
            catch { errorMessage = error.localizedDescription }
        }
    }

    func upload(_ locals: [URL], to remoteDir: String) {
        guard let svc = service else { return }
        Task {
            for url in locals {
                let remote = SFTPService.joinPath(remoteDir, url.lastPathComponent)
                do { try await svc.upload(local: url, to: remote) }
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
}
