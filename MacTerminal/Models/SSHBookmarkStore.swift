import Foundation

/// App-wide hook letting a terminal pane resolve a stored password for a host
/// typed as an `ssh` command, without the pane needing a reference to the
/// (view-owned) bookmark store. Registered once at launch.
enum SSHPasswordResolver {
    /// (host, username?) -> stored password, or nil if none should be sent.
    static var lookup: ((_ host: String, _ username: String?) -> String?)?
}

/// Extracts the remote destination of a typed remote-access command line
/// (`ssh`, `scp`, `sftp`, `rsync`). Best-effort: it only needs the host (and
/// optionally the user) to match a bookmark; the remote command, the paths and
/// most options are ignored. Port is parsed where cheap but is not used for
/// matching.
enum SSHCommandParser {
    struct Target: Equatable {
        var host: String
        var username: String?
        var port: Int?
    }

    /// OpenSSH `ssh` options that consume a following argument.
    private static let optionsWithArg: Set<Character> =
        ["B", "b", "c", "D", "E", "e", "F", "I", "i", "J", "L", "l", "m", "O", "o", "p", "Q", "R", "S", "W", "w"]

    static func parse(_ commandLine: String) -> Target? {
        let tokens = commandLine
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .map(String.init)
        guard let first = tokens.first else { return nil }
        // Match on the command's basename, so `/usr/bin/ssh` works too.
        let cmdName = first.split(separator: "/").last.map(String.init) ?? first
        switch cmdName {
        case "ssh":
            return parseSSH(tokens)
        case "scp", "sftp", "rsync":
            return parseCopy(tokens, command: cmdName)
        default:
            return nil
        }
    }

    /// `ssh [options] [user@]host [remote command]` — port via `-p`.
    private static func parseSSH(_ tokens: [String]) -> Target? {
        var username: String?
        var port: Int?
        var host: String?

        var i = 1
        while i < tokens.count {
            let tok = tokens[i]
            if tok == "--" { i += 1; continue }
            if tok.hasPrefix("-"), tok.count >= 2 {
                let flag = tok[tok.index(tok.startIndex, offsetBy: 1)]
                if optionsWithArg.contains(flag) {
                    let attached = String(tok.dropFirst(2))
                    var argValue: String?
                    if !attached.isEmpty {
                        argValue = attached
                    } else if i + 1 < tokens.count {
                        argValue = tokens[i + 1]
                        i += 1
                    }
                    if let v = argValue {
                        if flag == "l" { username = v }
                        else if flag == "p" { port = Int(v) }
                    }
                }
                i += 1
                continue
            }
            host = tok   // first non-option token is the destination
            break
        }

        guard var dest = host else { return nil }

        var isURI = false
        if dest.hasPrefix("ssh://") {
            dest = String(dest.dropFirst("ssh://".count))
            isURI = true
        }
        if let at = dest.lastIndex(of: "@") {
            let u = String(dest[dest.startIndex..<at])
            if !u.isEmpty { username = u }
            dest = String(dest[dest.index(after: at)...])
        }
        // host:port only in the ssh:// URI form (plain ssh uses -p); skip IPv6.
        if isURI, !dest.hasPrefix("["), let colon = dest.lastIndex(of: ":"),
           dest.index(after: colon) != dest.endIndex,
           dest[dest.index(after: colon)...].allSatisfy(\.isNumber) {
            port = Int(dest[dest.index(after: colon)...]) ?? port
            dest = String(dest[dest.startIndex..<colon])
        }
        if dest.hasPrefix("["), dest.hasSuffix("]") {
            dest = String(dest.dropFirst().dropLast())   // IPv6 literal
        }
        guard !dest.isEmpty else { return nil }
        return Target(host: dest, username: username, port: port)
    }

    /// `scp`/`sftp`/`rsync`: find the first remote operand. scp and rsync remotes
    /// look like `[user@]host:path`; sftp also accepts a bare `[user@]host`. scp
    /// and sftp carry the port in `-P`, rsync inside `-e`/`--rsh` — we only need
    /// to consume those so their values are not mistaken for the host.
    private static func parseCopy(_ tokens: [String], command: String) -> Target? {
        let shortArgOpts: Set<Character>
        let longArgOpts: Set<String>
        switch command {
        case "scp":
            shortArgOpts = ["c", "D", "F", "i", "J", "l", "o", "P", "S", "X"]
            longArgOpts = []
        case "sftp":
            shortArgOpts = ["B", "b", "c", "D", "F", "i", "J", "l", "o", "P", "R", "S", "s", "X"]
            longArgOpts = []
        default: // rsync
            shortArgOpts = ["e", "T", "M", "B", "f"]
            longArgOpts = ["--rsh", "--rsync-path", "--port", "--password-file",
                           "--address", "--sockopts", "--out-format", "--log-file",
                           "--bwlimit", "--timeout", "--contimeout", "--modify-window",
                           "--compare-dest", "--copy-dest", "--link-dest", "--chmod",
                           "--chown", "--include", "--exclude", "--include-from",
                           "--exclude-from", "--files-from", "--filter"]
        }

        // Collect positional operands, skipping options and the arguments they take.
        var positionals: [String] = []
        var i = 1
        while i < tokens.count {
            let tok = tokens[i]
            if tok == "--" {
                positionals.append(contentsOf: tokens[(i + 1)...])
                break
            }
            if tok.hasPrefix("--") {
                // `--opt=value` is self-contained; `--opt value` consumes the next.
                if !tok.contains("="), longArgOpts.contains(tok), i + 1 < tokens.count {
                    i += 2
                } else {
                    i += 1
                }
                continue
            }
            if tok.hasPrefix("-"), tok.count >= 2 {
                let flag = tok[tok.index(tok.startIndex, offsetBy: 1)]
                if shortArgOpts.contains(flag) {
                    let attached = String(tok.dropFirst(2))
                    if attached.isEmpty, i + 1 < tokens.count { i += 1 }
                }
                i += 1
                continue
            }
            positionals.append(tok)
            i += 1
        }

        let requireColon = (command != "sftp")
        for operand in positionals {
            if let target = remoteOperand(operand, requireColon: requireColon) {
                return target
            }
        }
        return nil
    }

    /// Parse one operand into a remote `Target`, or nil if it is a local path.
    /// Accepts `scheme://[user@]host[:port]/path` URIs and the `[user@]host:path`
    /// form, with `[ipv6]` literals and rsync `host::module`.
    private static func remoteOperand(_ operand: String, requireColon: Bool) -> Target? {
        var s = operand

        // URI form: scheme://[user@]host[:port]/path
        if let scheme = s.range(of: "://") {
            s = String(s[scheme.upperBound...])
            if let slash = s.firstIndex(of: "/") { s = String(s[..<slash]) }
            var user: String?
            if let at = s.lastIndex(of: "@") {
                user = String(s[..<at]); s = String(s[s.index(after: at)...])
            }
            let (host, port) = splitHostPort(s)
            guard !host.isEmpty, user?.isEmpty != true else { return nil }
            return Target(host: host, username: user, port: port)
        }

        // [user@]host:path form.
        var username: String?
        if let at = s.firstIndex(of: "@") {
            username = String(s[..<at])
            s = String(s[s.index(after: at)...])
        }

        var host = s
        var hasColon = false
        if s.hasPrefix("[") {
            guard let close = s.firstIndex(of: "]") else { return nil }   // IPv6 literal
            host = String(s[s.index(after: s.startIndex)..<close])
            let after = s.index(after: close)
            hasColon = after < s.endIndex && s[after] == ":"
        } else if let colon = s.firstIndex(of: ":") {
            host = String(s[..<colon])
            hasColon = true
        }

        if requireColon, !hasColon { return nil }   // bare local path, not a remote
        guard !host.isEmpty, username?.isEmpty != true else { return nil }
        return Target(host: host, username: username, port: nil)
    }

    /// Split a non-bracketed `host` or `host:port`, or a `[ipv6]`/`[ipv6]:port`.
    private static func splitHostPort(_ s: String) -> (host: String, port: Int?) {
        if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
            let host = String(s[s.index(after: s.startIndex)..<close])
            let after = s.index(after: close)
            if after < s.endIndex, s[after] == ":",
               let p = Int(s[s.index(after: after)...]) {
                return (host, p)
            }
            return (host, nil)
        }
        if let colon = s.lastIndex(of: ":"), s.index(after: colon) != s.endIndex,
           s[s.index(after: colon)...].allSatisfy(\.isNumber) {
            return (String(s[..<colon]), Int(s[s.index(after: colon)...]))
        }
        return (s, nil)
    }
}

class SSHBookmarkStore: ObservableObject {
    @Published var rootItems: [SidebarItem] = []

    private let fileURL: URL

    // Persistence runs off the main thread with a short debounce so the UI
    // (sheet dismiss, drag-drop reorder, rename) returns immediately. Multiple
    // edits in the same beat collapse into a single write.
    private let saveQueue = DispatchQueue(label: "com.macterminal.bookmarks.save", qos: .utility)
    private var pendingSave: DispatchWorkItem?

    /// Backward-compatible computed property: collects all bookmarks from the tree.
    var bookmarks: [SSHBookmark] {
        collectBookmarks(from: rootItems)
    }

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let appDir = appSupport.appendingPathComponent("MacTerminal")
        try? FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        fileURL = appDir.appendingPathComponent("bookmarks.json")
        load()
    }

    deinit {
        // Flush any pending write synchronously so quitting mid-edit doesn't
        // lose the user's last change.
        if let work = pendingSave {
            work.cancel()
            performSave(snapshot: rootItems)
        }
    }

    // MARK: - Persistence

    func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            // Try v2 tree format first
            if let tree = try? JSONDecoder().decode(BookmarkTreeFile.self, from: data), tree.version >= 2 {
                rootItems = tree.rootItems
            } else {
                // Migrate from v1 flat array
                let legacyBookmarks = try JSONDecoder().decode([SSHBookmark].self, from: data)
                rootItems = legacyBookmarks.map { SidebarItem.bookmarkItem($0) }
                save() // persist as v2
            }
        } catch {
            print("Failed to load bookmarks: \(error)")
        }
    }

    func save() {
        pendingSave?.cancel()
        let snapshot = rootItems
        let work = DispatchWorkItem { [weak self] in
            self?.performSave(snapshot: snapshot)
        }
        pendingSave = work
        saveQueue.asyncAfter(deadline: .now() + .milliseconds(150), execute: work)
    }

    private func performSave(snapshot: [SidebarItem]) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .prettyPrinted
            let tree = BookmarkTreeFile(version: 2, rootItems: snapshot)
            let data = try encoder.encode(tree)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            print("Failed to save bookmarks: \(error)")
        }
    }

    // MARK: - Bookmark CRUD (backward-compatible)

    func add(_ bookmark: SSHBookmark) {
        rootItems.append(SidebarItem.bookmarkItem(bookmark))
        save()
    }

    func update(_ bookmark: SSHBookmark) {
        if updateBookmarkInTree(bookmark, in: &rootItems) {
            rootItems = rootItems // trigger @Published
            save()
        }
    }

    func delete(_ bookmark: SSHBookmark) {
        if removeItem(id: bookmark.id, from: &rootItems) {
            rootItems = rootItems
            save()
        }
    }

    // MARK: - Tree Operations

    func addFolder(name: String, parentID: UUID? = nil) {
        let folder = SidebarItem.folder(name: name)
        if let parentID = parentID {
            if insertItem(folder, parentID: parentID, in: &rootItems) {
                rootItems = rootItems
            }
        } else {
            rootItems.append(folder)
        }
        save()
    }

    func renameFolder(id: UUID, newName: String) {
        if renameItem(id: id, newName: newName, in: &rootItems) {
            rootItems = rootItems
            save()
        }
    }

    func addBookmark(_ bookmark: SSHBookmark, parentID: UUID?) {
        let item = SidebarItem.bookmarkItem(bookmark)
        if let parentID = parentID {
            if insertItem(item, parentID: parentID, in: &rootItems) {
                rootItems = rootItems
            }
        } else {
            rootItems.append(item)
        }
        save()
    }

    func deleteItem(id: UUID) {
        if removeItem(id: id, from: &rootItems) {
            rootItems = rootItems
            save()
        }
    }

    func moveItem(id: UUID, toParentID: UUID?, atIndex: Int) {
        guard let item = findAndRemoveItem(id: id, from: &rootItems) else { return }
        if let parentID = toParentID {
            insertItemAtIndex(item, parentID: parentID, index: atIndex, in: &rootItems)
        } else {
            let idx = min(atIndex, rootItems.count)
            rootItems.insert(item, at: idx)
        }
        rootItems = rootItems
        save()
    }

    func canMoveUp(id: UUID) -> Bool {
        guard let loc = findLocation(of: id) else { return false }
        return loc.index > 0
    }

    func canMoveDown(id: UUID) -> Bool {
        guard let loc = findLocation(of: id) else { return false }
        let siblings: [SidebarItem]
        if let parentID = loc.parentID, let parent = findItemInTree(id: parentID, in: rootItems) {
            siblings = parent.children ?? []
        } else {
            siblings = rootItems
        }
        return loc.index < siblings.count - 1
    }

    func moveUp(id: UUID) {
        guard let loc = findLocation(of: id), loc.index > 0 else { return }
        if let parentID = loc.parentID {
            swapInChildren(parentID: parentID, index1: loc.index, index2: loc.index - 1)
        } else {
            rootItems.swapAt(loc.index, loc.index - 1)
        }
        rootItems = rootItems
        save()
    }

    func moveDown(id: UUID) {
        guard let loc = findLocation(of: id) else { return }
        let siblings: [SidebarItem]
        if let parentID = loc.parentID, let parent = findItemInTree(id: parentID, in: rootItems) {
            siblings = parent.children ?? []
        } else {
            siblings = rootItems
        }
        guard loc.index < siblings.count - 1 else { return }
        if let parentID = loc.parentID {
            swapInChildren(parentID: parentID, index1: loc.index, index2: loc.index + 1)
        } else {
            rootItems.swapAt(loc.index, loc.index + 1)
        }
        rootItems = rootItems
        save()
    }

    private func swapInChildren(parentID: UUID, index1: Int, index2: Int) {
        swapInTree(parentID: parentID, index1: index1, index2: index2, in: &rootItems)
    }

    @discardableResult
    private func swapInTree(parentID: UUID, index1: Int, index2: Int, in items: inout [SidebarItem]) -> Bool {
        for i in items.indices {
            if items[i].id == parentID, items[i].children != nil {
                items[i].children!.swapAt(index1, index2)
                return true
            }
            if items[i].children != nil {
                if swapInTree(parentID: parentID, index1: index1, index2: index2, in: &items[i].children!) {
                    return true
                }
            }
        }
        return false
    }

    /// Finds a bookmark whose host matches `host` (case-insensitive) and that has
    /// a stored password, for auto-filling a typed `ssh` command. When a username
    /// was given, an exact username match wins; otherwise a host entry with no
    /// pinned username is accepted. Returns nil rather than guess a wrong user's
    /// password.
    func matchingBookmark(host: String, username: String?) -> SSHBookmark? {
        let host = host.lowercased()
        let candidates = bookmarks.filter {
            $0.host.lowercased() == host && !$0.password.isEmpty
        }
        guard !candidates.isEmpty else { return nil }
        if let username = username, !username.isEmpty {
            return candidates.first { $0.username == username }
                ?? candidates.first { $0.username.isEmpty }
        }
        return candidates.first
    }

    func findBookmark(byID id: UUID?) -> SSHBookmark? {
        guard let id = id else { return nil }
        return findBookmarkInTree(id: id, in: rootItems)
    }

    func findItem(byID id: UUID?) -> SidebarItem? {
        guard let id = id else { return nil }
        return findItemInTree(id: id, in: rootItems)
    }

    // MARK: - Tree Query Helpers

    /// Returns (parentID, index) of an item. parentID is nil for root-level items.
    func findLocation(of itemID: UUID) -> (parentID: UUID?, index: Int)? {
        return findLocationInTree(of: itemID, in: rootItems, parentID: nil)
    }

    /// Checks if `itemID` is a descendant of `ancestorID` (cycle prevention).
    func isDescendant(_ itemID: UUID, of ancestorID: UUID) -> Bool {
        guard let ancestor = findItemInTree(id: ancestorID, in: rootItems),
              let children = ancestor.children else { return false }
        return findItemInTree(id: itemID, in: children) != nil
    }

    private func findLocationInTree(of itemID: UUID, in items: [SidebarItem], parentID: UUID?) -> (parentID: UUID?, index: Int)? {
        for (index, item) in items.enumerated() {
            if item.id == itemID {
                return (parentID, index)
            }
            if let children = item.children {
                if let found = findLocationInTree(of: itemID, in: children, parentID: item.id) {
                    return found
                }
            }
        }
        return nil
    }

    // MARK: - Recursive Helpers

    private func collectBookmarks(from items: [SidebarItem]) -> [SSHBookmark] {
        var result: [SSHBookmark] = []
        for item in items {
            if let bm = item.bookmark {
                result.append(bm)
            }
            if let children = item.children {
                result.append(contentsOf: collectBookmarks(from: children))
            }
        }
        return result
    }

    @discardableResult
    private func updateBookmarkInTree(_ bookmark: SSHBookmark, in items: inout [SidebarItem]) -> Bool {
        for i in items.indices {
            if items[i].id == bookmark.id {
                items[i].bookmark = bookmark
                items[i].name = bookmark.name
                return true
            }
            if items[i].children != nil {
                if updateBookmarkInTree(bookmark, in: &items[i].children!) {
                    return true
                }
            }
        }
        return false
    }

    @discardableResult
    private func removeItem(id: UUID, from items: inout [SidebarItem]) -> Bool {
        if let idx = items.firstIndex(where: { $0.id == id }) {
            items.remove(at: idx)
            return true
        }
        for i in items.indices {
            if items[i].children != nil {
                if removeItem(id: id, from: &items[i].children!) {
                    return true
                }
            }
        }
        return false
    }

    private func findAndRemoveItem(id: UUID, from items: inout [SidebarItem]) -> SidebarItem? {
        if let idx = items.firstIndex(where: { $0.id == id }) {
            return items.remove(at: idx)
        }
        for i in items.indices {
            if items[i].children != nil {
                if let found = findAndRemoveItem(id: id, from: &items[i].children!) {
                    return found
                }
            }
        }
        return nil
    }

    @discardableResult
    private func insertItem(_ item: SidebarItem, parentID: UUID, in items: inout [SidebarItem]) -> Bool {
        for i in items.indices {
            if items[i].id == parentID && items[i].isFolder {
                items[i].children?.append(item)
                return true
            }
            if items[i].children != nil {
                if insertItem(item, parentID: parentID, in: &items[i].children!) {
                    return true
                }
            }
        }
        return false
    }

    @discardableResult
    private func insertItemAtIndex(_ item: SidebarItem, parentID: UUID, index: Int, in items: inout [SidebarItem]) -> Bool {
        for i in items.indices {
            if items[i].id == parentID && items[i].isFolder {
                let idx = min(index, items[i].children?.count ?? 0)
                items[i].children?.insert(item, at: idx)
                return true
            }
            if items[i].children != nil {
                if insertItemAtIndex(item, parentID: parentID, index: index, in: &items[i].children!) {
                    return true
                }
            }
        }
        return false
    }

    @discardableResult
    private func renameItem(id: UUID, newName: String, in items: inout [SidebarItem]) -> Bool {
        for i in items.indices {
            if items[i].id == id {
                items[i].name = newName
                return true
            }
            if items[i].children != nil {
                if renameItem(id: id, newName: newName, in: &items[i].children!) {
                    return true
                }
            }
        }
        return false
    }

    private func findBookmarkInTree(id: UUID, in items: [SidebarItem]) -> SSHBookmark? {
        for item in items {
            if item.id == id, let bm = item.bookmark {
                return bm
            }
            if let children = item.children, let found = findBookmarkInTree(id: id, in: children) {
                return found
            }
        }
        return nil
    }

    private func findItemInTree(id: UUID, in items: [SidebarItem]) -> SidebarItem? {
        for item in items {
            if item.id == id {
                return item
            }
            if let children = item.children, let found = findItemInTree(id: id, in: children) {
                return found
            }
        }
        return nil
    }
}
