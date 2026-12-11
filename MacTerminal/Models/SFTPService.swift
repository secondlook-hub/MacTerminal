import Foundation

enum SFTPError: LocalizedError {
    case notConnected
    case timeout(command: String)
    case processExited
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .notConnected: return "Not connected"
        case .timeout(let c): return "Timed out waiting for: \(c)"
        case .processExited: return "SFTP session ended"
        case .commandFailed(let m): return m
        }
    }
}

/// Drives a dedicated `/usr/bin/sftp` process over a PTY. Reuses PseudoTerminal's
/// read pump and password auto-answer, then serializes interactive commands and
/// slices responses on the `sftp> ` prompt. One instance per remote host tab.
///
/// Everything runs on the main actor: PseudoTerminal delivers `onOutput` on the
/// main thread, so keeping this class main-actor-bound removes any data races on
/// the response buffer and the command gate without extra locking.
@MainActor
final class SFTPService {
    private let bookmark: SSHBookmark
    private let pty = PseudoTerminal()

    private static let prompt = "sftp> "
    private static let connectTimeout: TimeInterval = 30
    private static let commandTimeout: TimeInterval = 20

    private(set) var isConnected = false
    private(set) var homePath = "/"

    // Response accumulation for the in-flight command.
    private var responseBuffer = ""
    private var pending: (id: Int, cont: CheckedContinuation<String, Error>)?
    private var tokenCounter = 0

    // Serial command gate: sftp accepts one command at a time.
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(bookmark: SSHBookmark) {
        self.bookmark = bookmark
    }

    // MARK: - Lifecycle

    func connect() async throws {
        guard !isConnected else { return }

        if !bookmark.password.isEmpty {
            pty.pendingPassword = bookmark.password
        }
        pty.onOutput = { [weak self] data in
            // PseudoTerminal calls this on the main thread.
            MainActor.assumeIsolated { self?.ingest(data) }
        }
        pty.onProcessExit = { [weak self] in
            MainActor.assumeIsolated { self?.handleExit() }
        }

        var args = ["-o", "StrictHostKeyChecking=accept-new"]
        if bookmark.port != 22 {
            args += ["-P", String(bookmark.port)]
        }
        args.append("\(bookmark.username)@\(bookmark.host)")

        // Wait for the very first prompt (past auth banners / password prompt).
        _ = try await awaitResponse(label: "connect", timeout: Self.connectTimeout) {
            self.pty.startProcess(path: "/usr/bin/sftp", arguments: args)
        }
        isConnected = true

        // Resolve the remote home directory as the initial root.
        if let pwd = try? await run("pwd") {
            homePath = Self.parsePwd(pwd) ?? "/"
        }
    }

    func disconnect() {
        isConnected = false
        if let p = pending { pending = nil; p.cont.resume(throwing: SFTPError.processExited) }
        let pendingWaiters = waiters
        waiters = []
        busy = false
        for w in pendingWaiters { w.resume() }
        pty.write("bye\n")
        pty.stop()
    }

    // MARK: - Operations

    func list(_ path: String) async throws -> [RemoteFile] {
        let out = try await run("ls -la \(Self.quote(path))")
        return Self.parseListing(out, parent: path)
    }

    func download(remote: String, to local: URL, recursive: Bool = false) async throws {
        let flag = recursive ? "-r " : ""
        let out = try await run("get \(flag)\(Self.quote(remote)) \(Self.quote(local.path))")
        try Self.checkForError(out)
    }

    func upload(local: URL, to remote: String, recursive: Bool = false) async throws {
        let flag = recursive ? "-r " : ""
        let out = try await run("put \(flag)\(Self.quote(local.path)) \(Self.quote(remote))")
        try Self.checkForError(out)
    }

    func remove(_ file: RemoteFile) async throws {
        // rmdir only removes empty directories; that is intentionally the safe default.
        let verb = file.isDirectory ? "rmdir" : "rm"
        let out = try await run("\(verb) \(Self.quote(file.path))")
        try Self.checkForError(out)
    }

    func makeDirectory(_ path: String) async throws {
        let out = try await run("mkdir \(Self.quote(path))")
        try Self.checkForError(out)
    }

    func rename(_ from: String, to: String) async throws {
        let out = try await run("rename \(Self.quote(from)) \(Self.quote(to))")
        try Self.checkForError(out)
    }

    // MARK: - Command plumbing

    private func run(_ command: String) async throws -> String {
        guard isConnected else { throw SFTPError.notConnected }
        await lock()
        defer { unlock() }
        return try await awaitResponse(label: command, timeout: Self.commandTimeout) {
            self.pty.write(command + "\n")
        }
    }

    /// Registers a continuation that resolves when the next `sftp> ` prompt is seen,
    /// runs `send` to trigger output, and fails after `timeout`.
    private func awaitResponse(label: String,
                               timeout: TimeInterval,
                               send: @escaping () -> Void) async throws -> String {
        tokenCounter += 1
        let token = tokenCounter
        responseBuffer = ""
        return try await withCheckedThrowingContinuation { cont in
            pending = (token, cont)
            send()
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, let p = self.pending, p.id == token else { return }
                self.pending = nil
                p.cont.resume(throwing: SFTPError.timeout(command: label))
            }
        }
    }

    private func ingest(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8) else { return }
        responseBuffer += text
        guard responseBuffer.hasSuffix(Self.prompt), let p = pending else { return }
        pending = nil
        var body = String(responseBuffer.dropLast(Self.prompt.count))
        responseBuffer = ""
        body = Self.stripEchoedCommand(body)
        p.cont.resume(returning: body)
    }

    private func handleExit() {
        isConnected = false
        if let p = pending { pending = nil; p.cont.resume(throwing: SFTPError.processExited) }
    }

    private func lock() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func unlock() {
        if waiters.isEmpty { busy = false }
        else { waiters.removeFirst().resume() }
    }

    // MARK: - Parsing

    /// Split text into lines on LF, CR, or CRLF. This works at the Unicode-scalar
    /// level on purpose: Swift treats a CRLF pair as a SINGLE `Character`, so a
    /// Character-based `split`/`firstIndex` on `"\n"`/`"\r"` never fires on the
    /// CRLF line endings a PTY emits — which silently collapses every sftp reply
    /// into one unparseable blob.
    private static func splitLines(_ text: String) -> [String] {
        text.unicodeScalars
            .split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map { String(String.UnicodeScalarView($0)) }
    }

    /// The PTY echoes the command we typed back as the first line; drop it.
    private static func stripEchoedCommand(_ body: String) -> String {
        let scalars = Array(body.unicodeScalars)
        guard let nl = scalars.firstIndex(where: { $0 == "\n" || $0 == "\r" }) else { return body }
        // A CRLF pair is two scalars; skip the LF after a CR so we drop one line.
        var start = scalars.index(after: nl)
        if scalars[nl] == "\r", start < scalars.count, scalars[start] == "\n" {
            start = scalars.index(after: start)
        }
        return String(String.UnicodeScalarView(scalars[start...]))
    }

    private static func parsePwd(_ out: String) -> String? {
        // `pwd` prints e.g. "Remote working directory: /home/user"
        for line in splitLines(out) {
            if let range = line.range(of: "directory: ") {
                return String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    /// Parse `ls -l`-style long listing into RemoteFile entries.
    static func parseListing(_ out: String, parent: String) -> [RemoteFile] {
        var files: [RemoteFile] = []
        for line in splitLines(out) {
            if line.isEmpty || line.hasPrefix("total ") { continue }
            let first = line.first!
            // Long-format rows begin with the type char of the permission bits.
            guard "-dlbcps".contains(first) else { continue }

            // Split into 8 leading fields + the name remainder (preserves spaces).
            let parts = line.split(maxSplits: 8, omittingEmptySubsequences: true,
                                   whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 9 else { continue }

            let perms = String(parts[0])
            let owner = String(parts[2])
            let group = String(parts[3])
            let size = Int64(parts[4]) ?? 0
            // Fields 5-7 are the date: "Dec  9 12:34" or "Nov 10  2024".
            let modified = "\(parts[5]) \(parts[6]) \(parts[7])"
            var name = String(parts[8])

            let isSymlink = first == "l"
            if isSymlink, let arrow = name.range(of: " -> ") {
                name = String(name[..<arrow.lowerBound])
            }
            // Some servers (notably OpenSSH sftp, when `ls` is given a path
            // argument) print the full path in the name column, e.g.
            // "/home/ig/tomcat9". Reduce to the basename so joining with `parent`
            // does not produce a doubled path like "/home/ig//home/ig/tomcat9".
            if name.hasSuffix("/") { name.removeLast() }
            if let slash = name.lastIndex(of: "/") {
                name = String(name[name.index(after: slash)...])
            }
            if name == "." || name == ".." || name.isEmpty { continue }

            let isDir = first == "d"
            let path = joinPath(parent, name)
            files.append(RemoteFile(name: name, path: path, isDirectory: isDir,
                                    isSymlink: isSymlink, size: size, permissions: perms,
                                    owner: owner, group: group, modified: modified))
        }
        return files.sorted(by: <)
    }

    private static func checkForError(_ out: String) throws {
        // sftp reports failures on stderr as lines like "Couldn't ...", "not found".
        for rawLine in splitLines(out) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Couldn't") || line.hasPrefix("remote ") && line.contains("No such")
                || line.contains("Permission denied") || line.hasPrefix("Cannot ") {
                throw SFTPError.commandFailed(line)
            }
        }
    }

    static func joinPath(_ dir: String, _ name: String) -> String {
        if dir == "/" { return "/" + name }
        return dir.hasSuffix("/") ? dir + name : dir + "/" + name
    }

    static func parentPath(_ path: String) -> String {
        guard path != "/" else { return "/" }
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard let slash = trimmed.lastIndex(of: "/") else { return "/" }
        return slash == trimmed.startIndex ? "/" : String(trimmed[..<slash])
    }

    /// Quote a path for sftp's own command parser (double-quotes, backslash-escaped).
    static func quote(_ path: String) -> String {
        let escaped = path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
