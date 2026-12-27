import AppKit
import SwiftUI

/// Where the person is in the thread: at its end, and then every change of height ends there too
/// (older pages, a history that lands, rows measured late, tokens), or reading further up, and then
/// nothing moves. Only the person's own scrolling takes them off the end: a lazy stack also hides
/// its last row while it lays out, which said «reading» of someone who had not touched anything.
@Observable
final class SitioHilo {
    private(set) var alFinal = true
    /// The top of what is loaded is in sight: time for the page before.
    private(set) var arriba = true
    @ObservationIgnored fileprivate weak var scroll: NSScrollView?
    @ObservationIgnored private var alto: CGFloat = 0
    @ObservationIgnored private var hueco: CGFloat = 0

    /// Points of thread below what is on screen.
    private var falta: CGFloat {
        guard let scroll else { return 0 }
        return (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.maxY
    }

    /// To the last message, and to stay there.
    func irAlFinal(animado: Bool = false) {
        if !alFinal { alFinal = true }
        bajar(animado: animado)
    }

    private func bajar(animado: Bool = false) {
        guard let scroll, abs(falta) > 0.5 else { return }
        let clip = scroll.contentView
        let fin = NSPoint(x: 0, y: clip.bounds.minY + falta)
        if animado {
            NSAnimationContext.runAnimationGroup { c in
                c.duration = Medida.base
                clip.animator().setBoundsOrigin(fin)
            }
        } else {
            clip.scroll(to: fin)
        }
        scroll.reflectScrolledClipView(clip)
    }

    fileprivate func mirarArriba() {
        guard let scroll else { return }
        let a = scroll.contentView.bounds.minY < 40
        if a != arriba { arriba = a }
    }

    /// The thread or the window changed height.
    fileprivate func medir() {
        defer { mirarArriba() }
        guard let scroll else { return }
        let h = scroll.documentView?.frame.height ?? 0, c = scroll.contentView.bounds.height
        guard h != alto || c != hueco else { return }
        (alto, hueco) = (h, c)
        guard alFinal else { return }
        bajar()
        // SwiftUI places the scroll once more at the end of the same pass.
        Task { if alFinal { bajar() } }
    }

    /// The person moved the thread.
    fileprivate func movido() {
        let fin = falta < 24
        if fin != alFinal { alFinal = fin }
    }

    /// Finds the thread's scroll view and tells `SitioHilo` what happens to it.
    struct Sonda: NSViewRepresentable {
        let sitio: SitioHilo

        func makeNSView(context: Context) -> Vista { Vista(sitio) }
        func updateNSView(_ v: Vista, context: Context) {}

        final class Vista: NSView {
            private let sitio: SitioHilo
            init(_ s: SitioHilo) { sitio = s; super.init(frame: .zero) }
            required init?(coder: NSCoder) { nil }

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                let centro = NotificationCenter.default
                centro.removeObserver(self)
                guard window != nil, let s = enclosingScrollView, let doc = s.documentView else { return }
                sitio.scroll = s
                doc.postsFrameChangedNotifications = true
                s.contentView.postsFrameChangedNotifications = true
                s.contentView.postsBoundsChangedNotifications = true
                centro.addObserver(self, selector: #selector(altura), name: NSView.frameDidChangeNotification, object: doc)
                centro.addObserver(self, selector: #selector(altura), name: NSView.frameDidChangeNotification, object: s.contentView)
                centro.addObserver(self, selector: #selector(persona), name: NSScrollView.didLiveScrollNotification, object: s)
                centro.addObserver(self, selector: #selector(desplazado), name: NSView.boundsDidChangeNotification, object: s.contentView)
                sitio.medir()
            }

            @objc private func altura() { sitio.medir() }
            @objc private func persona() { sitio.movido() }

            /// Scrolls that are not «live»: selecting past the edge, VoiceOver going row by row. (Not
            /// the drag that resizes the window.)
            @objc private func desplazado() {
                sitio.mirarArriba()
                guard !inLiveResize else { return }
                if NSWorkspace.shared.isVoiceOverEnabled || NSApp.currentEvent?.type == .leftMouseDragged { sitio.movido() }
            }
        }
    }
}
