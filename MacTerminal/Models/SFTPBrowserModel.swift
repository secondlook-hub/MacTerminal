import Foundation

/// View model backing the SFTP browser panel. Bound to the active tab's SFTP
/// session; loads directory contents lazily as folders are expanded and caches
/// them per path. Main-actor bound to match SFTPService.
@MainActor
final class SFTPBrowserModel: ObservableObject {
    @Published private(set) var service: SFTPService?
    @Published var bookmarkName: String?
    @Published var rootPath = "/"
    @Published var children: [String: [RemoteFile]] = [:]
    @Published var expandedPaths: Set<String> = []
    @Published var loadingPaths: Set<String> = []
    @Published var connecting = false
    @Published var errorMessage: String?
    /// nil = active tab is a local shell (no SFTP available).
    @Published private(set) var isRemote = false

    private weak var boundTab: TerminalTab?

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
        children = [:]
        expandedPaths = []
        loadingPaths = []
        errorMessage = nil
    }

    // MARK: - Loading

    private func connectAndLoadRoot(_ svc: SFTPService) async {
        connecting = true
        errorMessage = nil
        do {
            try await svc.connect()
            guard service === svc else { return } // tab switched mid-connect
            rootPath = svc.homePath
            await loadDir(svc, rootPath)
        } catch {
            if service === svc { errorMessage = error.localizedDescription }
        }
        connecting = false
    }

    private func loadDir(_ svc: SFTPService, _ path: String) async {
        loadingPaths.insert(path)
        do {
            let files = try await svc.list(path)
            if service === svc { children[path] = files }
        } catch {
            if service === svc {
                errorMessage = error.localizedDescription
                children[path] = []
            }
        }
        loadingPaths.remove(path)
    }

    // MARK: - Interaction

    func toggleExpand(_ file: RemoteFile) {
        guard file.isDirectory else { return }
        if expandedPaths.contains(file.path) {
            expandedPaths.remove(file.path)
        } else {
            expandedPaths.insert(file.path)
            if children[file.path] == nil, let svc = service {
                Task { await loadDir(svc, file.path) }
            }
        }
    }

    func isExpanded(_ file: RemoteFile) -> Bool { expandedPaths.contains(file.path) }
    func isLoading(_ path: String) -> Bool { loadingPaths.contains(path) }

    func refresh() {
        guard let svc = service else { return }
        let toReload = [rootPath] + children.keys.filter { expandedPaths.contains($0) }
        for path in Set(toReload) {
            Task { await loadDir(svc, path) }
        }
    }

    func goUp() {
        guard service != nil, rootPath != "/" else { return }
        rootPath = SFTPService.parentPath(rootPath)
        if children[rootPath] == nil, let svc = service {
            Task { await loadDir(svc, rootPath) }
        }
    }

    func goHome() {
        guard let svc = service else { return }
        rootPath = svc.homePath
        if children[rootPath] == nil {
            Task { await loadDir(svc, rootPath) }
        }
    }

    // MARK: - Transfers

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
            await loadDir(svc, remoteDir)
        }
    }
}
