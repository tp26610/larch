import AppKit
import WebKit

/// 單一視窗：組裝側邊欄、卡片與 TabManager。
@MainActor
final class BrowserWindowController: NSObject, NSTextFieldDelegate, NSWindowDelegate {
    let window: NSWindow
    let root = RootView()
    let tabs: TabManager
    private var rows: [UUID: TabRowView] = [:]
    let storage: Storage
    let prefs: Preferences
    private let sessionSaver = Debouncer()
    private var restoring = false

    var sidebar: SidebarView { root.sidebar }
    var addressField: NSTextField { root.sidebar.addressBar.field }

    init(dataStore: WKWebsiteDataStore, storage: Storage, downloads: DownloadManager? = nil, zoom: ZoomStore? = nil, prefs: Preferences = Preferences(), autosave: Bool) {
        self.prefs = prefs
        self.storage = storage
        tabs = TabManager(dataStore: dataStore, downloads: downloads, zoom: zoom, history: HistoryStore(storage: storage), pins: PinStore(storage: storage))
        window = LarchWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.title = "Larch"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.appearance = NSAppearance(named: .aqua)
        window.backgroundColor = Theme.panel
        window.minSize = NSSize(width: 640, height: 400)
        window.contentView = root
        window.delegate = self
        window.center()
        if autosave { window.setFrameAutosaveName("MainWindow") }

        addressField.delegate = self
        let fb = root.findBar
        fb.field.delegate = self
        fb.nextButton.target = self; fb.nextButton.action = #selector(findNext)
        fb.prevButton.target = self; fb.prevButton.action = #selector(findPrevious)
        fb.closeButton.target = self; fb.closeButton.action = #selector(closeFind)
        sidebar.backButton.target = self
        sidebar.backButton.action = #selector(goBack)
        sidebar.forwardButton.target = self
        sidebar.forwardButton.action = #selector(goForward)
        sidebar.reloadButton.target = self
        sidebar.reloadButton.action = #selector(reload)
        sidebar.newTabButton.target = self
        sidebar.newTabButton.action = #selector(showPalette)

        sidebar.downloadButton.target = self
        sidebar.downloadButton.action = #selector(downloadClicked)
        root.palette.provider = { [weak self] q, mode in
            guard let self else { return [] }
            if mode == .actions { return PaletteSearch.actionResults(for: q, controller: self) }
            return PaletteSearch.results(for: q, tabs: self.tabs.tabs, history: self.tabs.history,
                                         pins: self.tabs.pins.allTabs.filter { self.tabs.liveTab(forPin: $0.id) == nil })
        }
        root.palette.onPick = { [weak self] item in self?.pick(item) }
        root.palette.onDismiss = { [weak self] in self?.paletteDismissed() }
        tabs.downloads.onChange = { [weak self] in self?.sidebar.showDownload($0) }
        tabs.onOpenLittle = { [weak self] in self?.openLittle($0) }
        tabs.onStructureChange = { [weak self] in self?.rebuildRows() }
        tabs.pins.onChange = { [weak self] in self?.rebuildRows() }
        sidebar.onResolveDrop = { [weak self] dragged, over, f in self?.resolveDrop(dragged, over: over, fraction: f) }
        sidebar.setBackgroundMenu(makeBackgroundMenu())
        tabs.onActiveChange = { [weak self] in self?.activeChanged() }
        tabs.onTabChange = { [weak self] in self?.tabChanged($0) }
        (window as? LarchWindow)?.keyHandler = { [weak self] event in self?.switcher.handle(event) ?? false }
        root.onSidebarVisibilityChange = { [weak self] _ in self?.syncTrafficLights() }
        root.onCornerHover = { [weak self] in self?.cornerHover = $0; self?.syncTrafficLights() }
        root.sidebarWidth = prefs.sidebarWidth
        root.onSidebarWidthChange = { [weak self] in self?.prefs.sidebarWidth = $0 }
        syncTrafficLights(animated: false)
        restoreSession()
        window.makeKeyAndOrderFront(nil)
        focusAddress()
    }

    // MARK: 紅綠燈

    private var cornerHover = false

    /// 側邊欄顯示時一直顯示；隱藏時只有滑鼠在左上角感應區才顯示。
    func syncTrafficLights(animated: Bool = true) {
        (window as? LarchWindow)?.setTrafficLights(visible: root.sidebarVisible || cornerHover, animated: animated)
    }

    lazy var switcher = TabSwitcher(controller: self)

    func windowDidResignKey(_ notification: Notification) { switcher.resignKey() }

    func windowDidEnterFullScreen(_ notification: Notification) { syncTrafficLights(animated: false) }
    func windowDidExitFullScreen(_ notification: Notification) { syncTrafficLights(animated: false) }

    // MARK: Session

    private func restoreSession() {
        restoring = true
        defer { restoring = false }
        if let snap = SessionStore.load(storage) {
            var active: Tab?
            for (i, entry) in snap.tabs.enumerated() {
                // 釘選的 Tab 要對得上現存節點、且沒有別的 Tab 已綁定，否則當一般 Tab。
                let pinID = entry.pinID.flatMap(UUID.init(uuidString:)).flatMap { id in
                    tabs.pins.find(id)?.node.isFolder == false && tabs.liveTab(forPin: id) == nil ? id : nil
                }
                let tab = tabs.newTab(url: URL(string: entry.url), customTitle: entry.customTitle, activate: false, pinID: pinID)
                if let u = URL(string: entry.url) { tab.seedRemembered(url: u, title: entry.title, faviconPNG: entry.favicon) }
                if i == snap.active { active = tab }
            }
            if let active { tabs.select(active) }
        } else {
            tabs.newTab()
        }
    }

    private func scheduleSessionSave() {
        guard !restoring else { return }
        sessionSaver.schedule { [weak self] in self?.saveSession() }
    }

    private func saveSession() {
        storage.write(SessionStore.fileName, SessionStore.snapshot(of: tabs))
    }

    /// 結束前把尚未寫出的狀態存檔。
    func flushPersistence() {
        closeAllLittles()
        sessionSaver.flush { saveSession() }
        tabs.history?.flush()
        tabs.pins.flush()
    }

    // MARK: 同步畫面

    private func rebuildRows() {
        scheduleSessionSave()
        var live = Set(tabs.tabs.filter { $0.pinID == nil }.map(\.id))
        let visiblePins = tabs.pins.visible()
        live.formUnion(visiblePins.map(\.node.id))
        rows = rows.filter { live.contains($0.key) }
        folderRows = folderRows.filter { live.contains($0.key) }
        var ordered: [NSView] = []
        for (node, depth) in visiblePins {
            if node.isFolder {
                let row = folderRows[node.id] ?? makeFolderRow(node, depth: depth)
                row.update()
                ordered.append(row)
            } else {
                let liveTab = tabs.liveTab(forPin: node.id)
                // 層級或綁定的 Tab 變了就重建這一列（depth 是 init 參數）。
                var row = rows[node.id]
                if row == nil || row!.depth != depth { row = makePinRow(node, depth: depth) }
                row!.tab = liveTab
                row!.isActive = liveTab != nil && liveTab === tabs.activeTab
                row!.update()
                ordered.append(row!)
            }
        }
        let hasRegular = tabs.tabs.contains { $0.pinID == nil }
        ordered.append(DividerRowView(onClear: hasRegular ? { [weak self] in self?.closeAllRegularTabs() } : nil))
        var handledSplit = Set<UUID>()
        for tab in tabs.tabs where tab.pinID == nil {
            if handledSplit.contains(tab.id) { continue }
            let row = rows[tab.id] ?? makeRow(tab)
            row.isActive = tab === tabs.activeTab
            if let partner = tab.splitPartner {
                // Split View 配對：兩個一般 Tab 並排顯示成一列，左右順序跟卡片一致（依 tabs 清單順序）。
                let partnerRow = rows[partner.id] ?? makeRow(partner)
                partnerRow.isActive = partner === tabs.activeTab
                handledSplit.insert(partner.id)
                let tabIsLeft = (tabs.tabs.firstIndex { $0 === tab } ?? 0) < (tabs.tabs.firstIndex { $0 === partner } ?? 0)
                ordered.append(SplitPairRowView(left: tabIsLeft ? row : partnerRow, right: tabIsLeft ? partnerRow : row))
            } else {
                ordered.append(row)
            }
        }
        sidebar.setRows(ordered)
        selection.formIntersection(live)
        applySelection()
    }

    // MARK: 多選（⌘+點擊）→ 收進資料夾

    /// 多選中的列（rows 的 key：釘選節點 id 或一般 Tab id）。
    private(set) var selection = Set<UUID>()
    private var selectionAnchor: UUID?

    private var allRowViews: [TabRowView] { Array(rows.values) }

    private func applySelection() {
        for r in allRowViews {
            let on = r.selectionID.map(selection.contains) ?? false
            r.isSelected = on
            r.isInMultiSelection = on && selection.count >= 2
        }
    }

    func selectForSmoke(_ ids: Set<UUID>) { selection = ids; applySelection() }

    func clearSelection() {
        guard !selection.isEmpty else { return }
        selection.removeAll()
        applySelection()
    }

    /// Shift+點擊：從錨點（上次點的列，沒有就用目前 Tab）到這一列，依側邊欄順序全選。
    func rangeSelect(_ row: TabRowView) {
        guard let id = row.selectionID else { return }
        let ordered = sidebar.rowViews.compactMap { $0.selectionID }
        let anchor = selection.isEmpty ? tabs.activeTab.map { $0.pinID ?? $0.id } : (selectionAnchor ?? tabs.activeTab.map { $0.pinID ?? $0.id })
        guard let anchor, let a = ordered.firstIndex(of: anchor), let b = ordered.firstIndex(of: id) else {
            toggleSelect(row)
            return
        }
        selection = Set(ordered[min(a, b)...max(a, b)])
        selectionAnchor = anchor
        applySelection()
    }

    private func toggleSelect(_ row: TabRowView) {
        guard let id = row.selectionID else { return }
        selectionAnchor = id
        // 第一次 ⌘+點擊時，把目前的 Tab 一併納入（它本來就是被選取的那列）。
        if selection.isEmpty, let cur = tabs.activeTab, let curID = cur.pinID ?? Optional(cur.id), curID != id { selection.insert(curID) }
        if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        applySelection()
    }

    /// 多選項目（依側邊欄順序：釘選區在前、一般 Tab 在後）。
    private func selectedItems() -> (tabs: [Tab], pins: [PinNode]) {
        let pinNodes = tabs.pins.visible().map(\.node).filter { !$0.isFolder && selection.contains($0.id) }
        let regular = tabs.tabs.filter { $0.pinID == nil && selection.contains($0.id) }
        return (regular, pinNodes)
    }

    @discardableResult
    func groupSelectionIntoFolder() -> PinNode? {
        let items = selectedItems()
        guard !items.tabs.isEmpty || !items.pins.isEmpty else { return nil }
        if !root.sidebarVisible { root.sidebarVisible = true }
        selection.removeAll()
        guard let folder = tabs.groupIntoNewFolder(tabs: items.tabs, pinNodes: items.pins) else { applySelection(); return nil }
        applySelection()
        beginRename(folder.id)
        return folder
    }

    func finishRenameForSmoke(_ id: UUID) { folderRows[id]?.finishRename(commit: false) }

    /// 把多選項目移進既有資料夾並展開它。
    @discardableResult
    func moveSelection(toFolder folderID: UUID) -> Int {
        let items = selectedItems()
        selection.removeAll()
        let n = tabs.moveIntoFolder(tabs: items.tabs, pinNodes: items.pins, folder: folderID)
        if n > 0 { tabs.pins.setExpanded(folderID, true) }
        applySelection()
        return n
    }

    @objc private func moveSelectionToFolderClicked(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID { moveSelection(toFolder: id) }
    }

    @objc private func groupSelectionClicked(_ sender: NSMenuItem?) { groupSelectionIntoFolder() }

    @objc private func closeSelectionClicked(_ sender: NSMenuItem?) {
        let items = selectedItems()
        selection.removeAll()
        let live = items.tabs + items.pins.compactMap { tabs.liveTab(forPin: $0.id) }
        for t in live { tabs.close(t) }
        applySelection()
    }

    private var folderRows: [UUID: FolderRowView] = [:]

    private func makeRow(_ tab: Tab) -> TabRowView {
        let row = TabRowView(tab: tab)
        wire(row)
        rows[tab.id] = row
        return row
    }

    private func makePinRow(_ node: PinNode, depth: Int) -> TabRowView {
        let row = TabRowView(tab: tabs.liveTab(forPin: node.id), pin: node, depth: depth)
        wire(row)
        rows[node.id] = row
        return row
    }

    private func wire(_ row: TabRowView) {
        row.onSelect = { [weak self] row in
            guard let self else { return }
            self.clearSelection()
            if let pin = row.pin { self.tabs.activatePin(pin) } else if let tab = row.tab { self.tabs.select(tab) }
        }
        row.onToggleSelect = { [weak self] row in self?.toggleSelect(row) }
        row.onRangeSelect = { [weak self] row in self?.rangeSelect(row) }
        row.onClose = { [weak self] row in
            if let tab = row.tab { self?.tabs.close(tab) } else if let pin = row.pin, let self { self.tabs.unpin(pin) }
        }
        row.onRename = { [weak self] row, text in
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let tab = row.tab { tab.customTitle = t.isEmpty ? nil : t }
            if let pin = row.pin { self?.tabs.pins.rename(pin.id, to: t); row.update() }
        }
        row.onMenu = { [weak self] row in self?.menu(for: row) }
    }

    private func makeFolderRow(_ node: PinNode, depth: Int) -> FolderRowView {
        let row = FolderRowView(node: node, depth: depth)
        row.onToggle = { [weak self] node in self?.tabs.pins.setExpanded(node.id, !node.expanded) }
        row.onRename = { [weak self] node, text in self?.tabs.pins.rename(node.id, to: text) }
        row.onMenu = { [weak self] row in self?.menu(for: row) }
        row.liveTabCount = { [weak self] node in self?.liveTabs(in: node).count ?? 0 }
        row.onCloseAll = { [weak self] node in self?.closeTabs(in: node) }
        folderRows[node.id] = row
        return row
    }

    // MARK: 釘選與資料夾的操作

    private func menuItem(_ title: String, _ sel: Selector, id: UUID? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        item.target = self
        item.representedObject = id
        return item
    }

    private func menu(for row: TabRowView) -> NSMenu {
        let m = NSMenu()
        if selection.count >= 2, let id = row.selectionID, selection.contains(id) {
            m.addItem(menuItem("Move \(selection.count) Tabs to New Folder", #selector(groupSelectionClicked(_:))))
            var folders: [(PinNode, Int)] = []
            func walk(_ nodes: [PinNode], _ depth: Int) {
                for n in nodes where n.isFolder { folders.append((n, depth)); walk(n.children, depth + 1) }
            }
            walk(tabs.pins.roots, 0)
            if !folders.isEmpty {
                let sub = NSMenu()
                for (n, depth) in folders {
                    sub.addItem(menuItem(String(repeating: "    ", count: depth) + n.title, #selector(moveSelectionToFolderClicked(_:)), id: n.id))
                }
                let parent = NSMenuItem(title: "Move \(selection.count) Tabs to Folder", action: nil, keyEquivalent: "")
                parent.submenu = sub
                m.addItem(parent)
            }
            m.addItem(menuItem("Close \(selection.count) Tabs", #selector(closeSelectionClicked(_:))))
            return m
        }
        if let pin = row.pin {
            m.addItem(menuItem("Unpin", #selector(unpinClicked(_:)), id: pin.id))
            m.addItem(menuItem("Rename", #selector(renameClicked(_:)), id: pin.id))
            if let live = row.tab {
                let away = tabs.isAwayFromPin(live)
                let sub = NSMenu()
                sub.autoenablesItems = false
                let replace = menuItem("Replace Pinned URL with Current", #selector(replacePinnedURLClicked(_:)), id: pin.id)
                let back = menuItem("Back to Pinned URL", #selector(backToPinnedURLClicked(_:)), id: pin.id)
                replace.isEnabled = away
                back.isEnabled = away
                sub.addItem(replace)
                sub.addItem(back)
                let parent = NSMenuItem(title: "Edit Pinned Page", action: nil, keyEquivalent: "")
                parent.submenu = sub
                m.addItem(parent)
                m.addItem(menuItem("Close Tab", #selector(closeRowClicked(_:)), id: pin.id))
            }
        } else if let tab = row.tab {
            m.addItem(menuItem("Pin Tab", #selector(pinTabClicked(_:)), id: tab.id))
            m.addItem(menuItem("Rename", #selector(renameClicked(_:)), id: tab.id))
            m.addItem(menuItem("Close Tab", #selector(closeRowClicked(_:)), id: tab.id))
        }
        m.addItem(.separator())
        m.addItem(menuItem("New Folder", #selector(newFolderClicked(_:))))
        return m
    }

    /// 資料夾底下（含子資料夾）目前開著的 Tab。
    func liveTabs(in folder: PinNode) -> [Tab] {
        var out: [Tab] = []
        func walk(_ nodes: [PinNode]) {
            for n in nodes {
                if n.isFolder { walk(n.children) } else if let t = tabs.liveTab(forPin: n.id) { out.append(t) }
            }
        }
        walk(folder.children)
        return out
    }

    /// 關閉資料夾底下所有開著的 Tab；釘選節點保留（變灰），與單列的關閉一致。
    func closeTabs(in folder: PinNode) {
        for t in liveTabs(in: folder) { tabs.close(t) }
    }

    @objc private func closeFolderTabsClicked(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID, let n = tabs.pins.find(id)?.node { closeTabs(in: n) }
    }

    private func menu(for row: FolderRowView) -> NSMenu {
        let m = NSMenu()
        if !liveTabs(in: row.node).isEmpty {
            m.addItem(menuItem("Close All Tabs in Folder", #selector(closeFolderTabsClicked(_:)), id: row.node.id))
            m.addItem(.separator())
        }
        m.addItem(menuItem("Rename", #selector(renameClicked(_:)), id: row.node.id))
        m.addItem(menuItem("New Folder Inside", #selector(newFolderClicked(_:)), id: row.node.id))
        m.addItem(.separator())
        m.addItem(menuItem("Delete Folder (Keep Contents)", #selector(deleteFolderClicked(_:)), id: row.node.id))
        return m
    }

    private func makeBackgroundMenu() -> NSMenu {
        let m = NSMenu()
        m.addItem(menuItem("New Folder", #selector(newFolderClicked(_:))))
        return m
    }

    private func tab(withID id: UUID) -> Tab? { tabs.tabs.first { $0.id == id } }

    @objc private func pinTabClicked(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID, let t = tab(withID: id) { tabs.pin(t) }
    }

    @objc private func unpinClicked(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID, let n = tabs.pins.find(id)?.node { tabs.unpin(n) }
    }

    @objc private func replacePinnedURLClicked(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID, let t = tabs.liveTab(forPin: id) { tabs.replacePinnedURL(with: t) }
    }

    @objc private func backToPinnedURLClicked(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID, let t = tabs.liveTab(forPin: id) { tabs.backToPinnedURL(t) }
    }

    /// 目前 Tab 是釘選的且已離開釘選頁（Command Palette 動作的可用條件）。
    var activeTabAwayFromPin: Bool { tabs.activeTab.map(tabs.isAwayFromPin) ?? false }

    func replacePinnedURLAction() { if let t = tabs.activeTab { tabs.replacePinnedURL(with: t) } }
    func backToPinnedURLAction() { if let t = tabs.activeTab { tabs.backToPinnedURL(t) } }

    @objc private func closeRowClicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        if let t = tab(withID: id) ?? tabs.liveTab(forPin: id) { tabs.close(t) }
    }

    @objc private func renameClicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        beginRename(id)
    }

    @objc private func deleteFolderClicked(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID { tabs.pins.deleteFolder(id) }
    }

    @objc private func newFolderClicked(_ sender: NSMenuItem?) {
        _ = newFolder(inside: sender?.representedObject as? UUID)
    }

    /// 新資料夾（預設在最上層末尾）並進入改名。
    @discardableResult
    func newFolder(inside parent: UUID? = nil) -> PinNode {
        if !root.sidebarVisible { root.sidebarVisible = true }
        let node = tabs.pins.addFolder(parent: parent)
        beginRename(node.id)
        return node
    }

    @objc func newFolderAction() { newFolder() }

    @objc func togglePinAction() {
        if let tab = tabs.activeTab { tabs.togglePin(tab) }
    }

    private func beginRename(_ id: UUID) {
        if let r = folderRows[id] { r.beginRename() } else if let r = rows[id] ?? rows.values.first(where: { $0.tab?.id == id }) { r.beginRename() }
    }

    // MARK: 拖曳

    enum DropDest { case pins(parent: UUID?, index: Int), regular(before: UUID?), split(UUID) }

    /// 依被拖的東西與游標位置算出落點。nil = 不能放。
    func resolveDrop(_ dragged: SidebarItem, over: SidebarItem?, fraction f: CGFloat) -> DropPlan? {
        let pins = tabs.pins
        let regular = tabs.tabs.filter { $0.pinID == nil }
        var draggedFolder: PinNode?
        if case .pin(let id) = dragged, let n = pins.find(id)?.node, n.isFolder { draggedFolder = n }
        func pinsDest(parent: UUID?, index: Int, _ ind: DropPlan.Indicator) -> DropPlan? {
            if let df = draggedFolder, let parent, parent == df.id || pins.isDescendant(parent, of: df.id) { return nil }
            let d = DropDest.pins(parent: parent, index: index)
            return DropPlan(indicator: ind) { [weak self] in self?.execute(dragged, d) }
        }
        func regularDest(before: UUID?, _ ind: DropPlan.Indicator) -> DropPlan? {
            guard draggedFolder == nil else { return nil }
            let d = DropDest.regular(before: before)
            return DropPlan(indicator: ind) { [weak self] in self?.execute(dragged, d) }
        }
        switch over {
        case nil:
            return draggedFolder != nil ? pinsDest(parent: nil, index: pins.roots.count, .after) : regularDest(before: nil, .after)
        case .divider?:
            if case .tab = dragged { return pinsDest(parent: nil, index: pins.roots.count, .into) }
            if draggedFolder != nil { return pinsDest(parent: nil, index: pins.roots.count, .into) }
            return regularDest(before: regular.first?.id, .into)
        case .pin(let id)?:
            guard let loc = pins.find(id) else { return nil }
            let parentID = loc.parent?.id
            if loc.node.isFolder {
                if f < 0.25 { return pinsDest(parent: parentID, index: loc.index, .before) }
                if f > 0.75, !loc.node.expanded || loc.node.children.isEmpty { return pinsDest(parent: parentID, index: loc.index + 1, .after) }
                return pinsDest(parent: id, index: 0, .into)
            }
            return f < 0.5 ? pinsDest(parent: parentID, index: loc.index, .before) : pinsDest(parent: parentID, index: loc.index + 1, .after)
        case .tab(let id)?:
            guard let i = regular.firstIndex(where: { $0.id == id }) else { return nil }
            // 另一個一般 Tab 拖到中間（25%~75%）→ 並排顯示（Split View），兩側維持原本的重排行為。
            if case .tab(let draggedID) = dragged, draggedID != id, !isMultiDrag(dragged), f >= 0.25, f <= 0.75 {
                return DropPlan(indicator: .into) { [weak self] in self?.execute(dragged, .split(id)) }
            }
            if f < 0.5 { return regularDest(before: id, .before) }
            return regularDest(before: i + 1 < regular.count ? regular[i + 1].id : nil, .after)
        }
    }

    private func isMultiDrag(_ dragged: SidebarItem) -> Bool {
        switch dragged {
        case .tab(let id), .pin(let id): return selection.count >= 2 && selection.contains(id)
        case .divider: return false
        }
    }

    /// 拖曳的列在多選中時，整批一起放（只支援放進釘選區 / 重排一般區；並排不適用）。
    private func executeSelection(_ dest: DropDest) -> Bool {
        let items = selectedItems()
        switch dest {
        case .pins(let parent, let index):
            selection.removeAll()
            var idx = index
            for node in items.pins where pins_move(node.id, parent, idx) { idx = (tabs.pins.find(node.id)?.index ?? idx) + 1 }
            for t in items.tabs {
                if let n = tabs.pin(t, parent: parent, index: idx) { idx = (tabs.pins.find(n.id)?.index ?? idx) + 1 }
            }
            if let parent { tabs.pins.setExpanded(parent, true) }
            applySelection()
            return true
        case .regular(let before):
            let regular = tabs.tabs.filter { $0.pinID == nil }
            var target = before
            if let b = target, selection.contains(b), let i = regular.firstIndex(where: { $0.id == b }) {
                target = regular[(i + 1)...].first { !selection.contains($0.id) }?.id
            }
            selection.removeAll()
            for node in items.pins { execute(.pin(node.id), .regular(before: target)) }
            for t in items.tabs { execute(.tab(t.id), .regular(before: target)) }
            applySelection()
            return true
        case .split:
            return false
        }
    }

    private func pins_move(_ id: UUID, _ parent: UUID?, _ index: Int) -> Bool {
        tabs.pins.move(id, toParent: parent, index: index)
    }

    func execute(_ dragged: SidebarItem, _ dest: DropDest) {
        if isMultiDrag(dragged), executeSelection(dest) { return }
        switch (dragged, dest) {
        case (.tab(let id), .pins(let parent, let index)):
            if let t = tab(withID: id) { tabs.pin(t, parent: parent, index: index) }
        case (.tab(let id), .regular(let before)):
            if let t = tab(withID: id) { tabs.moveTab(t, before: before.flatMap(tab(withID:))) }
        case (.pin(let id), .pins(let parent, let index)):
            tabs.pins.move(id, toParent: parent, index: index)
        case (.pin(let id), .regular(let before)):
            guard let node = tabs.pins.find(id)?.node, !node.isFolder else { return }
            let target = before.flatMap(tab(withID:))
            if let live = tabs.liveTab(forPin: id) {
                tabs.unpin(node)
                tabs.moveTab(live, before: target)
            } else if let url = node.url.flatMap(URL.init(string:)) {
                // 灰色的釘選拖到一般區：以該網址開成一般 Tab。
                tabs.unpin(node)
                let t = tabs.newTab(url: url, activate: false)
                tabs.moveTab(t, before: target)
            }
        case (.tab(let id), .split(let targetID)):
            if let a = tab(withID: id), let b = tab(withID: targetID) { tabs.split(a, with: b) }
        default: break
        }
    }

    private func activeChanged() {
        closeFind()
        scheduleSessionSave()
        let partner = tabs.activeTab?.splitPartner
        for tab in tabs.tabs { rows[tab.pinID ?? tab.id]?.isActive = tab === tabs.activeTab || tab === partner }
        if let tab = tabs.activeTab {
            if let partner {
                // 左右順序依一般 Tab 清單的順序，與誰是「目前 Tab」無關，切換到另一半時畫面不會跳動。
                let order = tabs.tabs
                let tabIsLeft = (order.firstIndex { $0 === tab } ?? 0) < (order.firstIndex { $0 === partner } ?? 0)
                let (left, right) = tabIsLeft ? (tab, partner) : (partner, tab)
                root.card.showSplit(left.webView, right.webView) { [weak self] in self?.exitSplitView() }
            } else {
                root.card.show(tab.webView)
            }
            syncToolbar(tab)
            syncLoading(tab, animated: false)
            window.title = tab.displayTitle
        } else {
            root.card.showEmpty()
            sidebar.backButton.isEnabled = false
            sidebar.forwardButton.isEnabled = false
            if addressField.currentEditor() == nil { addressField.stringValue = "" }
            root.card.loadingBar.update(loading: false, progress: 0, animated: false)
            sidebar.setLoading(false)
            window.title = "Larch"
        }
        if tabs.activeTab == nil {
            // 空畫面：不搶焦點
        } else if tabs.activeTab?.url == nil { focusAddress() } else if window.firstResponder === addressField.currentEditor() {
            window.makeFirstResponder(tabs.activeTab?.webView)
        }
    }

    private func tabChanged(_ tab: Tab) {
        scheduleSessionSave()
        rows[tab.pinID ?? tab.id]?.update()
        let faviconPNG = tab.faviconPNG
        if let pid = tab.pinID {
            let hasTitle = tab.customTitle?.isEmpty == false || !tab.pageTitle.isEmpty
            tabs.pins.remember(pid, title: hasTitle ? tab.displayTitle : nil, favicon: faviconPNG, at: tab.displayURL)
        }
        if let png = faviconPNG, let url = tab.url, InputNormalizer.isHTTP(url) {
            tabs.history?.updateFavicon(url: url, favicon: png)
        }
        if tab === tabs.activeTab {
            syncToolbar(tab)
            syncLoading(tab)
            window.title = tab.displayTitle
        }
    }

    /// 進度條與重新整理/停止按鈕只反映目前選中的 Tab。
    private func syncLoading(_ tab: Tab, animated: Bool = true) {
        root.card.loadingBar.update(loading: tab.isLoading, progress: tab.webView.estimatedProgress, animated: animated)
        sidebar.setLoading(tab.isLoading)
    }

    private func syncToolbar(_ tab: Tab) {
        sidebar.backButton.isEnabled = tab.webView.canGoBack
        sidebar.forwardButton.isEnabled = tab.webView.canGoForward
        if addressField.currentEditor() == nil {
            addressField.stringValue = tab.displayURL?.absoluteString ?? ""
        }
    }

    // MARK: 動作

    // MARK: 尋找與縮放

    let findSpotlight = FindSpotlightView()
    private weak var findWebView: WKWebView?

    @objc func showFind() {
        root.findBar.isHidden = false
        window.makeFirstResponder(root.findBar.field)
        root.findBar.field.currentEditor()?.selectAll(nil)
    }

    @objc func closeFind() {
        guard !root.findBar.isHidden else { return }
        root.findBar.isHidden = true
        root.findBar.status.stringValue = ""
        findSpotlight.dismiss()
        // 切換 Tab 時也會走到這裡，要清的是做過尋找的那一頁，不一定是目前的。
        if let web = findWebView { FindHighlight.clear(in: web) }
        findWebView = nil
        if root.findBar.field.currentEditor() != nil { window.makeFirstResponder(tabs.activeTab?.webView) }
    }

    @objc func findNext() { Task { await find(backwards: false) } }
    @objc func findPrevious() { Task { await find(backwards: true) } }
    @objc func findMenuNext() { if root.findBar.isHidden { showFind() } else { findNext() } }
    @objc func findMenuPrevious() { if root.findBar.isHidden { showFind() } else { findPrevious() } }

    /// 在目前網頁找字，回傳是否找到（會捲動並反白）。
    @discardableResult
    func find(_ text: String? = nil, backwards: Bool) async -> Bool {
        let query = text ?? root.findBar.field.stringValue
        guard let web = tabs.activeTab?.webView, !query.isEmpty else {
            root.findBar.status.stringValue = ""
            return false
        }
        let config = WKFindConfiguration()
        config.backwards = backwards
        config.wraps = true
        config.caseSensitive = false
        let found = (try? await web.find(query, configuration: config))?.matchFound ?? false
        root.findBar.status.stringValue = found ? "" : "No matches"
        guard found else {
            findSpotlight.dismiss()
            return false
        }
        findWebView = web
        let rect = await FindHighlight.mark(in: web)
        // 等待期間尋找列可能已關閉或切了 Tab。
        if root.findBar.isHidden || tabs.activeTab?.webView !== web {
            FindHighlight.clear(in: web)
        } else if let rect {
            findSpotlight.show(web.convert(rect, to: root.card), in: root.card)
        } else {
            findSpotlight.dismiss()
        }
        return found
    }

    func zoom(direction: Int) {
        guard let tab = targetTab, let host = tab.url?.host, InputNormalizer.isHTTP(tab.url) else { return }
        let next = direction == 0 ? 1 : tabs.zoom.step(from: tab.webView.pageZoom, direction: direction)
        tabs.zoom.set(next, for: host)
        for other in tabs.tabs where other.url?.host?.lowercased() == host.lowercased() { other.webView.pageZoom = next }
        tab.webView.pageZoom = next // Little 的 Tab 不在 tabs 清單裡
    }

    @objc func zoomIn() { zoom(direction: 1) }
    @objc func zoomOut() { zoom(direction: -1) }
    @objc func zoomReset() { zoom(direction: 0) }

    @objc func downloadClicked() {
        tabs.downloads.revealLatest()
        if case .finished? = tabs.downloads.latest?.state { tabs.downloads.dismiss() }
    }

    @objc func newTab() {
        tabs.newTab()
    }

    // MARK: 命令列覆蓋層

    private weak var paletteReturnFocus: NSResponder?

    /// ⌘T / New Tab 按鈕：叫出搜尋 + 開新 Tab 的覆蓋層（已開啟時重新全選輸入）。
    @objc func showPalette() { openPalette(prefill: nil) }

    /// ⌘L：同一個覆蓋層，但結果在目前的 Tab 導航（不開新 Tab）；預填目前網址並全選。
    @objc func showAddressPalette() {
        openPalette(prefill: tabs.activeTab?.displayURL?.absoluteString, navigatesCurrentTab: true)
    }

    /// 這次覆蓋層的「開啟 / 搜尋」與歷史是否在目前 Tab 導航（⌘L）而不是開新 Tab（⌘T）。
    private(set) var paletteNavigatesCurrentTab = false

    func openPalette(prefill: String?, navigatesCurrentTab: Bool = false) {
        paletteNavigatesCurrentTab = navigatesCurrentTab
        root.palette.placeholder = navigatesCurrentTab ? "Search or enter address (current tab)" : "Search or enter address (new tab)"
        if !root.palette.isOpen {
            let r = window.firstResponder
            paletteReturnFocus = (r as? NSTextView)?.delegate as? NSResponder ?? r
        }
        root.palette.present()
        if let prefill, !prefill.isEmpty {
            root.palette.field.stringValue = prefill
            if navigatesCurrentTab {
                root.palette.field.currentEditor()?.selectAll(nil)
            } else {
                root.palette.field.currentEditor()?.selectedRange = NSRange(location: (prefill as NSString).length, length: 0)
            }
            root.palette.refresh()
        }
    }

    private func pick(_ item: PaletteItem) {
        switch item.action {
        case .open(let url):
            if paletteNavigatesCurrentTab, let tab = tabs.activeTab { tab.load(url) } else { tabs.newTab(url: url) }
        case .switchTab(let tab): tabs.select(tab)
        case .activatePin(let id): if let n = tabs.pins.find(id)?.node { tabs.activatePin(n) }
        case .runAction(let id):
            // 動作自己決定焦點（改名、尋找、再開覆蓋層等），這裡不強制交給網頁。
            if let a = PaletteActions.find(id), a.isAvailable(self) { a.run(self) }
            return
        }
        window.makeFirstResponder(tabs.activeTab?.webView)
    }

    /// 取消時把焦點還給原本的位置；選取後由 pick 把焦點交給網頁。
    private func paletteDismissed() {
        if let r = paletteReturnFocus, window.firstResponder === root.palette.field.currentEditor() || window.firstResponder === window {
            window.makeFirstResponder(r)
        }
        if window.firstResponder === window || window.firstResponder == nil { window.makeFirstResponder(tabs.activeTab?.webView) }
    }

    // MARK: 動作表用的操作（與選單共用）

    /// 空白 Tab，接著叫出覆蓋層輸入網址（在這個新 Tab 導航）。
    /// 動作「Switch to Previous Tab」：切到最近使用的上一個 Tab。
    func switchToPreviousTab() {
        let mru = tabs.mruTabs
        if mru.count >= 2 { tabs.select(mru[1]); window.makeFirstResponder(mru[1].webView) }
    }

    func newBlankTab() {
        tabs.newTab()
        showAddressPalette()
    }

    /// 除了目前 Tab 以外的一般（未釘選）Tab。
    func otherRegularTabs() -> [Tab] { tabs.tabs.filter { $0 !== tabs.activeTab && $0.pinID == nil } }

    /// 關閉所有一般（未釘選）Tab，含目前這個；釘選的不動。
    func closeAllRegularTabs() {
        for t in tabs.tabs where t.pinID == nil { tabs.close(t) }
    }

    func closeOtherTabs() {
        for t in otherRegularTabs() { tabs.close(t) }
    }

    /// 動作「Exit Split View」：目前 Tab 回到單一畫面。
    func exitSplitView() {
        if let tab = tabs.activeTab { tabs.unsplit(tab) }
    }

    @objc func selectPreviousTab() { tabs.selectAdjacent(offset: -1) }
    @objc func selectNextTab() { tabs.selectAdjacent(offset: 1) }

    @objc func duplicateTab() {
        guard let tab = tabs.activeTab, let url = tab.displayURL, InputNormalizer.isHTTP(url) else { return }
        tabs.newTab(url: url, customTitle: tab.pinID == nil ? tab.customTitle : nil, after: tab)
    }

    @objc func copyURLAsMarkdown() {
        guard let tab = targetTab, let url = tab.displayURL?.absoluteString else { return }
        let title = tab.displayTitle.replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("[\(title)](\(url))", forType: .string)
    }

    func renameActiveTab() {
        guard let tab = tabs.activeTab else { return }
        if !root.sidebarVisible { root.sidebarVisible = true }
        root.layoutSubtreeIfNeeded()
        beginRename(tab.pinID ?? tab.id)
    }

    /// 開 Web Inspector 需要 WebKit 的私有介面；取不到就不提供這個動作。
    var canOpenInspector: Bool {
        guard let wv = tabs.activeTab?.webView, wv.isInspectable, wv.responds(to: NSSelectorFromString("_inspector")),
              let insp = wv.value(forKey: "_inspector") as? NSObject else { return false }
        return insp.responds(to: NSSelectorFromString("show"))
    }

    func openInspector() {
        guard canOpenInspector, let insp = tabs.activeTab?.webView.value(forKey: "_inspector") as? NSObject else { return }
        insp.perform(NSSelectorFromString("show"))
    }

    @objc func closeCurrentTab() {
        // 輔助視窗（Little、History、Task Manager…）為 key window 時，⌘W 只關它本身，絕不動主視窗的 Tab。
        if let aux = keyAuxiliary { aux.close(); return }
        if let tab = tabs.activeTab { tabs.close(tab); return }
        // 沒有 Tab（空畫面）：仿 Arc，⌘W 問是否退出。
        requestQuit()
    }

    /// ⌘Q 與空畫面 ⌘W：跳出「Quit Larch?」確認；已選「不再詢問」就直接退出；確認層已開著再要求一次視同確認。
    @objc func requestQuit() {
        if root.quitConfirm.isOpen { root.quitConfirm.quit(); return }
        guard prefs.confirmQuitOnEmpty else { Self.quitApp(); return }
        if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
        let returnFocus = window.firstResponder
        root.quitConfirm.onQuit = { Self.quitApp() }
        root.quitConfirm.onQuitAndNeverAsk = { [weak self] in self?.prefs.confirmQuitOnEmpty = false; Self.quitApp() }
        root.quitConfirm.onCancel = { [weak self] in self?.window.makeFirstResponder(returnFocus) }
        root.quitConfirm.present()
    }

    /// 退出 app；測試可替換，避免真的結束 smoke 程序。
    static var quitApp: @MainActor () -> Void = { NSApp.terminate(nil) }

    /// 所有獨立於主視窗的輔助視窗。新增獨立視窗時加在這裡（並實作 `AuxiliaryWindow`）。
    var auxiliaryWindows: [any AuxiliaryWindow] {
        var all: [any AuxiliaryWindow] = []
        if let historyWindow { all.append(historyWindow) }
        if let taskManagerWindow { all.append(taskManagerWindow) }
        return all + littles
    }

    /// 目前是 key window 的輔助視窗；沒有代表主視窗（或無）為 key。
    var keyAuxiliary: (any AuxiliaryWindow)? { auxiliaryWindows.first { $0.auxWindow?.isKeyWindow == true } }

    /// 外部要求開啟（預設瀏覽器的連結、.html 檔）。http(s) 連結依設定在 Little 視窗開啟（預設）或新 Tab；
    /// 都不取代現有分頁。.html 檔一律新 Tab。若目前只有一個全新的空白 Tab（冷啟動），就直接用它，不多開空白 Tab。
    func openExternal(_ urls: [URL]) {
        for url in urls {
            if InputNormalizer.isHTTP(url) {
                if prefs.externalLinksInLittle { openLittle(url) } else { openInNewTab(url) }
            } else if url.isFileURL, ["html", "htm"].contains(url.pathExtension.lowercased()) {
                (pristineBlankTab() ?? tabs.newTab()).loadFile(url)
            }
        }
        if littles.isEmpty { window.makeKeyAndOrderFront(nil) }
    }

    /// 新 Tab 開網址；若只有一個全新的空白 Tab 則重用它。
    @discardableResult
    func openInNewTab(_ url: URL) -> Tab {
        if let blank = pristineBlankTab() { blank.load(url); return blank }
        return tabs.newTab(url: url)
    }

    /// 唯一的 Tab 且從未載入任何網址（剛啟動的空白 Tab）。
    private func pristineBlankTab() -> Tab? {
        guard tabs.tabs.count == 1, let t = tabs.tabs.first, t.pinID == nil, t.displayURL == nil, t.customTitle == nil else { return nil }
        return t
    }

    // MARK: Little 視窗

    private(set) var littles: [LittleWindowController] = []
    private var lastLittle: (url: URL, at: Date)?

    /// 開 Little 視窗（可同時多個）。只接受 http(s)；同一個網址 300ms 內重複開啟忽略。
    @discardableResult
    func openLittle(_ url: URL) -> LittleWindowController? {
        guard InputNormalizer.isHTTP(url) else { return nil }
        if let last = lastLittle, last.url == url, Date().timeIntervalSince(last.at) < 0.3 { return nil }
        lastLittle = (url, Date())
        let tab = tabs.makeTab()
        let little = LittleWindowController(tab: tab, prefs: prefs, near: window.isVisible ? window.frame : nil, cascade: littles.count)
        little.history = { [weak self] in self?.tabs.history }
        little.onAddToTabs = { [weak self] tab in
            guard let self else { return }
            self.tabs.adopt(tab)
            self.window.makeKeyAndOrderFront(nil)
        }
        little.onClosed = { [weak self] l in
            guard let self else { return }
            self.littles.removeAll { $0 === l }
            // 關閉 Little 後焦點回到主視窗（搬進 Tabs 時 adopt 已處理）。
            if !self.window.isMiniaturized { self.window.makeKeyAndOrderFront(nil) }
        }
        littles.append(little)
        tab.load(url)
        return little
    }

    /// 動作「Open in Little Window」：以目前 Tab 的網址開一個 Little 視窗。
    func openActiveTabInLittle() {
        if let url = tabs.activeTab?.displayURL { openLittle(url) }
    }

    /// 目前是 key window 的 Little（選單動作依 key window 決定作用對象）。
    var keyLittle: LittleWindowController? { littles.first { $0.window.isKeyWindow } }

    /// 選單動作的目標頁面：Little 為 key window 時是它的頁面，否則是主視窗目前的 Tab。
    var targetTab: Tab? { keyLittle?.tab ?? tabs.activeTab }

    func closeAllLittles() {
        for l in littles { l.close() }
    }

    @objc func restoreTab() {
        tabs.restoreLast()
    }

    // MARK: History 視窗

    private(set) var historyWindow: HistoryWindowController?

    enum HistoryClearRange { case lastHour, today, all }

    /// 清除歷史前的確認（範圍 + 是否清除）；取消回傳 nil。測試可替換，避免真的彈出模態對話框。
    static var clearHistoryPrompt: @MainActor () -> HistoryClearRange? = {
        let alert = NSAlert()
        alert.messageText = "Clear History"
        alert.informativeText = "This removes browsing history. It can't be undone."
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        popup.addItems(withTitles: ["Last Hour", "Today", "All Time"])
        popup.selectItem(at: 2)
        alert.accessoryView = popup
        alert.addButton(withTitle: "Clear History")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        switch popup.indexOfSelectedItem {
        case 0: return .lastHour
        case 1: return .today
        default: return .all
        }
    }

    @objc func showHistory() {
        guard let history = tabs.history else { return }
        let hw = historyWindow ?? makeHistoryWindow(history)
        hw.show()
    }

    private func makeHistoryWindow(_ history: HistoryStore) -> HistoryWindowController {
        let hw = HistoryWindowController(store: history)
        hw.onOpen = { [weak self] url in self?.openInNewTab(url) }
        hw.onClearRequested = { [weak self] in self?.confirmClearHistory() }
        historyWindow = hw
        return hw
    }

    @objc func confirmClearHistory() {
        guard let history = tabs.history, let range = Self.clearHistoryPrompt() else { return }
        let cutoff: Date?
        switch range {
        case .lastHour: cutoff = Date().addingTimeInterval(-3600)
        case .today: cutoff = Calendar.current.startOfDay(for: Date())
        case .all: cutoff = nil
        }
        history.clear(after: cutoff)
        historyWindow?.refresh()
    }

    // MARK: Task Manager 視窗

    private(set) var taskManagerWindow: TaskManagerWindowController?

    @objc func showTaskManager() {
        let tmw = taskManagerWindow ?? makeTaskManagerWindow()
        tmw.show()
    }

    private func makeTaskManagerWindow() -> TaskManagerWindowController {
        let tmw = TaskManagerWindowController(tabs: tabs)
        tmw.onSelect = { [weak self] tab in self?.tabs.select(tab) }
        tmw.onEndProcess = { [weak self] tab in
            self?.tabs.close(tab)
            self?.taskManagerWindow?.reload()
        }
        taskManagerWindow = tmw
        return tmw
    }

    @objc func goBack() { targetTab?.webView.goBack() }
    @objc func goForward() { targetTab?.webView.goForward() }
    @objc func reload() {
        guard let tab = targetTab else { return }
        if tab.isLoading { tab.webView.stopLoading() } else { tab.reloadOrRetry() }
    }

    @objc func toggleSidebar() {
        root.sidebarVisible.toggle()
        if !root.sidebarVisible, window.firstResponder === addressField.currentEditor() {
            window.makeFirstResponder(tabs.activeTab?.webView)
        }
    }

    @objc func focusAddress() {
        if !root.sidebarVisible { root.sidebarVisible = true }
        window.makeFirstResponder(addressField)
        addressField.currentEditor()?.selectAll(nil)
    }

    @objc func copyURL() {
        guard let url = targetTab?.url?.absoluteString else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
    }

    /// 網址列 Enter。成功回傳 true。
    @discardableResult
    func submitAddress(_ text: String) -> Bool {
        guard let input = InputNormalizer.normalize(text) else {
            NSSound.beep()
            return false
        }
        if tabs.activeTab == nil { tabs.newTab() }
        tabs.activeTab?.load(input.url)
        window.makeFirstResponder(tabs.activeTab?.webView)
        return true
    }

    func controlTextDidChange(_ obj: Notification) {
        if obj.object as? NSTextField === root.findBar.field { Task { await find(backwards: false) } }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if control === root.findBar.field {
            if selector == #selector(NSResponder.insertNewline(_:)) {
                Task { await find(backwards: NSApp.currentEvent?.modifierFlags.contains(.shift) == true) }
                return true
            }
            if selector == #selector(NSResponder.cancelOperation(_:)) { closeFind(); return true }
            return false
        }
        if selector == #selector(NSResponder.insertNewline(_:)) {
            submitAddress(addressField.stringValue)
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            if let tab = tabs.activeTab {
                addressField.stringValue = tab.displayURL?.absoluteString ?? ""
                window.makeFirstResponder(tab.webView)
            }
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        if let tab = tabs.activeTab { syncToolbar(tab) }
    }
}
