import AppKit
import WebKit
import Network

struct ClosedTab: Equatable {
    let url: URL
    let customTitle: String?
    var pinID: UUID?
}

@MainActor
final class TabManager {
    static let maxClosed = 25

    let configuration: WKWebViewConfiguration
    let downloads: DownloadManager
    let zoom: ZoomStore
    let history: HistoryStore?
    let pins: PinStore
    private(set) var tabs: [Tab] = []
    private(set) var activeTab: Tab?
    private(set) var closedStack: [ClosedTab] = []

    /// 分頁清單增減。
    var onStructureChange: (() -> Void)?
    /// 目前分頁換了。
    var onActiveChange: (() -> Void)?
    /// 某個分頁的標題、網址、載入狀態等有變。
    var onTabChange: ((Tab) -> Void)?

    init(dataStore: WKWebsiteDataStore, downloads: DownloadManager? = nil, zoom: ZoomStore? = nil, history: HistoryStore? = nil, pins: PinStore? = nil) {
        self.history = history
        self.pins = pins ?? PinStore()
        self.zoom = zoom ?? ZoomStore()
        self.downloads = downloads ?? DownloadManager()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        config.preferences.isElementFullscreenEnabled = true
        configuration = config
        startNetworkMonitor()
    }

    private var pathMonitor: NWPathMonitor?

    /// 開機或喚醒後網路比 app 晚就緒，還原的 Tab 會停在「You are offline」；網路恢復時自動重試這些 Tab。
    private func startNetworkMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard satisfied else { return }
                // 路徑剛通時 DNS 可能還沒好，稍等再重試。
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                for tab in self.tabs { tab.retryIfNetworkError() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "larch.network"))
        pathMonitor = monitor
    }

    @discardableResult
    func newTab(url: URL? = nil, customTitle: String? = nil, activate: Bool = true,
                popupConfiguration: WKWebViewConfiguration? = nil, after opener: Tab? = nil, pinID: UUID? = nil) -> Tab {
        let tab = makeTab(configuration: popupConfiguration)
        tab.pinID = pinID
        tab.customTitle = customTitle
        attach(tab)
        if let opener, let i = tabs.firstIndex(where: { $0 === opener }) { tabs.insert(tab, at: i + 1) } else { tabs.append(tab) }
        onStructureChange?()
        if let url { tab.load(url) }
        if activate || activeTab == nil { select(tab) }
        return tab
    }

    /// 建立 Tab 但不放進清單（Little 視窗用）：共用 data store、下載、縮放，瀏覽會寫入歷史。
    func makeTab(configuration: WKWebViewConfiguration? = nil) -> Tab {
        let tab = Tab(configuration: configuration ?? self.configuration)
        tab.downloads = downloads
        tab.zoomStore = zoom
        tab.onVisit = { [weak self] url, title in self?.history?.record(url: url, title: title) }
        tab.onOptionClick = { [weak self] url in self?.onOpenLittle?(url) }
        return tab
    }

    /// 接上「屬於主視窗清單」的回呼。
    private func attach(_ tab: Tab) {
        tab.popupInPlace = false
        tab.onChange = { [weak self] in self?.onTabChange?($0) }
        tab.onPopup = { [weak self] config, opener in self?.newTab(popupConfiguration: config, after: opener) }
        tab.onRequestClose = { [weak self] tab in self?.close(tab) }
        tab.onOptionClick = { [weak self] url in self?.onOpenLittle?(url) }
        tab.onCommandClick = { [weak self, weak tab] url in
            guard let self, let tab else { return }
            self.queueNext(self.newTab(url: url, activate: false, after: tab))
        }
    }

    /// 把別處（Little 視窗）的 Tab 原封不動收進清單：同一個 WKWebView，不重新載入；插在目前 Tab 之後並選中。
    @discardableResult
    func adopt(_ tab: Tab) -> Tab {
        tab.webView.removeFromSuperview()
        attach(tab)
        if let active = activeTab, let i = tabs.firstIndex(where: { $0 === active }) { tabs.insert(tab, at: i + 1) } else { tabs.append(tab) }
        onStructureChange?()
        select(tab)
        return tab
    }

    /// Option+點連結要開 Little 視窗（由 controller 接）。
    var onOpenLittle: ((URL) -> Void)?

    private var mruCounter = 0

    /// 標記為最近使用。
    private func stamp(_ tab: Tab) {
        mruCounter += 1
        tab.mruSeq = mruCounter
    }

    /// 背景開的 Tab 排在目前 Tab 之後的第一順位，按一次 Ctrl+Tab 就切過去（連開多個時是最後開的那個）。
    private func queueNext(_ tab: Tab) {
        stamp(tab)
        if let activeTab { stamp(activeTab) }
    }

    /// 已開啟的 Tab（含釘選中開著的），最近使用的在前；沒用過的依清單順序排在後面。
    var mruTabs: [Tab] {
        tabs.enumerated().sorted { $0.element.mruSeq != $1.element.mruSeq ? $0.element.mruSeq > $1.element.mruSeq : $0.offset < $1.offset }.map(\.element)
    }

    func select(_ tab: Tab) {
        guard tabs.contains(where: { $0 === tab }), activeTab !== tab else { return }
        activeTab = tab
        stamp(tab)
        onActiveChange?()
    }

    /// 側邊欄由上到下的 Tab 順序：釘選樹（略過收合與灰色未開啟的節點）→ 一般 Tab。
    var sidebarOrderedTabs: [Tab] {
        let pinned = pins.visible().compactMap { $0.node.isFolder ? nil : liveTab(forPin: $0.node.id) }
        return pinned + tabs.filter { $0.pinID == nil }
    }

    /// 依側邊欄清單順序切到上一個／下一個 Tab（首尾相接）。
    func selectAdjacent(offset: Int) {
        let order = sidebarOrderedTabs
        guard order.count > 1, let active = activeTab, let i = order.firstIndex(where: { $0 === active }) else { return }
        select(order[(i + offset + order.count) % order.count])
    }

    func close(_ tab: Tab) {
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        breakSplit(tab)
        if let url = tab.displayURL, InputNormalizer.isHTTP(url) {
            closedStack.append(ClosedTab(url: url, customTitle: tab.customTitle, pinID: tab.pinID))
            if closedStack.count > Self.maxClosed { closedStack.removeFirst(closedStack.count - Self.maxClosed) }
        }
        tabs.remove(at: index)
        tab.teardown()
        if activeTab === tab {
            activeTab = nil
            if let back = tab.opener, tabs.contains(where: { $0 === back }) {
                activeTab = back
            } else if let next = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)] {
                activeTab = next
            }
        }
        if let active = activeTab { stamp(active) } // 關閉後切到的 Tab 算最近使用
        onStructureChange?()
        onActiveChange?() // 關掉最後一個 Tab 時 activeTab 為 nil，卡片保持空白（仿 Arc）
    }

    @discardableResult
    func restoreLast() -> Tab? {
        guard let closed = closedStack.popLast() else { return nil }
        let pin = closed.pinID.flatMap { id in pins.find(id) != nil && liveTab(forPin: id) == nil ? id : nil }
        return newTab(url: closed.url, customTitle: closed.customTitle, pinID: pin)
    }

    // MARK: 釘選

    func liveTab(forPin id: UUID) -> Tab? { tabs.first { $0.pinID == id } }

    /// 點釘選的項目：已開著就切過去，否則用記住的網址開新 Tab 並綁定。
    @discardableResult
    func activatePin(_ node: PinNode) -> Tab? {
        if let live = liveTab(forPin: node.id) { select(live); return live }
        guard !node.isFolder, let url = node.url.flatMap(URL.init(string:)) else { return nil }
        return newTab(url: url, pinID: node.id)
    }

    /// 把 Tab 釘到指定資料夾（nil = 最上層）。空白或非 http(s) 的 Tab 不能釘。
    @discardableResult
    func pin(_ tab: Tab, parent: UUID? = nil, index: Int? = nil) -> PinNode? {
        guard tab.pinID == nil, let url = tab.displayURL, InputNormalizer.isHTTP(url) else { return nil }
        breakSplit(tab)
        let title = tab.customTitle ?? (tab.pageTitle.isEmpty ? (url.host ?? url.absoluteString) : tab.pageTitle)
        let node = pins.addTab(url: url, title: title, parent: parent, index: index)
        tab.pinID = node.id
        onStructureChange?()
        return node
    }

    /// 把多個項目（一般 Tab 或釘選節點）收進一個新資料夾（最上層末尾）。
    /// 不能釘的 Tab（空白、非 http）略過；一個都放不進去就不建資料夾（回傳 nil）。
    @discardableResult
    func groupIntoNewFolder(tabs ts: [Tab], pinNodes: [PinNode], name: String = "New Folder") -> PinNode? {
        let folder = pins.addFolder(name: name, parent: nil)
        let moved = moveIntoFolder(tabs: ts, pinNodes: pinNodes, folder: folder.id)
        if moved == 0 { pins.deleteFolder(folder.id); return nil }
        return folder
    }

    /// 把多個項目收進既有資料夾（末尾）。回傳實際移入的數量。
    @discardableResult
    func moveIntoFolder(tabs ts: [Tab], pinNodes: [PinNode], folder: UUID) -> Int {
        var moved = 0
        for node in pinNodes {
            if pins.move(node.id, toParent: folder, index: pins.children(of: folder).count) { moved += 1 }
        }
        for t in ts where t.pinID == nil {
            if pin(t, parent: folder) != nil { moved += 1 }
        }
        if moved > 0 { onStructureChange?() }
        return moved
    }

    /// 取消釘選：開著的 Tab 變回一般 Tab（排在一般區最前），灰色的則直接移除。
    func unpin(_ node: PinNode) {
        guard pins.remove(node.id) != nil else { return }
        if let live = liveTab(forPin: node.id) {
            live.pinID = nil
            if let i = tabs.firstIndex(where: { $0 === live }) {
                tabs.remove(at: i)
                let first = tabs.firstIndex { $0.pinID == nil } ?? tabs.count
                tabs.insert(live, at: first)
            }
        }
        onStructureChange?()
    }

    /// 釘選的 Tab 目前是否已離開釘選的那一頁。
    func isAwayFromPin(_ tab: Tab) -> Bool {
        guard let id = tab.pinID, let node = pins.find(id)?.node else { return false }
        return PinStore.isAway(pinURL: node.url, current: tab.displayURL)
    }

    /// Replace Pinned URL with Current：釘選頁改成這個 Tab 目前的頁面（標題與 favicon 一併更新）。
    func replacePinnedURL(with tab: Tab) {
        guard let id = tab.pinID, let url = tab.displayURL, InputNormalizer.isHTTP(url) else { return }
        let title = tab.customTitle ?? (tab.pageTitle.isEmpty ? (url.host ?? url.absoluteString) : tab.pageTitle)
        pins.replaceURL(id, url: url, title: title, favicon: tab.faviconPNG)
        tab.onChange?(tab)
    }

    /// Back to Pinned URL：把 Tab 導回釘選的網址。
    func backToPinnedURL(_ tab: Tab) {
        guard let id = tab.pinID, let url = pins.find(id)?.node.url.flatMap(URL.init(string:)) else { return }
        tab.load(url)
    }

    func togglePin(_ tab: Tab) {
        if let id = tab.pinID, let node = pins.find(id)?.node { unpin(node) } else { pin(tab) }
    }

    /// 在一般區重排：放到指定一般 Tab 之前（nil = 最後）。拖去重排（不是拖到中間要求配對）視同把它拖出 Split View，先解除配對。
    func moveTab(_ tab: Tab, before target: Tab?) {
        guard tab !== target, let from = tabs.firstIndex(where: { $0 === tab }) else { return }
        let oldPartner = tab.splitPartner
        breakSplit(tab)
        tabs.remove(at: from)
        if let target, let to = tabs.firstIndex(where: { $0 === target }) { tabs.insert(tab, at: to) } else { tabs.append(tab) }
        onStructureChange?()
        // 配對的其中一半正顯示在卡片上時，解除配對要讓卡片回到單一畫面。
        if oldPartner != nil, activeTab === tab || activeTab === oldPartner { onActiveChange?() }
    }

    // MARK: Split View

    /// 把兩個一般 Tab 並排顯示（取代各自原本的另一半），並把 a 設為目前 Tab。
    func split(_ a: Tab, with b: Tab) {
        guard a !== b, a.pinID == nil, b.pinID == nil,
              tabs.contains(where: { $0 === a }), tabs.contains(where: { $0 === b }) else { return }
        breakSplit(a)
        breakSplit(b)
        a.splitPartner = b
        b.splitPartner = a
        a.onChange?(a)
        b.onChange?(b) // 配對成立後要再通知一次：上面 breakSplit 通知的是解除舊配對時的狀態
        activeTab = a
        stamp(a)
        onStructureChange?() // 側邊欄要重排成並排的一列
        onActiveChange?()
    }

    /// 取消分割，回到單一畫面。
    func unsplit(_ tab: Tab) {
        guard tab.splitPartner != nil else { return }
        breakSplit(tab) // 已通知兩邊 onChange
        onStructureChange?() // 側邊欄要拆回兩個獨立列
        onActiveChange?()
    }

    private func breakSplit(_ tab: Tab) {
        if let partner = tab.splitPartner {
            partner.splitPartner = nil
            partner.onChange?(partner)
        }
        tab.splitPartner = nil
        tab.onChange?(tab)
    }
}
