import AppKit
import WebKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    var controller: BrowserWindowController!
    let smoke: Bool

    init(smoke: Bool) { self.smoke = smoke }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = buildMenu()
        // `swift run` 不是 .app，沒有 Info.plist 的圖示；從專案目錄補上 Dock 圖示（打包後走 Bundle，不會進來）。
        if Bundle.main.bundlePath.hasSuffix(".app") == false,
           let icon = NSImage(contentsOfFile: FileManager.default.currentDirectoryPath + "/assets/AppIcon.icns") {
            NSApp.applicationIconImage = icon
        }
        // smoke 用暫存的 data store，不污染真實 cookie。
        let store: WKWebsiteDataStore = smoke ? .nonPersistent() : .default()
        let storage = smoke ? Storage(directory: FileManager.default.temporaryDirectory.appendingPathComponent("larch-smoke-\(getpid())"))
                            : .standard
        controller = BrowserWindowController(dataStore: store, storage: storage, downloads: DownloadManager(directory: smoke ? storage.directory.appendingPathComponent("Downloads") : FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]), zoom: ZoomStore(defaults: smoke ? (UserDefaults(suiteName: "larch-smoke-\(getpid())") ?? .standard) : .standard), prefs: Preferences(defaults: smoke ? (UserDefaults(suiteName: "larch-smoke-\(getpid())") ?? .standard) : .standard), autosave: !smoke)
        NSApp.activate(ignoringOtherApps: true)
        // 命令列給的網址在新分頁開啟（open -a ... --args URL）。
        let paletteFlag = CommandLine.arguments.firstIndex(of: "--open-palette")
        for (i, arg) in CommandLine.arguments.enumerated().dropFirst() where !arg.hasPrefix("--") && i != paletteFlag.map({ $0 + 1 }) {
            if let input = InputNormalizer.normalize(arg), input.kind == .url { controller.openInNewTab(input.url) }
        }
        if !pendingURLs.isEmpty { controller.openExternal(pendingURLs); pendingURLs = [] }
        // 除錯／截圖用：啟動後直接叫出命令列覆蓋層並預填輸入。
        if let i = CommandLine.arguments.firstIndex(of: "--open-palette") {
            controller.openPalette(prefill: i + 1 < CommandLine.arguments.count ? CommandLine.arguments[i + 1] : "")
        }
        if CommandLine.arguments.contains("--hide-sidebar") { controller.toggleSidebar() }
        if let i = CommandLine.arguments.firstIndex(of: "--live-check"), i + 2 < CommandLine.arguments.count {
            let url = CommandLine.arguments[i + 1], out = CommandLine.arguments[i + 2]
            Task { @MainActor in await Smoke.liveCheck(self, url: url, outPrefix: out) }
        } else if smoke {
            Task { @MainActor in await Smoke.run(self) }
        }
    }

    /// 冷啟動時可能在 controller 建好之前就收到網址，先暫存。
    private var pendingURLs: [URL] = []

    func application(_ application: NSApplication, open urls: [URL]) {
        if let controller { controller.openExternal(urls) } else { pendingURLs += urls }
    }

    @objc func makeDefaultBrowser() {
        let appURL = Bundle.main.bundleURL
        for scheme in ["http", "https"] {
            NSWorkspace.shared.setDefaultApplication(at: appURL, toOpenURLsWithScheme: scheme) { error in
                if let error { NSLog("Larch: 設為預設瀏覽器失敗（\(scheme)）：\(error.localizedDescription)") }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) { controller?.flushPersistence() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { controller.window.makeKeyAndOrderFront(nil) }
        return true
    }

    // MARK: 選單（快捷鍵全部走選單，避免與網頁內容搶按鍵）

    @objc func newTab() { controller.showPalette() }
    @objc func quitApp() { controller.requestQuit() }
    @objc func closeTab() { controller.closeCurrentTab() }
    @objc func duplicateTab() { controller.duplicateTab() }
    @objc func copyURLAsMarkdown() { controller.copyURLAsMarkdown() }
    @objc func toggleExternalLittle() { controller.prefs.externalLinksInLittle.toggle() }

    /// 輔助視窗（Little、History、Task Manager）為 key window 時一律允許的動作：與主視窗 Tab 無關。
    private var auxiliaryAllowed: Set<Selector> {
        [#selector(closeTab), #selector(toggleExternalLittle), #selector(makeDefaultBrowser),
         #selector(showHistory), #selector(clearHistory), #selector(showTaskManager)]
    }

    /// 以頁面為目標的動作（重新整理、上一頁/下一頁、縮放、複製網址、尋找），只有 Little 這類有自己頁面的視窗才允許。
    private var pageActions: Set<Selector> {
        [#selector(reload), #selector(goBack), #selector(goForward), #selector(zoomIn), #selector(zoomOut),
         #selector(zoomReset), #selector(copyURL), #selector(copyURLAsMarkdown),
         #selector(showFind), #selector(findNext), #selector(findPrevious)]
    }

    /// 輔助視窗為 key window 時，其餘會動主視窗的項目（新 Tab、Pin、側邊欄、還原、⌘L…）一律停用，不會悄悄動到主視窗。
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if let aux = controller?.keyAuxiliary, item.target === self, let action = item.action {
            let allowed = aux.handlesPageActions ? auxiliaryAllowed.union(pageActions) : auxiliaryAllowed
            if !allowed.contains(action) { return false }
        }
        if item.action == #selector(toggleExternalLittle) { item.state = controller?.prefs.externalLinksInLittle == true ? .on : .off }
        return true
    }

    @objc func togglePin() { controller.togglePinAction() }
    @objc func newFolder() { controller.newFolderAction() }
    @objc func restoreTab() { controller.restoreTab() }
    @objc func focusAddress() { controller.showAddressPalette() }
    @objc func reload() { controller.reload() }
    @objc func goBack() { controller.goBack() }
    @objc func goForward() { controller.goForward() }
    @objc func toggleSidebar() { controller.toggleSidebar() }
    @objc func showFind() {
        // 從 Little 開命令列後按 ⌘F：先收掉命令列，焦點才會落在尋找列。
        controller.keyLittle?.root.palette.dismiss()
        controller.showFind()
    }
    @objc func findNext() { controller.findMenuNext() }
    @objc func findPrevious() { controller.findMenuPrevious() }
    @objc func zoomIn() { controller.zoomIn() }
    @objc func zoomOut() { controller.zoomOut() }
    @objc func zoomReset() { controller.zoomReset() }
    @objc func copyURL() { controller.copyURL() }
    @objc func selectPreviousTab() { controller.selectPreviousTab() }
    @objc func selectNextTab() { controller.selectNextTab() }
    @objc func showHistory() { controller.showHistory() }
    @objc func clearHistory() { controller.confirmClearHistory() }
    @objc func showTaskManager() { controller.showTaskManager() }

    func buildMenu() -> NSMenu {
        let main = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) {
            let item = NSMenuItem()
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            item.submenu = menu
            main.addItem(item)
        }
        func item(_ title: String, _ sel: Selector?, _ key: String = "",
                  _ mods: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = target
            return i
        }
        let me = self
        add("Larch", [
            item("About Larch", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            item("Make Default Browser…", #selector(makeDefaultBrowser), target: me),
            .separator(),
            item("Hide Larch", #selector(NSApplication.hide(_:)), "h"),
            item("Quit Larch", #selector(quitApp), "q", target: me),
        ])
        add("File", [
            item("New Tab", #selector(newTab), "t", target: me),
            item("Open Location", #selector(focusAddress), "l", target: me),
            item("Close Tab", #selector(closeTab), "w", target: me),
            item("Close Tab (Ctrl+W)", #selector(closeTab), "w", .control, target: me),
            item("Duplicate Tab", #selector(duplicateTab), "D", [.control, .shift], target: me),
            item("Select Previous Tab", #selector(selectPreviousTab), "{", [.command, .shift], target: me),
            item("Select Next Tab", #selector(selectNextTab), "}", [.command, .shift], target: me),
            item("Pin / Unpin Tab", #selector(togglePin), "d", target: me),
            item("New Folder", #selector(newFolder), "N", [.command, .shift], target: me),
            item("Restore Closed Tab", #selector(restoreTab), "T", [.command, .shift], target: me),
            .separator(),
            item("Open External Links in Little Window", #selector(toggleExternalLittle), target: me),
        ])
        add("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "Z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
            .separator(),
            .separator(),
            item("Find…", #selector(showFind), "f", target: me),
            item("Find Next", #selector(findNext), "g", target: me),
            item("Find Previous", #selector(findPrevious), "G", [.command, .shift], target: me),
            .separator(),
            item("Copy URL", #selector(copyURL), "C", [.command, .shift], target: me),
            item("Copy URL as Markdown", #selector(copyURLAsMarkdown), "C", [.command, .option, .shift], target: me),
        ])
        add("View", [
            item("Toggle Sidebar", #selector(toggleSidebar), "s", target: me),
            item("Toggle Sidebar (Ctrl+S)", #selector(toggleSidebar), "s", .control, target: me),
            item("Zoom In", #selector(zoomIn), "+", target: me),
            item("Zoom In (⌘=)", #selector(zoomIn), "=", target: me),
            item("Zoom Out", #selector(zoomOut), "-", target: me),
            item("Actual Size", #selector(zoomReset), "0", target: me),
            .separator(),
            item("Reload", #selector(reload), "r", target: me),
            item("Back", #selector(goBack), "[", target: me),
            item("Forward", #selector(goForward), "]", target: me),
        ])
        add("History", [
            item("Show All History", #selector(showHistory), "y", target: me),
            .separator(),
            item("Clear History…", #selector(clearHistory), target: me),
        ])
        add("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
            .separator(),
            item("Task Manager", #selector(showTaskManager), target: me),
        ])
        return main
    }
}
