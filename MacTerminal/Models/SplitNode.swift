import Foundation

class TerminalPane: Identifiable, ObservableObject {
    let id = UUID()
    let terminal: PseudoTerminal
    let screen: TerminalScreen

    /// Called on main thread after screen content updates; set by the view layer for display refresh.
    var onScreenUpdate: (() -> Void)?

    /// Drive the terminal's flush cadence from the owning tab's visibility. A
    /// hidden pane batches output so a busy background session doesn't starve the
    /// foreground; revealing it flushes immediately so it shows current content.
    func setForeground(_ fg: Bool) {
        terminal.backgroundMode = !fg
        if fg { terminal.flushNow() }
    }

    init() {
        self.terminal = PseudoTerminal()
        self.screen = TerminalScreen()
        setupDataProcessing()
    }

    private func setupDataProcessing() {
        terminal.onOutput = { [weak self] data in
            guard let self = self else { return }
            self.screen.process(data)
            self.onScreenUpdate?()
        }
        terminal.onProcessExit = { [weak self] in
            guard let self = self else { return }
            let msg = "\r\n[Process exited]\r\n"
            for s in msg.unicodeScalars { self.screen.processScalar(s) }
            self.screen.onChange?()
            self.onScreenUpdate?()
        }
        screen.onResponse = { [weak self] response in
            self?.terminal.write(response)
        }
        // When the user types an `ssh`/`scp`/`sftp`/`rsync` command for a known
        // host, arm the stored password so the password prompt is answered
        // automatically — the same mechanism the sidebar uses. Harmless for
        // key-based hosts: the armed password times out (see PseudoTerminal) if
        // no prompt appears.
        screen.onCommandEntered = { [weak self] cmd in
            guard let self = self,
                  let target = SSHCommandParser.parse(cmd),
                  let password = SSHPasswordResolver.lookup?(target.host, target.username),
                  !password.isEmpty else { return }
            self.terminal.pendingPassword = password
        }
    }
}

enum SplitAxis: Equatable {
    case horizontal   // left | right
    case vertical     // top / bottom
}

indirect enum SplitNode: Equatable {
    case leaf(TerminalPane)
    case split(axis: SplitAxis, first: SplitNode, second: SplitNode)

    static func == (lhs: SplitNode, rhs: SplitNode) -> Bool {
        switch (lhs, rhs) {
        case (.leaf(let a), .leaf(let b)):
            return a.id == b.id
        case (.split(let aAxis, let aFirst, let aSecond),
              .split(let bAxis, let bFirst, let bSecond)):
            return aAxis == bAxis && aFirst == bFirst && aSecond == bSecond
        default:
            return false
        }
    }

    func findPane(_ id: UUID) -> TerminalPane? {
        switch self {
        case .leaf(let pane):
            return pane.id == id ? pane : nil
        case .split(_, let first, let second):
            return first.findPane(id) ?? second.findPane(id)
        }
    }

    func allPanes() -> [TerminalPane] {
        switch self {
        case .leaf(let pane):
            return [pane]
        case .split(_, let first, let second):
            return first.allPanes() + second.allPanes()
        }
    }

    func replacingPane(_ id: UUID, with newNode: SplitNode) -> SplitNode {
        switch self {
        case .leaf(let pane):
            return pane.id == id ? newNode : self
        case .split(let axis, let first, let second):
            return .split(
                axis: axis,
                first: first.replacingPane(id, with: newNode),
                second: second.replacingPane(id, with: newNode)
            )
        }
    }

    func removingPane(_ id: UUID) -> SplitNode? {
        switch self {
        case .leaf(let pane):
            return pane.id == id ? nil : self
        case .split(let axis, let first, let second):
            let newFirst = first.removingPane(id)
            let newSecond = second.removingPane(id)
            if newFirst == nil { return newSecond }
            if newSecond == nil { return newFirst }
            guard let first = newFirst, let second = newSecond else { return nil }
            return .split(axis: axis, first: first, second: second)
        }
    }
}

class SplitNodeRef: ObservableObject {
    @Published var node: SplitNode

    init(node: SplitNode) {
        self.node = node
    }
}

enum FocusDirection {
    case left, right, up, down
}
