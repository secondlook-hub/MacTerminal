import SwiftUI

struct FocusedScreenKey: FocusedValueKey {
    typealias Value = TerminalScreen
}

struct FocusedTabKey: FocusedValueKey {
    typealias Value = TerminalTab
}

struct FocusedRecordingKey: FocusedValueKey {
    typealias Value = Bool
}

struct FocusedTabManagerKey: FocusedValueKey {
    typealias Value = TabManager
}

// The focused tab's timestamp visibility, published as a plain Bool. The
// "Show Timestamp" menu item reads this instead of reaching through the
// FocusedTabKey object: @FocusedValue tracks the value it's given but does not
// observe an ObservableObject's @Published properties, so a per-tab toggle of
// tab.showTimestamp would never refresh the menu's checkmark. Re-publishing the
// Bool (the host view re-renders when the tab changes) keeps the check in sync.
struct FocusedShowTimestampKey: FocusedValueKey {
    typealias Value = Bool
}

extension FocusedValues {
    var terminalScreen: TerminalScreen? {
        get { self[FocusedScreenKey.self] }
        set { self[FocusedScreenKey.self] = newValue }
    }
    var terminalTab: TerminalTab? {
        get { self[FocusedTabKey.self] }
        set { self[FocusedTabKey.self] = newValue }
    }
    var isRecording: Bool? {
        get { self[FocusedRecordingKey.self] }
        set { self[FocusedRecordingKey.self] = newValue }
    }
    var tabManager: TabManager? {
        get { self[FocusedTabManagerKey.self] }
        set { self[FocusedTabManagerKey.self] = newValue }
    }
    var showTimestamp: Bool? {
        get { self[FocusedShowTimestampKey.self] }
        set { self[FocusedShowTimestampKey.self] = newValue }
    }
}

struct ContentView: View {
    @EnvironmentObject var bookmarkStore: SSHBookmarkStore
    @EnvironmentObject var commandStore: CommandStore
    @StateObject private var tabManager = TabManager()
    @ObservedObject private var themeManager = ThemeManager.shared
    @EnvironmentObject var updateChecker: UpdateChecker
    @State private var selectedItemID: UUID?
    @State private var showingAddSheet = false
    @State private var editingBookmark: SSHBookmark?
    @State private var targetFolderID: UUID?
    @State private var showingAddCommandSheet = false
    @State private var editingCommand: CommandItem?
    @AppStorage("showSFTP") private var showSFTP = false
    @StateObject private var sftpModel = SFTPBrowserModel()

    // Pulled out of the body's modifier chain: as an inline ternary it pushed
    // the (already large) body over the Swift type-checker's time limit.
    private var focusedShowTimestamp: Bool {
        tabManager.selectedTab?.showTimestamp ?? false
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(
                selectedItemID: $selectedItemID,
                showingAddSheet: $showingAddSheet,
                editingBookmark: $editingBookmark,
                targetFolderID: $targetFolderID,
                showingAddCommandSheet: $showingAddCommandSheet,
                editingCommand: $editingCommand,
                onConnect: connectToHost,
                onRunCommand: runCommand
            )
        } detail: {
            HSplitView {
                VStack(spacing: 0) {
                    TabBarView(tabManager: tabManager)
                    TerminalDetailHost(tabManager: tabManager)
                }
                if showSFTP {
                    SFTPBrowserView(model: sftpModel)
                        .frame(minWidth: 180, idealWidth: 240, maxWidth: 420)
                }
            }
        }
        .onChange(of: tabManager.selectedTabID) { _ in
            sftpModel.attach(tabManager.selectedTab)
        }
        .preferredColorScheme(themeManager.colorScheme)
        .focusedSceneValue(\.terminalScreen, tabManager.selectedTab?.screen)
        .focusedSceneValue(\.terminalTab, tabManager.selectedTab)
        .focusedSceneValue(\.isRecording, tabManager.selectedTab?.isRecording ?? false)
        .focusedSceneValue(\.tabManager, tabManager)
        .focusedSceneValue(\.showTimestamp, focusedShowTimestamp)
        .navigationTitle(tabManager.selectedTab?.windowTitle ?? "MacTerminal")
        .onAppear {
            // One-time migration from the old local Directory Tree toggle.
            let defaults = UserDefaults.standard
            if defaults.object(forKey: "showSFTP") == nil,
               defaults.bool(forKey: "showDirectoryTree") {
                showSFTP = true
            }
            sftpModel.attach(tabManager.selectedTab)
            DispatchQueue.main.async {
                WindowManager.shared.register(tabManager, window: NSApp.keyWindow)
            }
        }
        .sheet(isPresented: $showingAddSheet) {
            SSHBookmarkEditView(bookmark: nil) { newBookmark in
                bookmarkStore.addBookmark(newBookmark, parentID: targetFolderID)
                targetFolderID = nil
            }
        }
        .sheet(item: $editingBookmark) { bookmark in
            SSHBookmarkEditView(bookmark: bookmark) { updated in
                bookmarkStore.update(updated)
            }
        }
        .sheet(isPresented: $showingAddCommandSheet) {
            CommandEditView(command: nil) { newCommand in
                commandStore.add(newCommand)
            }
        }
        .sheet(item: $editingCommand) { command in
            CommandEditView(command: command) { updated in
                commandStore.update(updated)
            }
        }
        .task {
            await updateChecker.checkForUpdates()
        }
        .alert("Update Available", isPresented: $updateChecker.updateAvailable) {
            if let downloadURL = updateChecker.downloadURL {
                Button("Install & Restart") {
                    UpdateInstaller.shared.install(from: downloadURL,
                                                   version: updateChecker.latestVersion)
                }
            }
            if let releaseURL = updateChecker.releaseURL {
                Button("View Release") {
                    NSWorkspace.shared.open(releaseURL)
                }
            }
            Button("Later", role: .cancel) {}
        } message: {
            Text("MacTerminal \(updateChecker.latestVersion) is available.\n(Current: \(updateChecker.currentVersion))\n\nInstall & Restart downloads, installs, and relaunches automatically.")
        }
        .alert("No Updates Available", isPresented: $updateChecker.upToDate) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("MacTerminal \(updateChecker.currentVersion) is the latest version.")
        }
    }

    private func connectToHost(_ bookmark: SSHBookmark) {
        let tab = tabManager.addTab(title: bookmark.name)
        // Record the connection so the SFTP browser can open a companion session.
        tab.bookmark = bookmark
        sftpModel.attach(tab)

        if !bookmark.password.isEmpty {
            tab.terminal.pendingPassword = bookmark.password
        }

        var cmd = "ssh"
        if bookmark.port != 22 {
            cmd += " -p \(bookmark.port)"
        }
        cmd += " \(bookmark.username)@\(bookmark.host)\r"

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            tab.terminal.write(cmd)
        }
    }

    private func runCommand(_ command: CommandItem) {
        guard let tab = tabManager.selectedTab else { return }
        tab.terminal.write(command.command)
        DispatchQueue.main.async {
            if let drawView: TerminalDrawView = Self.findSubview(in: NSApp.keyWindow?.contentView) {
                drawView.window?.makeFirstResponder(drawView)
            }
        }
    }

    private static func findSubview<T: NSView>(in view: NSView?) -> T? {
        guard let view = view, !view.isHidden else { return nil }
        if let v = view as? T { return v }
        for sub in view.subviews {
            if let found: T = findSubview(in: sub) { return found }
        }
        return nil
    }

}
