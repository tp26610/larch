import AppKit
import WebKit

/// 頁內尋找的行為，主視窗與 Little 視窗各持有一份：尋找列、黃色反白與聚光燈。
@MainActor
final class FindController: NSObject, NSTextFieldDelegate {
    let bar: FindBar
    let spotlight = FindSpotlightView()
    private let card: CardView
    private let window: NSWindow
    private let currentWebView: () -> WKWebView?
    /// 做過尋找的那一頁（切換 Tab 後不一定是目前的）。
    private weak var markedWebView: WKWebView?

    init(bar: FindBar, card: CardView, window: NSWindow, webView: @escaping () -> WKWebView?) {
        self.bar = bar
        self.card = card
        self.window = window
        currentWebView = webView
        super.init()
        bar.field.delegate = self
        bar.nextButton.target = self; bar.nextButton.action = #selector(next)
        bar.prevButton.target = self; bar.prevButton.action = #selector(previous)
        bar.closeButton.target = self; bar.closeButton.action = #selector(close)
    }

    var isOpen: Bool { !bar.isHidden }

    func show() {
        bar.isHidden = false
        window.makeFirstResponder(bar.field)
        bar.field.currentEditor()?.selectAll(nil)
    }

    @objc func close() {
        guard isOpen else { return }
        let editing = bar.field.currentEditor() != nil
        bar.isHidden = true
        bar.status.stringValue = ""
        spotlight.dismiss()
        if let web = markedWebView { FindHighlight.clear(in: web) }
        markedWebView = nil
        if editing { window.makeFirstResponder(currentWebView()) }
    }

    @objc func next() { Task { await find(backwards: false) } }
    @objc func previous() { Task { await find(backwards: true) } }

    /// 在目前網頁找字，回傳是否找到（會捲動並反白）。
    @discardableResult
    func find(_ text: String? = nil, backwards: Bool) async -> Bool {
        let query = text ?? bar.field.stringValue
        guard let web = currentWebView(), !query.isEmpty else {
            bar.status.stringValue = ""
            return false
        }
        let config = WKFindConfiguration()
        config.backwards = backwards
        config.wraps = true
        config.caseSensitive = false
        let found = (try? await web.find(query, configuration: config))?.matchFound ?? false
        bar.status.stringValue = found ? "" : "No matches"
        guard found else {
            spotlight.dismiss()
            return false
        }
        markedWebView = web
        let rect = await FindHighlight.mark(in: web)
        // 等待期間尋找列可能已關閉或換了頁面。
        if !isOpen || currentWebView() !== web {
            FindHighlight.clear(in: web)
        } else if let rect {
            spotlight.show(web.convert(rect, to: card), in: card)
        } else {
            spotlight.dismiss()
        }
        return found
    }

    func controlTextDidChange(_ obj: Notification) { next() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) {
            Task { await find(backwards: NSApp.currentEvent?.modifierFlags.contains(.shift) == true) }
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) { close(); return true }
        return false
    }
}
