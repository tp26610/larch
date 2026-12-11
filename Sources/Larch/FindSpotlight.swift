import AppKit
import WebKit

/// 頁內尋找的聚光燈：網頁卡片整片壓暗、只留找到的字，一下子就淡出。
/// 蓋在網頁上方但不接收事件；捲動或點擊時立即收掉（亮框不會跟著網頁移動）。
@MainActor
final class FindSpotlightView: NSView {
    static let duration: TimeInterval = 1.5

    private let shade = CAShapeLayer()
    private var monitor: Any?
    private var generation = 0
    /// 亮框在本 view 座標系的位置（smoke 用）。
    private(set) var hole = NSRect.zero

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var mouseDownCanMoveWindow: Bool { false }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        autoresizingMask = [.width, .height]
        shade.fillRule = .evenOdd
        shade.fillColor = NSColor(white: 0, alpha: 0.45).cgColor
        shade.strokeColor = nil
        layer?.addSublayer(shade)
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ target: NSRect, in container: NSView) {
        generation += 1
        let current = generation
        if superview !== container { container.addSubview(self) }
        frame = container.bounds
        hole = target.insetBy(dx: -8, dy: -6)
        let path = CGMutablePath()
        path.addRect(bounds)
        path.addRoundedRect(in: hole, cornerWidth: min(8, hole.width / 2), cornerHeight: min(8, hole.height / 2))
        shade.frame = bounds
        shade.path = path
        alphaValue = 1
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown]) { [weak self] event in
                self?.dismiss()
                return event
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.duration) { [weak self] in
            guard let self, self.generation == current else { return }
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; self.animator().alphaValue = 0 },
                                                 completionHandler: {
                MainActor.assumeIsolated { if self.generation == current { self.dismiss() } }
            })
        }
    }

    func dismiss() {
        generation += 1
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        removeFromSuperview()
    }
}

/// 在網頁裡做的兩件事：把反白改成黃色（焦點在尋找列時系統只畫淺灰），以及回報反白位置。
/// 用獨立的 content world，不和網頁自己的腳本互相干擾。
@MainActor
enum FindHighlight {
    private static let world = WKContentWorld.world(name: "larch-find")

    /// 套上黃色反白並回傳目前反白在 web view 座標系的 frame；取不到（例如在 iframe 內）回 nil。
    static func mark(in web: WKWebView) async -> NSRect? {
        let script = """
        if (!document.getElementById('larch-find-style')) {
            const style = document.createElement('style');
            style.id = 'larch-find-style';
            style.textContent = '::selection { background: #ffd500 !important; color: #000 !important; }';
            (document.head || document.documentElement).appendChild(style);
        }
        const selection = getSelection();
        if (!selection.rangeCount) return null;
        const r = selection.getRangeAt(0).getBoundingClientRect();
        return (r.width && r.height) ? [r.x, r.y, r.width, r.height] : null;
        """
        let result = try? await web.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: world)
        guard let v = result as? [Double], v.count == 4 else { return nil }
        let zoom = web.pageZoom
        return NSRect(x: v[0] * zoom, y: v[1] * zoom, width: v[2] * zoom, height: v[3] * zoom)
    }

    static func clear(in web: WKWebView) {
        web.evaluateJavaScript("document.getElementById('larch-find-style')?.remove(); getSelection().removeAllRanges()",
                               in: nil, in: world, completionHandler: nil)
    }
}
