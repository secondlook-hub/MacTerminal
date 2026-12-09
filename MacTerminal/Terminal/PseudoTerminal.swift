import Foundation

class PseudoTerminal: ObservableObject {
    private var masterFD: Int32 = -1
    private var childPID: pid_t = -1
    private var readSource: DispatchSourceRead?

    /// Serial queue protecting mutable state accessed from the read handler.
    private let readQueue = DispatchQueue(label: "com.macterminal.pty.read")

    // UTF-8 remainder bytes from previous read (accessed only from readQueue)
    private var utf8Remainder = Data()

    // Coalesced output buffer. PTY reads can fire many times back-to-back
    // (e.g. during `cat largefile` or `npm install`); paying for a main-thread
    // hop, screen parse, and full needsDisplay per chunk pegs CPU. We batch
    // pending bytes on the read queue and let the main thread drain them on
    // the next runloop turn — same data, far fewer wakeups.
    private var pendingOutput = Data()
    private var flushScheduled = false

    /// When true this terminal belongs to a hidden/background tab. Its output is
    /// still parsed on the main thread (the screen is read there too, so moving
    /// the parse off-main would race), but flushes are coalesced over a longer
    /// window instead of draining on the very next runloop turn. A background
    /// SSH session spewing logs then wakes the main thread ~10×/s in larger
    /// batches rather than on every read, leaving the foreground tab responsive.
    /// Accessed only from `readQueue`; set from the main thread via `backgroundMode`.
    private var _backgroundMode = false
    var backgroundMode: Bool {
        get { readQueue.sync { _backgroundMode } }
        set { readQueue.sync { _backgroundMode = newValue } }
    }
    private static let backgroundFlushInterval: CFTimeInterval = 0.1

    /// Password to auto-send when an SSH password prompt is detected (one-shot).
    /// Set from main thread, consumed from readQueue.
    private var _pendingPassword: String?
    /// Monotonic deadline (systemUptime) after which an armed password is
    /// discarded. Without it, key-based auth (which never shows a password
    /// prompt) would leave the password armed indefinitely and it could later
    /// be sent to an unrelated prompt (e.g. a remote `sudo`).
    private var _pendingPasswordDeadline: TimeInterval = 0
    private static let pendingPasswordTTL: TimeInterval = 30
    var pendingPassword: String? {
        get { readQueue.sync { _pendingPassword } }
        set {
            readQueue.sync {
                _pendingPassword = newValue
                _pendingPasswordDeadline = (newValue == nil)
                    ? 0 : ProcessInfo.processInfo.systemUptime + Self.pendingPasswordTTL
                passwordBuffer = ""
            }
        }
    }
    /// Buffer accumulating recent output for prompt detection (accessed only from readQueue).
    private var passwordBuffer = ""

    /// Matches a password/passphrase prompt only when it sits at the END of the
    /// accumulated output (what a program prints right before blocking on input).
    /// Anchoring to the end avoids firing on an unrelated "password:" that merely
    /// scrolled by earlier (a login banner, `git log`, etc.).
    private static let passwordPromptRegex = try! NSRegularExpression(
        pattern: "(?i)(password|passphrase)[^:\\n]*:\\s*$", options: [])

    /// Shell integration directory for OSC 7 support (created once lazily)
    private static let shellIntegrationDir: String = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("MacTerminal/shell-integration/zsh")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let zshenv = """
        if [[ -n "${__MACTERMINAL_ORIG_ZDOTDIR+x}" ]]; then
            ZDOTDIR="${__MACTERMINAL_ORIG_ZDOTDIR}"
            unset __MACTERMINAL_ORIG_ZDOTDIR
        else
            unset ZDOTDIR
        fi
        [[ -f "${ZDOTDIR:-$HOME}/.zshenv" ]] && source "${ZDOTDIR:-$HOME}/.zshenv"
        __macterminal_report_cwd() { printf '\\e]7;file://%s%s\\a' "${HOST}" "${PWD}" }
        chpwd_functions+=(__macterminal_report_cwd)
        precmd_functions+=(__macterminal_report_cwd)
        """
        try? zshenv.write(to: dir.appendingPathComponent(".zshenv"), atomically: true, encoding: .utf8)
        return dir.path
    }()

    var onOutput: ((Data) -> Void)?
    var onProcessExit: (() -> Void)?

    var isRunning: Bool { childPID > 0 }

    func start(shell: String = "/bin/zsh", workingDirectory: String? = nil) {
        if isRunning { stop() }

        // Prepare shell integration files before fork
        let integrationDir = Self.shellIntegrationDir

        var master: Int32 = 0
        var ws = winsize(ws_row: 25, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)

        let pid = forkpty(&master, nil, nil, &ws)

        if pid == 0 {
            // Child process
            let dir = workingDirectory ?? NSHomeDirectory()
            chdir(dir)

            setenv("TERM", "xterm-256color", 1)
            setenv("TERM_PROGRAM", "MacTerminal", 1)
            setenv("LANG", "en_US.UTF-8", 1)
            setenv("LC_ALL", "en_US.UTF-8", 1)

            // Shell integration: redirect ZDOTDIR so zsh emits OSC 7
            if shell.hasSuffix("/zsh") || shell == "zsh" {
                let origZdotdir = getenv("ZDOTDIR")
                if origZdotdir != nil {
                    setenv("__MACTERMINAL_ORIG_ZDOTDIR", origZdotdir!, 1)
                }
                setenv("ZDOTDIR", integrationDir, 1)
            }

            var args: [UnsafeMutablePointer<CChar>?] = [
                strdup(shell),
                strdup("--login"),
                nil
            ]
            execv(shell, &args)
            _exit(1)
        } else if pid > 0 {
            // Parent process
            self.masterFD = master
            self.childPID = pid
            startReading()
        } else {
            print("forkpty failed: \(String(cString: strerror(errno)))")
        }
    }

    /// Launch an arbitrary executable in a PTY (no shell integration). Used by the
    /// SFTP browser to drive `/usr/bin/sftp`, reusing this class's read pump and
    /// password auto-answer (`pendingPassword`) while its output is routed to a
    /// parser via `onOutput` rather than a terminal screen.
    func startProcess(path: String, arguments: [String], workingDirectory: String? = nil) {
        if isRunning { stop() }

        var master: Int32 = 0
        var ws = winsize(ws_row: 25, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)

        let pid = forkpty(&master, nil, nil, &ws)

        if pid == 0 {
            // Child process
            let dir = workingDirectory ?? NSHomeDirectory()
            chdir(dir)

            setenv("TERM", "xterm-256color", 1)
            setenv("LANG", "en_US.UTF-8", 1)
            setenv("LC_ALL", "en_US.UTF-8", 1)

            var args: [UnsafeMutablePointer<CChar>?] = [strdup(path)]
            args.append(contentsOf: arguments.map { strdup($0) })
            args.append(nil)
            execv(path, &args)
            _exit(1)
        } else if pid > 0 {
            self.masterFD = master
            self.childPID = pid
            startReading()
        } else {
            print("forkpty failed: \(String(cString: strerror(errno)))")
        }
    }

    private func startReading() {
        let fd = masterFD
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: readQueue)
        source.setEventHandler { [weak self] in
            guard let self = self else { return }
            var buffer = [UInt8](repeating: 0, count: 8192)
            let n = read(fd, &buffer, buffer.count)
            if n > 0 {
                var data = Data(buffer[0..<n])

                // Prepend leftover bytes from previous read
                if !self.utf8Remainder.isEmpty {
                    data = self.utf8Remainder + data
                    self.utf8Remainder = Data()
                }

                // Split at the last complete UTF-8 boundary
                let (complete, remainder) = Self.splitUTF8(data)
                self.utf8Remainder = remainder

                // Auto-password: detect an SSH password prompt and send the stored password.
                if let password = self._pendingPassword {
                    if ProcessInfo.processInfo.systemUptime > self._pendingPasswordDeadline {
                        // Armed too long without a prompt (e.g. key-based auth
                        // succeeded). Disarm so it is never sent to a later,
                        // unrelated prompt.
                        self._pendingPassword = nil
                        self.passwordBuffer = ""
                    } else if let text = String(data: complete, encoding: .utf8) {
                        self.passwordBuffer += text
                        // Keep buffer from growing unbounded (last 256 chars is enough).
                        if self.passwordBuffer.utf8.count > 256 {
                            self.passwordBuffer = String(self.passwordBuffer.unicodeScalars.suffix(256))
                        }
                        let range = NSRange(self.passwordBuffer.startIndex..., in: self.passwordBuffer)
                        if Self.passwordPromptRegex.firstMatch(in: self.passwordBuffer, range: range) != nil {
                            let payload = password + "\r"
                            self._pendingPassword = nil
                            self.passwordBuffer = ""
                            self.writeData(Data(payload.utf8))
                        }
                    }
                }

                if !complete.isEmpty {
                    self.pendingOutput.append(complete)
                    if !self.flushScheduled {
                        self.flushScheduled = true
                        let delay = self._backgroundMode ? Self.backgroundFlushInterval : 0
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                            self?.flushPendingOutput()
                        }
                    }
                }
            } else if n == 0 || (n < 0 && errno != EINTR) {
                // EOF or error — shell exited.
                // Stop on main thread to cancel readSource and prevent re-firing.
                DispatchQueue.main.async {
                    guard self.isRunning else { return }
                    self.stop()
                    self.onProcessExit?()
                }
            }
        }
        source.setCancelHandler { [weak self] in
            guard let self = self else { return }
            if self.masterFD >= 0 {
                close(self.masterFD)
                self.masterFD = -1
            }
        }
        source.resume()
        self.readSource = source
    }

    /// Drain the coalesced buffer on the main thread and hand it to the screen.
    private func flushPendingOutput() {
        let chunk: Data = readQueue.sync {
            let d = pendingOutput
            pendingOutput = Data()
            flushScheduled = false
            return d
        }
        guard !chunk.isEmpty else { return }
        onOutput?(chunk)
    }

    /// Force an immediate drain of any buffered output on the main thread. Used
    /// when a background tab is revealed so it reflects the latest output without
    /// waiting out the background flush interval.
    func flushNow() {
        if Thread.isMainThread {
            flushPendingOutput()
        } else {
            DispatchQueue.main.async { [weak self] in self?.flushPendingOutput() }
        }
    }

    /// Splits data at the last complete UTF-8 character boundary.
    /// Returns (complete bytes, incomplete trailing bytes).
    private static func splitUTF8(_ data: Data) -> (complete: Data, remainder: Data) {
        if data.isEmpty { return (data, Data()) }

        let bytes = [UInt8](data)
        var i = bytes.count - 1
        let limit = max(0, bytes.count - 4)

        while i >= limit {
            let b = bytes[i]
            if b & 0x80 == 0 {
                // ASCII byte — everything is complete
                return (data, Data())
            } else if b & 0xC0 != 0x80 {
                // Leading byte found — check if sequence is complete
                let expectedLen: Int
                if b & 0xF8 == 0xF0 { expectedLen = 4 }
                else if b & 0xF0 == 0xE0 { expectedLen = 3 }
                else if b & 0xE0 == 0xC0 { expectedLen = 2 }
                else { return (data, Data()) } // Invalid, pass through

                let actualLen = bytes.count - i
                if actualLen < expectedLen {
                    // Incomplete UTF-8 sequence at end
                    return (Data(bytes[0..<i]), Data(bytes[i...]))
                } else {
                    // Sequence is complete
                    return (data, Data())
                }
            }
            i -= 1
        }

        return (data, Data())
    }

    func write(_ string: String) {
        guard let data = string.data(using: .utf8) else { return }
        writeData(data)
    }

    func writeData(_ data: Data) {
        guard masterFD >= 0 else { return }
        data.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            var written = 0
            while written < data.count {
                let n = Darwin.write(masterFD, base + written, data.count - written)
                if n <= 0 { break }
                written += n
            }
        }
    }

    func resize(cols: UInt16, rows: UInt16) {
        guard masterFD >= 0 else { return }
        var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        ioctl(masterFD, TIOCSWINSZ, &ws)
    }

    func stop() {
        let source = readSource
        readSource = nil
        readQueue.sync {
            utf8Remainder = Data()
            passwordBuffer = ""
            _pendingPassword = nil
            _pendingPasswordDeadline = 0
            pendingOutput = Data()
            flushScheduled = false
        }

        let pid = childPID
        let fd = masterFD
        childPID = -1
        masterFD = -1

        source?.cancel()

        // Close master FD to send EOF to slave side
        if fd >= 0 {
            close(fd)
        }

        if pid > 0 {
            // Kill entire process group (shell + all child processes)
            kill(-pid, SIGHUP)
            kill(-pid, SIGTERM)

            // Reap zombie process on background queue
            DispatchQueue.global(qos: .utility).async {
                var status: Int32 = 0
                let result = waitpid(pid, &status, WNOHANG)
                if result == 0 {
                    usleep(100_000) // 100ms grace period
                    kill(-pid, SIGKILL)
                    waitpid(pid, &status, 0)
                }
            }
        }
    }

    deinit {
        stop()
    }
}
