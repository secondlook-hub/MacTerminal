import AppKit

class TerminalScreen {
    struct Cell {
        var char: Character = " "
        var fg: NSColor = defaultFG
        var bg: NSColor = .clear
        var bold = false
        var dim = false
        var italic = false
        var underline = false
        var strikethrough = false
        var invisible = false
        var wide = false        // First cell of a wide character
        var widePadding = false // Second cell (placeholder) of a wide character
    }

    var rows: Int
    var cols: Int
    var grid: [[Cell]]
    var scrollback: [[Cell]] = []
    var scrollbackTimestamps: [Date] = []
    var gridTimestamps: [Date] = []
    var scrollbackWrapped: [Bool] = []
    var gridWrapped: [Bool] = []
    /// Parallel to grid/scrollback: `true` means the row ended with an explicit
    /// line break (LF / IND), so the row below it starts a NEW logical line.
    /// `gridWrapped` only catches *autowrapped* continuations; some programs draw
    /// a full-width row and move the cursor down explicitly (no autowrap), which
    /// leaves no wrap flag. For copy, a row that is full AND not hard-broken is
    /// treated as continued — so a visually-wrapped line copies as one line even
    /// when it wasn't produced by autowrap. A full row that *was* hard-broken
    /// (e.g. output exactly the terminal width followed by a newline) stays a
    /// separate line.
    var scrollbackLineHardBreak: [Bool] = []
    var gridLineHardBreak: [Bool] = []
    /// Parallel to grid/scrollback: `true` means something was actually written
    /// into the row's last column, i.e. the row reached the full terminal width.
    /// This cannot be recovered by inspecting cells afterwards — a written space
    /// is indistinguishable from an untouched cell, and `trimmedRow` strips
    /// trailing blanks outright before a row enters scrollback. Recording it at
    /// write time is what lets a full-width row that happens to END IN A SPACE
    /// still count as "full", so the line below it copies as a continuation
    /// instead of breaking into a second line.
    var scrollbackRowFull: [Bool] = []
    var gridRowFull: [Bool] = []
    static let maxScrollback = 5000
    /// Once scrollback is full, every new line would otherwise `removeFirst(1)` on
    /// all parallel arrays — each an O(maxScrollback) element shift, paid on every
    /// single line of output. That is the slowdown that only shows up after long
    /// use (when scrollback has filled). Instead we let it grow by this slack and
    /// then drop a whole batch at once, so the O(n) shift is amortized to ~O(1)
    /// per line (one trim per `trimChunk` lines). Retained history stays between
    /// `maxScrollback` and `maxScrollback + trimChunk` rows.
    static let trimChunk = 1024

    /// Running count of logical lines (non-wrapped rows) currently in `scrollback`.
    /// Maintained incrementally so the status bar doesn't rescan the whole
    /// scrollback (up to `maxScrollback` rows) on every single screen refresh —
    /// the dominant cause of progressive slowdown in long, output-heavy sessions.
    private(set) var scrollbackLogicalLines = 0

    /// Per-row prefix sum of logical (non-wrapped) lines, counting from session
    /// start (evicted rows included). `scrollbackLogicalAbs[i]` is the cumulative
    /// non-wrapped count up to and including `scrollback[i]`. Together with
    /// `evictedLogicalAbs` this answers "how many logical lines precede scrollback
    /// row N" in O(1), so the draw loop no longer rescans the whole scrollback
    /// (up to `maxScrollback` rows) every frame when line numbers / timestamps are
    /// shown — the dominant per-frame cost in long sessions with those gutters on.
    private var scrollbackLogicalAbs: [Int] = []
    /// Cumulative non-wrapped count of rows already evicted from the front of
    /// `scrollback`. Subtracted from `scrollbackLogicalAbs` to get counts relative
    /// to the current (post-eviction) scrollback.
    private var evictedLogicalAbs = 0

    /// Number of logical (non-wrapped) lines in `scrollback[0..<idx]`, in O(1).
    func logicalLineCount(beforeScrollbackIndex idx: Int) -> Int {
        guard idx > 0 else { return 0 }
        let i = min(idx, scrollbackLogicalAbs.count) - 1
        guard i >= 0 else { return 0 }
        return scrollbackLogicalAbs[i] - evictedLogicalAbs
    }

    var cursorRow = 0
    var cursorCol = 0
    var savedCursorRow = 0
    var savedCursorCol = 0

    var scrollTop = 0
    var scrollBottom: Int

    // Current text style
    var currentFG: NSColor = defaultFG
    var currentBG: NSColor = .clear
    var currentBold = false
    var currentDim = false
    var currentItalic = false
    var currentUnderline = false
    var currentStrikethrough = false
    var currentInvisible = false

    // Modes
    var applicationCursorKeys = false
    var showCursor = true
    var autoWrap = true
    var bracketedPasteMode = false
    var insertMode = false

    // Mouse reporting (xterm). Set by DECSET 1000/1002/1003 (what to report) and
    // 1006 (SGR encoding). Full-screen TUIs such as codex / opencode turn this on
    // and rely on wheel/click events to scroll and drive their own UI — including
    // the scrollbar they draw on the right edge. Without forwarding these events
    // the app never scrolls, so that scrollbar never appears (it does in Terminal
    // .app, which forwards mouse events). The view reads these to decide whether a
    // mouse event goes to the app instead of native selection.
    enum MouseTracking { case off, normal, buttonEvent, anyEvent }
    var mouseTracking: MouseTracking = .off
    var mouseSGR = false
    var mouseReportingEnabled: Bool { mouseTracking != .off }

    // Alternate screen buffer
    /// True while a full-screen app (vim, htop, codex, opencode…) holds the
    /// alternate screen. The view suppresses the scrollback-only timestamp /
    /// line-number gutters here: those would paint over the app's own rightmost
    /// columns — including the scrollbar it draws there.
    var isAltScreen: Bool { savedMainGrid != nil }
    private var savedMainGrid: [[Cell]]?
    private var savedMainScrollback: [[Cell]]?
    private var savedMainGridTimestamps: [Date]?
    private var savedMainScrollbackTimestamps: [Date]?
    private var savedMainGridWrapped: [Bool]?
    private var savedMainScrollbackWrapped: [Bool]?
    private var savedMainGridRowFull: [Bool]?
    private var savedMainScrollbackRowFull: [Bool]?
    private var savedMainGridLineHardBreak: [Bool]?
    private var savedMainScrollbackLineHardBreak: [Bool]?
    private var savedMainScrollbackLogical = 0
    private var savedMainScrollbackLogicalAbs: [Int]?
    private var savedMainEvictedLogicalAbs = 0
    private var savedMainCursorRow = 0
    private var savedMainCursorCol = 0

    // Parser
    enum ParserState { case normal, escape, csi, osc, charset, stringSequence }
    var parserState: ParserState = .normal
    var csiParams = ""
    var csiIntermediate = ""
    var oscString = ""
    private var lastPrintedChar: UnicodeScalar = " "

    var onChange: (() -> Void)?
    var onBell: (() -> Void)?
    var onTitleChange: ((String) -> Void)?
    var onCommandEntered: ((String) -> Void)?
    var onResponse: ((String) -> Void)?
    // Prompt themes (p10k, starship, …) re-emit the same OSC title/cwd on every
    // zle redraw — i.e. on every keystroke. Forwarding an unchanged value fires
    // an @Published mutation that re-lays-out the entire SwiftUI window
    // (NavigationSplitView), which is the dominant per-keystroke input latency.
    // Only report when the value actually changes.
    private var lastReportedTitle: String?
    var currentDirectory: String?
    var onDirectoryChange: ((String) -> Void)?
    var inputBuffer = ""
    var recordingHandle: FileHandle?
    private var recordingLineBuffer = ""
    private var recordingPendingCR = false

    private func recordText(_ text: String) {
        // Only maintain the line buffer while a recording is actually active.
        // This runs once per printed scalar; doing it unconditionally pegged a
        // core on full-screen TUIs (htop/btop/vim), which redraw via cursor
        // addressing and emit no LF, so the buffer never flushed and kept growing.
        guard recordingHandle != nil else { return }
        if recordingPendingCR {
            recordingLineBuffer = ""
            recordingPendingCR = false
        }
        recordingLineBuffer += text
        // Guard against unbounded growth when the shell emits a very long line
        // without a newline (e.g. progress bars, hex dumps without LF).
        // `String.count`/`.suffix` walk grapheme clusters (O(n)); per scalar that
        // is O(n²) on a long no-LF line. `utf8.count` is O(1); trim with
        // hysteresis over the cheaper scalar view so the hot path stays O(1)
        // amortized.
        if recordingLineBuffer.utf8.count > 32768 {
            recordingLineBuffer = String(recordingLineBuffer.unicodeScalars.suffix(16384))
        }
    }

    private func recordFlushLine() {
        guard let handle = recordingHandle else { return }
        recordingPendingCR = false
        let line = recordingLineBuffer.replacingOccurrences(
            of: "\\s+$", with: "", options: .regularExpression
        )
        recordingLineBuffer = ""
        guard !line.isEmpty else { return }
        if let data = (line + "\n").data(using: .utf8) {
            handle.write(data)
        }
    }

    // MARK: - Colors

    static let defaultFG = NSColor(red: 0.9, green: 0.9, blue: 0.9, alpha: 1)

    static let ansiColors: [NSColor] = [
        NSColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1),
        NSColor(red: 0.8, green: 0.2, blue: 0.2, alpha: 1),
        NSColor(red: 0.2, green: 0.8, blue: 0.2, alpha: 1),
        NSColor(red: 0.8, green: 0.8, blue: 0.2, alpha: 1),
        NSColor(red: 0.3, green: 0.5, blue: 0.9, alpha: 1),
        NSColor(red: 0.8, green: 0.3, blue: 0.8, alpha: 1),
        NSColor(red: 0.3, green: 0.8, blue: 0.8, alpha: 1),
        NSColor(red: 0.8, green: 0.8, blue: 0.8, alpha: 1),
    ]

    static let brightColors: [NSColor] = [
        NSColor(red: 0.4, green: 0.4, blue: 0.4, alpha: 1),
        NSColor(red: 1.0, green: 0.3, blue: 0.3, alpha: 1),
        NSColor(red: 0.3, green: 1.0, blue: 0.3, alpha: 1),
        NSColor(red: 1.0, green: 1.0, blue: 0.3, alpha: 1),
        NSColor(red: 0.4, green: 0.6, blue: 1.0, alpha: 1),
        NSColor(red: 1.0, green: 0.4, blue: 1.0, alpha: 1),
        NSColor(red: 0.4, green: 1.0, blue: 1.0, alpha: 1),
        NSColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1),
    ]

    /// Cache for 24-bit (truecolor) ANSI sequences. Each Cell stores fg/bg as
    /// strong NSColor references; without dedup, every styled glyph in scrollback
    /// can pin a unique NSColor instance. NSCache evicts under memory pressure.
    private static let rgbCache: NSCache<NSNumber, NSColor> = {
        let c = NSCache<NSNumber, NSColor>()
        c.countLimit = 4096
        return c
    }()

    static func rgbColor(_ r: Int, _ g: Int, _ b: Int) -> NSColor {
        let r8 = max(0, min(255, r))
        let g8 = max(0, min(255, g))
        let b8 = max(0, min(255, b))
        let key = NSNumber(value: (r8 << 16) | (g8 << 8) | b8)
        if let cached = rgbCache.object(forKey: key) { return cached }
        let color = NSColor(
            red: CGFloat(r8) / 255,
            green: CGFloat(g8) / 255,
            blue: CGFloat(b8) / 255,
            alpha: 1
        )
        rgbCache.setObject(color, forKey: key)
        return color
    }

    // MARK: - Init

    init(rows: Int = 25, cols: Int = 80) {
        self.rows = rows
        self.cols = cols
        self.scrollBottom = rows - 1
        self.grid = Self.emptyGrid(rows: rows, cols: cols)
        self.gridTimestamps = Array(repeating: Date(), count: rows)
        self.gridWrapped = Array(repeating: false, count: rows)
        self.gridRowFull = Array(repeating: false, count: rows)
        self.gridLineHardBreak = Array(repeating: false, count: rows)
    }

    static func emptyGrid(rows: Int, cols: Int) -> [[Cell]] {
        Array(repeating: Array(repeating: Cell(), count: cols), count: rows)
    }

    /// Reshape a grid to exactly `rows` x `cols`, keeping the top-left content.
    /// Works from the buffer's *actual* counts rather than the screen's declared
    /// geometry, so it can also repair a buffer that already drifted out of sync.
    static func fitGrid(_ g: [[Cell]], rows: Int, cols: Int) -> [[Cell]] {
        var out = g
        if out.count > rows {
            out.removeLast(out.count - rows)
        } else if out.count < rows {
            out.append(contentsOf: Self.emptyGrid(rows: rows - out.count, cols: cols))
        }
        for r in 0..<rows where out[r].count != cols {
            if out[r].count > cols {
                out[r].removeLast(out[r].count - cols)
            } else {
                out[r].append(contentsOf: Array(repeating: Cell(), count: cols - out[r].count))
            }
        }
        return out
    }

    /// Reshape a per-row parallel array (timestamps / wrap flags) to `count`.
    static func fitRows<T>(_ a: [T], count: Int, fill: @autoclosure () -> T) -> [T] {
        var out = a
        if out.count > count {
            out.removeLast(out.count - count)
        } else if out.count < count {
            out.append(contentsOf: (0..<(count - out.count)).map { _ in fill() })
        }
        return out
    }

    /// Repair `grid` and its parallel arrays if they ever disagree with the
    /// declared `rows`/`cols`. Every `grid[cursorRow][cursorCol]` write below
    /// is guarded only by `rows`/`cols`, so any drift turns an ordinary write
    /// into an out-of-range trap that kills the whole app. Two integer compares
    /// on the fast path; a real reshape only in the (buggy) drift case.
    private func ensureGridGeometry() {
        guard grid.count != rows || (grid.first?.count ?? cols) != cols
            || gridTimestamps.count != rows || gridWrapped.count != rows
            || gridRowFull.count != rows
            || gridLineHardBreak.count != rows else { return }
        grid = Self.fitGrid(grid, rows: rows, cols: cols)
        gridTimestamps = Self.fitRows(gridTimestamps, count: rows, fill: Date())
        gridWrapped = Self.fitRows(gridWrapped, count: rows, fill: false)
        gridRowFull = Self.fitRows(gridRowFull, count: rows, fill: false)
        gridLineHardBreak = Self.fitRows(gridLineHardBreak, count: rows, fill: false)
        cursorRow = min(max(cursorRow, 0), max(rows - 1, 0))
        cursorCol = min(max(cursorCol, 0), max(cols - 1, 0))
        scrollTop = min(max(scrollTop, 0), max(rows - 1, 0))
        scrollBottom = min(max(scrollBottom, scrollTop), max(rows - 1, 0))
    }

    /// Drop trailing cells that render and copy as nothing (blank space, no
    /// background, no decorations) before a row is stored in scrollback. The grid
    /// keeps full `cols`-width rows, but scrollback (up to `maxScrollback` rows) is
    /// the accumulator — in no-wrap mode each row is `cols` (e.g. 1000) cells wide
    /// yet usually holds far less, so this makes scrollback memory proportional to
    /// actual content. All scrollback readers are bounds-checked against `count`.
    static func trimmedRow(_ row: [Cell]) -> [Cell] {
        var end = row.count
        while end > 0 {
            let c = row[end - 1]
            if c.char == " " && c.bg == .clear
                && !c.underline && !c.strikethrough
                && !c.wide && !c.widePadding {
                end -= 1
            } else {
                break
            }
        }
        return end == row.count ? row : Array(row.prefix(end))
    }

    // MARK: - Process Data

    func process(_ data: Data) {
        guard let str = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii) else { return }
        // NFC 정규화: macOS 파일시스템의 NFD 한글(ㄱ+ㅏ)을 조합형(가)으로 변환
        let normalized = str.precomposedStringWithCanonicalMapping
        for scalar in normalized.unicodeScalars {
            processScalar(scalar)
        }
        onChange?()
    }

    func processScalar(_ scalar: UnicodeScalar) {
        switch parserState {
        case .normal:          processNormal(scalar)
        case .escape:          processEscape(scalar)
        case .csi:             processCSI(scalar)
        case .osc:             processOSC(scalar)
        case .charset:         parserState = .normal
        case .stringSequence:  processStringSequence(scalar)
        }
    }

    private func processNormal(_ s: UnicodeScalar) {
        switch s.value {
        case 0x07: onBell?()
        case 0x08: if cursorCol > 0 { cursorCol -= 1 }
        case 0x09: cursorCol = min((cursorCol / 8 + 1) * 8, cols - 1)
        case 0x0A, 0x0B, 0x0C:
            recordFlushLine()
            // Explicit line break: the row we're leaving ends a logical line.
            if cursorRow >= 0 && cursorRow < gridLineHardBreak.count {
                gridLineHardBreak[cursorRow] = true
            }
            lineFeed()
        case 0x0D:
            recordingPendingCR = true
            cursorCol = 0
        case 0x1B: parserState = .escape
        case 0x00...0x1F: break
        default:
            recordText(String(s))
            putChar(s)
        }
    }

    private func processEscape(_ s: UnicodeScalar) {
        switch s {
        case "[":  parserState = .csi; csiParams = ""; csiIntermediate = ""
        case "]":  parserState = .osc; oscString = ""
        case "(", ")", "*", "+": parserState = .charset
        case "7":  savedCursorRow = cursorRow; savedCursorCol = cursorCol; parserState = .normal
        case "8":  cursorRow = savedCursorRow; cursorCol = savedCursorCol; parserState = .normal
        case "D":
            // IND (index) — line feed; the row left ends a logical line.
            if cursorRow >= 0 && cursorRow < gridLineHardBreak.count {
                gridLineHardBreak[cursorRow] = true
            }
            lineFeed(); parserState = .normal
        case "M":  reverseLineFeed(); parserState = .normal
        case "c":  reset(); parserState = .normal
        case "P", "_", "^", "X":
            // DCS, APC, PM, SOS — consume until ST
            parserState = .stringSequence
        case "\\":
            // ST (String Terminator) — just return to normal
            parserState = .normal
        default:   parserState = .normal
        }
    }

    private func processCSI(_ s: UnicodeScalar) {
        let v = s.value
        if v >= 0x30 && v <= 0x3F {
            // Parameter bytes: 0-9 ; < = > ?
            csiParams.append(Character(s))
        } else if v >= 0x20 && v <= 0x2F {
            // Intermediate bytes: space ! " # $ % & ' ( ) * + , - . /
            csiIntermediate.append(Character(s))
        } else if v >= 0x40 && v <= 0x7E {
            // Final byte
            handleCSI(params: csiParams, intermediate: csiIntermediate, cmd: Character(s))
            parserState = .normal
        } else {
            parserState = .normal
        }
    }

    private func processOSC(_ s: UnicodeScalar) {
        if s.value == 0x07 {
            handleOSC(oscString); parserState = .normal
        } else if s.value == 0x1B {
            handleOSC(oscString); parserState = .escape
        } else {
            oscString.append(Character(s))
        }
    }

    private func processStringSequence(_ s: UnicodeScalar) {
        if s.value == 0x1B {
            // ESC might start ST (\e\\) or another sequence
            parserState = .escape
        } else if s.value == 0x07 {
            // BEL also terminates string sequences
            parserState = .normal
        }
        // else: consume and discard
    }

    // MARK: - Character Output

    private func putChar(_ s: UnicodeScalar) {
        ensureGridGeometry()
        let w = Self.isWideChar(s.value)

        // Wide char needs 2 cells — if at last column, wrap first
        if w && cursorCol == cols - 1 {
            // Fill current cell with space and wrap. This write precedes the
            // bounds guard below, so it needs its own check.
            if cursorRow >= 0, cursorRow < grid.count, cursorCol < grid[cursorRow].count {
                grid[cursorRow][cursorCol] = Cell()
            }
            if autoWrap { cursorCol = 0; lineFeed(); markWrapped() }
            else { return }
        }

        if cursorCol >= cols {
            if autoWrap { cursorCol = 0; lineFeed(); markWrapped() }
            else { cursorCol = cols - 1 }
        }
        guard cursorRow >= 0, cursorRow < rows, cursorRow < grid.count,
              cursorCol >= 0, cursorCol < cols, cursorCol < grid[cursorRow].count else { return }
        gridTimestamps[cursorRow] = Date()
        // Writing into this row (re)builds it; its line-end status is decided
        // when the cursor later leaves it via a line break (or not).
        if cursorRow < gridLineHardBreak.count { gridLineHardBreak[cursorRow] = false }

        // If overwriting a wide char's padding cell, clear the first cell too
        if grid[cursorRow][cursorCol].widePadding && cursorCol > 0 {
            grid[cursorRow][cursorCol - 1] = Cell()
        }
        // If overwriting a wide char's first cell, clear the padding cell too
        if grid[cursorRow][cursorCol].wide && cursorCol + 1 < grid[cursorRow].count {
            grid[cursorRow][cursorCol + 1] = Cell()
        }

        if insertMode {
            let insertCount = w ? 2 : 1
            grid[cursorRow].insert(contentsOf: Array(repeating: Cell(), count: insertCount), at: cursorCol)
            grid[cursorRow] = Array(grid[cursorRow].prefix(cols))
        }

        grid[cursorRow][cursorCol] = Cell(
            char: Character(s), fg: currentFG, bg: currentBG,
            bold: currentBold, dim: currentDim, italic: currentItalic,
            underline: currentUnderline, strikethrough: currentStrikethrough,
            invisible: currentInvisible, wide: w
        )
        lastPrintedChar = s
        cursorCol += 1

        if w && cursorCol < cols && cursorCol < grid[cursorRow].count {
            // Place padding cell for second half of wide character
            grid[cursorRow][cursorCol] = Cell(
                fg: currentFG, bg: currentBG, widePadding: true
            )
            cursorCol += 1
        }

        // The write just reached the last column, so this row spans the full
        // terminal width. Recorded now because it is unrecoverable later: a
        // written space looks exactly like an untouched cell, and `trimmedRow`
        // deletes trailing blanks before the row reaches scrollback.
        if cursorCol >= cols, cursorRow < gridRowFull.count { gridRowFull[cursorRow] = true }
    }

    /// Flag the row the cursor is now on as an autowrapped continuation.
    private func markWrapped() {
        if cursorRow >= 0 && cursorRow < gridWrapped.count { gridWrapped[cursorRow] = true }
    }

    // MARK: - Wide Character Detection

    static func isWideChar(_ v: UInt32) -> Bool {
        if v >= 0x1100 && v <= 0x115F { return true }   // Hangul Jamo
        if v >= 0x2329 && v <= 0x232A { return true }   // Angle brackets
        if v >= 0x2E80 && v <= 0x303E { return true }   // CJK Radicals
        if v >= 0x3041 && v <= 0x33BF { return true }   // Hiragana, Katakana, CJK symbols
        if v >= 0x3400 && v <= 0x4DBF { return true }   // CJK Extension A
        if v >= 0x4E00 && v <= 0x9FFF { return true }   // CJK Unified Ideographs
        if v >= 0xA000 && v <= 0xA4CF { return true }   // Yi
        if v >= 0xA960 && v <= 0xA97C { return true }   // Hangul Jamo Extended-A
        if v >= 0xAC00 && v <= 0xD7A3 { return true }   // Hangul Syllables
        if v >= 0xF900 && v <= 0xFAFF { return true }   // CJK Compatibility Ideographs
        if v >= 0xFE10 && v <= 0xFE19 { return true }   // Vertical forms
        if v >= 0xFE30 && v <= 0xFE6F { return true }   // CJK Compatibility Forms
        if v >= 0xFF01 && v <= 0xFF60 { return true }   // Fullwidth Forms
        if v >= 0xFFE0 && v <= 0xFFE6 { return true }   // Fullwidth Signs
        if v >= 0x1B000 && v <= 0x1B2FF { return true }  // Kana Supplement
        if v >= 0x1F300 && v <= 0x1F9FF { return true }  // Emoji Symbols
        if v >= 0x1FA00 && v <= 0x1FAFF { return true }  // Emoji Extended
        if v >= 0x20000 && v <= 0x2FFFF { return true }  // CJK Extension B+
        if v >= 0x30000 && v <= 0x3FFFF { return true }  // CJK Extension G+
        return false
    }

    // MARK: - Scrolling

    func lineFeed() {
        if cursorRow == scrollBottom {
            scrollUp()
        } else if cursorRow < rows - 1 {
            cursorRow += 1
        }
    }

    func reverseLineFeed() {
        if cursorRow == scrollTop { scrollDown() }
        else if cursorRow > 0 { cursorRow -= 1 }
    }

    private func scrollUp() {
        ensureGridGeometry()
        // Reuse the row leaving the top of the screen as the fresh blank row at
        // the bottom instead of allocating a new `cols`-wide Cell array on every
        // single line feed. In no-wrap mode each row is `noWrapCols` cells wide,
        // so at heavy output rates this allocation/free churn is the largest
        // source of heap fragmentation — the slow, restart-curable degradation
        // seen over multi-day sessions.
        var recycled = grid[scrollTop]

        if savedMainGrid == nil {
            let wrapped = gridWrapped[scrollTop]
            scrollback.append(Self.trimmedRow(grid[scrollTop]))
            scrollbackTimestamps.append(gridTimestamps[scrollTop])
            scrollbackWrapped.append(wrapped)
            scrollbackRowFull.append(scrollTop < gridRowFull.count ? gridRowFull[scrollTop] : false)
            scrollbackLineHardBreak.append(gridLineHardBreak[scrollTop])
            if !wrapped { scrollbackLogicalLines += 1 }
            let prevAbs = scrollbackLogicalAbs.last ?? evictedLogicalAbs
            scrollbackLogicalAbs.append(prevAbs + (wrapped ? 0 : 1))
            if scrollback.count > Self.maxScrollback + Self.trimChunk {
                // Drop everything above the retention target in one batch.
                let removeCount = scrollback.count - Self.maxScrollback
                for k in 0..<removeCount where !scrollbackWrapped[k] {
                    scrollbackLogicalLines -= 1
                }
                evictedLogicalAbs = scrollbackLogicalAbs[removeCount - 1]
                scrollback.removeFirst(removeCount)
                scrollbackTimestamps.removeFirst(removeCount)
                scrollbackWrapped.removeFirst(removeCount)
                scrollbackRowFull.removeFirst(removeCount)
                scrollbackLineHardBreak.removeFirst(removeCount)
                scrollbackLogicalAbs.removeFirst(removeCount)
            }
        }
        for r in scrollTop..<scrollBottom {
            grid[r] = grid[r + 1]
            gridTimestamps[r] = gridTimestamps[r + 1]
            gridWrapped[r] = gridWrapped[r + 1]
            gridRowFull[r] = gridRowFull[r + 1]
            gridLineHardBreak[r] = gridLineHardBreak[r + 1]
        }
        // `recycled` is now uniquely referenced (the shift overwrote grid[scrollTop]
        // and scrollback holds a trimmed copy, not this buffer), so clearing in
        // place reuses its storage instead of reallocating. Guard the width in
        // case the buffer was ever shorter than `cols`.
        if recycled.count == cols {
            for i in 0..<cols { recycled[i] = Cell() }
            grid[scrollBottom] = recycled
        } else {
            grid[scrollBottom] = Array(repeating: Cell(), count: cols)
        }
        gridTimestamps[scrollBottom] = Date()
        gridWrapped[scrollBottom] = false
        gridRowFull[scrollBottom] = false
        gridLineHardBreak[scrollBottom] = false
    }

    private func scrollDown() {
        ensureGridGeometry()
        for r in stride(from: scrollBottom, to: scrollTop, by: -1) {
            grid[r] = grid[r - 1]
            gridTimestamps[r] = gridTimestamps[r - 1]
            gridWrapped[r] = gridWrapped[r - 1]
            gridRowFull[r] = gridRowFull[r - 1]
            gridLineHardBreak[r] = gridLineHardBreak[r - 1]
        }
        grid[scrollTop] = Array(repeating: Cell(), count: cols)
        gridTimestamps[scrollTop] = Date()
        gridWrapped[scrollTop] = false
        gridRowFull[scrollTop] = false
        gridLineHardBreak[scrollTop] = false
    }

    private func scrollUpN(_ n: Int) {
        for _ in 0..<n { scrollUp() }
    }

    private func scrollDownN(_ n: Int) {
        for _ in 0..<n { scrollDown() }
    }

    // MARK: - CSI Handler

    private func handleCSI(params: String, intermediate: String, cmd: Character) {
        // Private mode: ?
        if params.hasPrefix("?") {
            handlePrivateMode(params: String(params.dropFirst()), cmd: cmd)
            return
        }

        // Secondary DA: >
        if params.hasPrefix(">") {
            if cmd == "c" {
                onResponse?("\u{1b}[>0;0;0c")
            }
            return
        }

        // Tertiary DA: =
        if params.hasPrefix("=") {
            return
        }

        // Cursor shape: CSI Ps SP q
        if intermediate == " " && cmd == "q" {
            // Silently accept cursor shape changes
            return
        }

        // DECSTR soft reset: CSI ! p
        if intermediate == "!" && cmd == "p" {
            reset()
            return
        }

        let parts = params.split(separator: ";").map { Int($0) ?? 0 }
        let p1 = parts.first ?? 0

        switch cmd {
        case "A": cursorRow = max(cursorRow - max(p1, 1), 0)
        case "B": cursorRow = min(cursorRow + max(p1, 1), rows - 1)
        case "C": cursorCol = min(cursorCol + max(p1, 1), cols - 1)
        case "D": cursorCol = max(cursorCol - max(p1, 1), 0)
        case "E": cursorCol = 0; cursorRow = min(cursorRow + max(p1, 1), rows - 1)
        case "F": cursorCol = 0; cursorRow = max(cursorRow - max(p1, 1), 0)
        case "G": cursorCol = min(max(p1, 1) - 1, cols - 1)
        case "H", "f":
            let r = (parts.count > 0 && parts[0] > 0) ? parts[0] : 1
            let c = (parts.count > 1 && parts[1] > 0) ? parts[1] : 1
            cursorRow = min(max(r - 1, 0), rows - 1)
            cursorCol = min(max(c - 1, 0), cols - 1)
        case "J": eraseInDisplay(p1)
        case "K": eraseInLine(p1)
        case "L": insertLines(max(p1, 1))
        case "M": deleteLines(max(p1, 1))
        case "P": deleteChars(max(p1, 1))
        case "@": insertChars(max(p1, 1))
        case "X": eraseChars(max(p1, 1))
        case "S": scrollUpN(max(p1, 1))
        case "T": scrollDownN(max(p1, 1))
        case "b":
            // Repeat last printed character
            let count = max(p1, 1)
            for _ in 0..<count { putChar(lastPrintedChar) }
        case "c":
            // Primary Device Attributes
            if params.isEmpty || params == "0" {
                onResponse?("\u{1b}[?1;2c")
            }
        case "d": cursorRow = min(max(p1, 1) - 1, rows - 1)
        case "h":
            // Set mode (non-private)
            for mode in parts {
                switch mode {
                case 4: insertMode = true
                default: break
                }
            }
        case "l":
            // Reset mode (non-private)
            for mode in parts {
                switch mode {
                case 4: insertMode = false
                default: break
                }
            }
        case "m": handleSGR(parts)
        case "n":
            // Device Status Report
            if p1 == 6 {
                // Cursor Position Report
                onResponse?("\u{1b}[\(cursorRow + 1);\(cursorCol + 1)R")
            } else if p1 == 5 {
                // Status Report: OK
                onResponse?("\u{1b}[0n")
            }
        case "r":
            scrollTop = max((parts.count > 0 && parts[0] > 0 ? parts[0] - 1 : 0), 0)
            scrollBottom = min((parts.count > 1 && parts[1] > 0 ? parts[1] - 1 : rows - 1), rows - 1)
            cursorRow = scrollTop; cursorCol = 0
        case "s": savedCursorRow = cursorRow; savedCursorCol = cursorCol
        case "t":
            // Window manipulation — silently ignore
            break
        case "u": cursorRow = min(savedCursorRow, rows-1); cursorCol = min(savedCursorCol, cols-1)
        default: break
        }
    }

    // MARK: - Private Mode

    private func handlePrivateMode(params: String, cmd: Character) {
        let modes = params.split(separator: ";").compactMap { Int($0) }
        let enable = cmd == "h"
        for mode in modes {
            switch mode {
            case 1:    applicationCursorKeys = enable
            case 7:    autoWrap = enable
            case 12:   break // Cursor blink — accept silently
            case 25:   showCursor = enable
            case 47, 1047:
                if enable { enterAltScreen() } else { exitAltScreen() }
            case 1000:
                mouseTracking = enable ? .normal : .off
            case 1002:
                mouseTracking = enable ? .buttonEvent : .off
            case 1003:
                mouseTracking = enable ? .anyEvent : .off
            case 1004:
                break // Focus events — accept silently
            case 1006:
                mouseSGR = enable
            case 1049:
                if enable {
                    savedCursorRow = cursorRow; savedCursorCol = cursorCol
                    enterAltScreen()
                } else {
                    exitAltScreen()
                    cursorRow = savedCursorRow; cursorCol = savedCursorCol
                }
            case 2004:
                bracketedPasteMode = enable
            case 2026:
                break // Synchronized output — accept silently
            default: break
            }
        }
    }

    private func enterAltScreen() {
        guard savedMainGrid == nil else { return }
        savedMainGrid = grid
        savedMainScrollback = scrollback
        savedMainGridTimestamps = gridTimestamps
        savedMainScrollbackTimestamps = scrollbackTimestamps
        savedMainGridWrapped = gridWrapped
        savedMainScrollbackWrapped = scrollbackWrapped
        savedMainGridRowFull = gridRowFull
        savedMainScrollbackRowFull = scrollbackRowFull
        savedMainGridLineHardBreak = gridLineHardBreak
        savedMainScrollbackLineHardBreak = scrollbackLineHardBreak
        savedMainCursorRow = cursorRow
        savedMainCursorCol = cursorCol
        grid = Self.emptyGrid(rows: rows, cols: cols)
        gridTimestamps = Array(repeating: Date(), count: rows)
        gridWrapped = Array(repeating: false, count: rows)
        gridRowFull = Array(repeating: false, count: rows)
        gridLineHardBreak = Array(repeating: false, count: rows)
        scrollback = []
        scrollbackTimestamps = []
        scrollbackWrapped = []
        scrollbackRowFull = []
        scrollbackLineHardBreak = []
        savedMainScrollbackLogical = scrollbackLogicalLines
        scrollbackLogicalLines = 0
        savedMainScrollbackLogicalAbs = scrollbackLogicalAbs
        savedMainEvictedLogicalAbs = evictedLogicalAbs
        scrollbackLogicalAbs = []
        evictedLogicalAbs = 0
        cursorRow = 0; cursorCol = 0
        scrollTop = 0; scrollBottom = rows - 1
    }

    private func exitAltScreen() {
        guard let saved = savedMainGrid else { return }
        grid = saved
        scrollback = savedMainScrollback ?? []
        gridTimestamps = savedMainGridTimestamps ?? Array(repeating: Date(), count: rows)
        scrollbackTimestamps = savedMainScrollbackTimestamps ?? []
        gridWrapped = savedMainGridWrapped ?? Array(repeating: false, count: rows)
        scrollbackWrapped = savedMainScrollbackWrapped ?? []
        gridRowFull = savedMainGridRowFull ?? Array(repeating: false, count: rows)
        scrollbackRowFull = savedMainScrollbackRowFull ?? []
        gridLineHardBreak = savedMainGridLineHardBreak ?? Array(repeating: false, count: rows)
        scrollbackLineHardBreak = savedMainScrollbackLineHardBreak ?? []
        scrollbackLogicalLines = savedMainScrollbackLogical
        scrollbackLogicalAbs = savedMainScrollbackLogicalAbs ?? []
        evictedLogicalAbs = savedMainEvictedLogicalAbs
        savedMainScrollbackLogicalAbs = nil
        cursorRow = savedMainCursorRow
        cursorCol = savedMainCursorCol
        savedMainGrid = nil; savedMainScrollback = nil
        savedMainGridTimestamps = nil; savedMainScrollbackTimestamps = nil
        savedMainGridWrapped = nil; savedMainScrollbackWrapped = nil
        savedMainGridRowFull = nil; savedMainScrollbackRowFull = nil
        savedMainGridLineHardBreak = nil; savedMainScrollbackLineHardBreak = nil
        scrollTop = 0; scrollBottom = rows - 1
        // The saved buffer is kept in step with `resize`, but restore is the one
        // place where a whole grid is swapped in wholesale — normalize it so a
        // stale buffer can never be handed to the writers.
        ensureGridGeometry()
    }

    // MARK: - Erase Operations

    private func eraseInDisplay(_ mode: Int) {
        ensureGridGeometry()
        switch mode {
        case 0:
            for c in cursorCol..<cols { grid[cursorRow][c] = Cell() }
            for r in (cursorRow+1)..<rows { grid[r] = Array(repeating: Cell(), count: cols) }
            // These rows no longer reach the last column.
            for r in cursorRow..<rows { gridRowFull[r] = false }
        case 1:
            for c in 0...min(cursorCol, cols-1) { grid[cursorRow][c] = Cell() }
            for r in 0..<cursorRow { grid[r] = Array(repeating: Cell(), count: cols) }
            for r in 0..<cursorRow { gridRowFull[r] = false }
        case 2:
            for r in 0..<rows { grid[r] = Array(repeating: Cell(), count: cols) }
            for r in 0..<rows { gridRowFull[r] = false }
        case 3:
            // Erase display only; preserve scrollback buffer
            for r in 0..<rows { grid[r] = Array(repeating: Cell(), count: cols) }
            gridWrapped = Array(repeating: false, count: rows)
            gridRowFull = Array(repeating: false, count: rows)
            gridLineHardBreak = Array(repeating: false, count: rows)
        default: break
        }
    }

    private func eraseInLine(_ mode: Int) {
        ensureGridGeometry()
        switch mode {
        case 0:
            for c in cursorCol..<cols { grid[cursorRow][c] = Cell() }
            // Erased to the end of the line, so it no longer spans full width.
            gridRowFull[cursorRow] = false
        case 1: for c in 0...min(cursorCol, cols-1) { grid[cursorRow][c] = Cell() }
        case 2:
            grid[cursorRow] = Array(repeating: Cell(), count: cols)
            gridRowFull[cursorRow] = false
        default: break
        }
    }

    private func insertLines(_ n: Int) {
        ensureGridGeometry()
        for _ in 0..<min(n, scrollBottom - cursorRow + 1) {
            grid.remove(at: min(scrollBottom, grid.count - 1))
            gridWrapped.remove(at: min(scrollBottom, gridWrapped.count - 1))
            gridRowFull.remove(at: min(scrollBottom, gridRowFull.count - 1))
            gridLineHardBreak.remove(at: min(scrollBottom, gridLineHardBreak.count - 1))
            grid.insert(Array(repeating: Cell(), count: cols), at: cursorRow)
            gridWrapped.insert(false, at: cursorRow)
            gridRowFull.insert(false, at: cursorRow)
            gridLineHardBreak.insert(false, at: cursorRow)
        }
    }

    private func deleteLines(_ n: Int) {
        ensureGridGeometry()
        for _ in 0..<min(n, scrollBottom - cursorRow + 1) {
            grid.remove(at: cursorRow)
            gridWrapped.remove(at: cursorRow)
            gridRowFull.remove(at: cursorRow)
            gridLineHardBreak.remove(at: cursorRow)
            grid.insert(Array(repeating: Cell(), count: cols), at: min(scrollBottom, grid.count - 1))
            gridWrapped.insert(false, at: min(scrollBottom, gridWrapped.count - 1))
            gridRowFull.insert(false, at: min(scrollBottom, gridRowFull.count - 1))
            gridLineHardBreak.insert(false, at: min(scrollBottom, gridLineHardBreak.count - 1))
        }
    }

    private func deleteChars(_ n: Int) {
        ensureGridGeometry()
        let count = min(n, cols - cursorCol)
        grid[cursorRow].removeSubrange(cursorCol..<(cursorCol + count))
        grid[cursorRow].append(contentsOf: Array(repeating: Cell(), count: count))
    }

    private func insertChars(_ n: Int) {
        ensureGridGeometry()
        let count = min(n, cols - cursorCol)
        grid[cursorRow].insert(contentsOf: Array(repeating: Cell(), count: count), at: cursorCol)
        grid[cursorRow] = Array(grid[cursorRow].prefix(cols))
    }

    private func eraseChars(_ n: Int) {
        ensureGridGeometry()
        for c in cursorCol..<min(cursorCol + n, cols) { grid[cursorRow][c] = Cell() }
    }

    // MARK: - SGR (Colors / Styles)

    private func handleSGR(_ codes: [Int]) {
        let params = codes.isEmpty ? [0] : codes
        var i = 0
        while i < params.count {
            let c = params[i]
            switch c {
            case 0:
                currentFG = Self.defaultFG; currentBG = .clear
                currentBold = false; currentDim = false; currentItalic = false
                currentUnderline = false; currentStrikethrough = false; currentInvisible = false
            case 1:  currentBold = true
            case 2:  currentDim = true
            case 3:  currentItalic = true
            case 4:  currentUnderline = true
            case 7:
                let tmp = currentFG; currentFG = (currentBG == .clear ? .terminalBG : currentBG); currentBG = tmp
            case 8:  currentInvisible = true
            case 9:  currentStrikethrough = true
            case 22: currentBold = false; currentDim = false
            case 23: currentItalic = false
            case 24: currentUnderline = false
            case 27: currentFG = Self.defaultFG; currentBG = .clear
            case 28: currentInvisible = false
            case 29: currentStrikethrough = false
            case 30...37: currentFG = Self.ansiColors[c - 30]
            case 38:
                if i+2 < params.count && params[i+1] == 5 { currentFG = Self.color256(params[i+2]); i += 2 }
                else if i+4 < params.count && params[i+1] == 2 {
                    currentFG = Self.rgbColor(params[i+2], params[i+3], params[i+4]); i += 4
                }
            case 39: currentFG = Self.defaultFG
            case 40...47: currentBG = Self.ansiColors[c - 40]
            case 48:
                if i+2 < params.count && params[i+1] == 5 { currentBG = Self.color256(params[i+2]); i += 2 }
                else if i+4 < params.count && params[i+1] == 2 {
                    currentBG = Self.rgbColor(params[i+2], params[i+3], params[i+4]); i += 4
                }
            case 49: currentBG = .clear
            case 90...97:  currentFG = Self.brightColors[c - 90]
            case 100...107: currentBG = Self.brightColors[c - 100]
            default: break
            }
            i += 1
        }
    }

    // MARK: - OSC / Reset / Resize

    private func handleOSC(_ str: String) {
        if str.hasPrefix("0;") || str.hasPrefix("2;") {
            reportTitle(String(str.dropFirst(2)))
        } else if str.hasPrefix("7;") {
            // OSC 7: current working directory — file://hostname/path
            let urlStr = String(str.dropFirst(2))
            let previousDirectory = currentDirectory
            if let url = URL(string: urlStr), url.scheme == "file" {
                currentDirectory = url.path
            } else {
                currentDirectory = urlStr
            }
            if let dir = currentDirectory, dir != previousDirectory {
                onDirectoryChange?(dir)
            }
            reportTitle(currentDirectory ?? urlStr)
        }
    }

    /// Forward a title to the UI only when it differs from the last one reported.
    /// See `lastReportedTitle` — this is what keeps per-keystroke prompt redraws
    /// from re-laying-out the whole window.
    private func reportTitle(_ title: String) {
        guard title != lastReportedTitle else { return }
        lastReportedTitle = title
        onTitleChange?(title)
    }

    func reset() {
        cursorRow = 0; cursorCol = 0
        scrollTop = 0; scrollBottom = rows - 1
        currentFG = Self.defaultFG; currentBG = .clear
        currentBold = false; currentDim = false; currentItalic = false
        currentUnderline = false; currentStrikethrough = false; currentInvisible = false
        applicationCursorKeys = false; showCursor = true; autoWrap = true
        bracketedPasteMode = false; insertMode = false
        lastReportedTitle = nil
        let now = Date()
        for r in 0..<rows { grid[r] = Array(repeating: Cell(), count: cols) }
        gridTimestamps = Array(repeating: now, count: rows)
        gridWrapped = Array(repeating: false, count: rows)
        gridRowFull = Array(repeating: false, count: rows)
        gridLineHardBreak = Array(repeating: false, count: rows)
    }

    func resize(newRows: Int, newCols: Int) {
        guard newRows != rows || newCols != cols else { return }
        grid = Self.fitGrid(grid, rows: newRows, cols: newCols)
        gridTimestamps = Self.fitRows(gridTimestamps, count: newRows, fill: Date())
        gridWrapped = Self.fitRows(gridWrapped, count: newRows, fill: false)
        gridRowFull = Self.fitRows(gridRowFull, count: newRows, fill: false)
        gridLineHardBreak = Self.fitRows(gridLineHardBreak, count: newRows, fill: false)

        // The alternate screen is active: the *saved* main buffer must be
        // reshaped too. Otherwise `exitAltScreen` restores a grid sized for the
        // old geometry while `rows`/`cols` already hold the new one, and the
        // next write — guarded only against `rows`/`cols` — indexes past the end
        // of `grid` and traps (app-killing "Index out of range"). This is what
        // crashed the app when a full-screen program (vim/less/top, or ssh
        // emitting rmcup) exited in a tab that had been resized meanwhile —
        // e.g. by closing another tab and letting the layout reflow.
        if savedMainGrid != nil {
            savedMainGrid = Self.fitGrid(savedMainGrid ?? [], rows: newRows, cols: newCols)
            savedMainGridTimestamps = Self.fitRows(
                savedMainGridTimestamps ?? [], count: newRows, fill: Date())
            savedMainGridWrapped = Self.fitRows(
                savedMainGridWrapped ?? [], count: newRows, fill: false)
            savedMainGridRowFull = Self.fitRows(
                savedMainGridRowFull ?? [], count: newRows, fill: false)
            savedMainGridLineHardBreak = Self.fitRows(
                savedMainGridLineHardBreak ?? [], count: newRows, fill: false)
            savedMainCursorRow = min(max(savedMainCursorRow, 0), newRows - 1)
            savedMainCursorCol = min(max(savedMainCursorCol, 0), newCols - 1)
        }

        rows = newRows; cols = newCols
        scrollTop = 0; scrollBottom = rows - 1
        cursorRow = min(max(cursorRow, 0), rows - 1)
        cursorCol = min(max(cursorCol, 0), cols - 1)
        savedCursorRow = min(max(savedCursorRow, 0), rows - 1)
        savedCursorCol = min(max(savedCursorCol, 0), cols - 1)
    }

    /// Clear the scrollback buffer and all of its parallel arrays/counters.
    func clearScrollback() {
        scrollback.removeAll()
        scrollbackTimestamps.removeAll()
        scrollbackWrapped.removeAll()
        scrollbackRowFull.removeAll()
        scrollbackLineHardBreak.removeAll()
        scrollbackLogicalLines = 0
        scrollbackLogicalAbs.removeAll()
        evictedLogicalAbs = 0
    }

    // MARK: - Logical-line continuation (for wrap-aware copy)

    /// Cells of a physical line by combined index (scrollback rows first, then grid).
    private func physicalRow(at idx: Int) -> [Cell]? {
        if idx < scrollback.count { return scrollback[idx] }
        let sr = idx - scrollback.count
        guard sr >= 0, sr < rows, sr < grid.count else { return nil }
        return grid[sr]
    }

    private func isPhysicalWrapped(_ idx: Int) -> Bool {
        if idx < scrollback.count {
            return idx >= 0 && idx < scrollbackWrapped.count && scrollbackWrapped[idx]
        }
        let sr = idx - scrollback.count
        return sr >= 0 && sr < gridWrapped.count && gridWrapped[sr]
    }

    private func isPhysicalHardBroken(_ idx: Int) -> Bool {
        if idx < scrollback.count {
            return idx >= 0 && idx < scrollbackLineHardBreak.count && scrollbackLineHardBreak[idx]
        }
        let sr = idx - scrollback.count
        return sr >= 0 && sr < gridLineHardBreak.count && gridLineHardBreak[sr]
    }

    /// True if the physical row filled its full width (last column occupied).
    /// Prefers the flag recorded at write time, which — unlike inspecting the
    /// cells — still recognizes a full row whose last column holds a space.
    private func isPhysicalRowFull(_ idx: Int) -> Bool {
        guard cols > 0 else { return false }
        if idx < scrollback.count {
            if idx >= 0 && idx < scrollbackRowFull.count && scrollbackRowFull[idx] { return true }
        } else {
            let sr = idx - scrollback.count
            if sr >= 0 && sr < gridRowFull.count && gridRowFull[sr] { return true }
        }
        guard let cells = physicalRow(at: idx), cells.count >= cols else { return false }
        let last = cells[cols - 1]
        return last.char != " " || last.bg != .clear || last.widePadding || last.wide
    }

    /// True if physical line `idx` continues the logical line of `idx - 1` — i.e.
    /// the displayed line break between them is a soft wrap, not a real newline.
    /// Catches both autowrapped continuations (`wrapped` flag) and full-width rows
    /// drawn via explicit cursor moves that weren't terminated by a line break.
    func isContinuationLine(_ idx: Int) -> Bool {
        guard idx > 0 else { return false }
        if isPhysicalWrapped(idx) { return true }
        return isPhysicalRowFull(idx - 1) && !isPhysicalHardBroken(idx - 1)
    }

    /// Extract all text content (scrollback + current screen) as a plain string.
    func extractText() -> String {
        var lines: [String] = []
        for row in scrollback {
            lines.append(cellsToString(row))
        }
        for r in 0..<rows {
            lines.append(cellsToString(grid[r]))
        }
        // Trim trailing empty lines
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    private func cellsToString(_ cells: [Cell]) -> String {
        var s = ""
        for cell in cells {
            if cell.widePadding { continue }
            s.append(cell.char)
        }
        // Trim trailing spaces
        while s.hasSuffix(" ") { s.removeLast() }
        return s
    }

    static func color256(_ code: Int) -> NSColor {
        if code < 8 { return ansiColors[code] }
        if code < 16 { return brightColors[code - 8] }
        if code < 232 {
            let a = code - 16
            return NSColor(red: CGFloat((a/36)%6)/5, green: CGFloat((a/6)%6)/5, blue: CGFloat(a%6)/5, alpha: 1)
        }
        let g = CGFloat(code - 232) / 23.0
        return NSColor(red: g, green: g, blue: g, alpha: 1)
    }
}
