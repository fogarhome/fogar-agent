import AppKit
import SwiftUI

/// Where the person is in the thread: at its end, and then every change of height ends there too
/// (older pages, a history that lands, rows measured late, tokens), or reading further up, and then
/// nothing moves. Only the person's own scrolling takes them off the end: a lazy stack also hides
/// its last row while it lays out, which said «reading» of someone who had not touched anything.
/// When a document takes some of its width the text wraps again, and then what the person pressed
/// or was reading stays where it was on screen (`sujetar`).
@Observable
final class SitioHilo {
    private(set) var alFinal = true
    /// The top of what is loaded is in sight: time for the page before.
    private(set) var arriba = true
    @ObservationIgnored fileprivate weak var scroll: NSScrollView?
    @ObservationIgnored private var alto: CGFloat = 0
    @ObservationIgnored private var hueco: CGFloat = 0
    /// What can be held in place: each row, and each file in it.
    @ObservationIgnored fileprivate let anclas = NSHashTable<Ancla.Vista>.weakObjects()
    /// What is held, how far from the top it was, and until when.
    @ObservationIgnored private var sujeto: (vista: Ancla.Vista, y: CGFloat, hasta: ContinuousClock.Instant)?

    /// Something is being held: what moves is not the person.
    fileprivate var sujeta: Bool { sujeto.map { $0.hasta > .now } ?? false }

    /// Points of thread below what is on screen.
    private var falta: CGFloat {
        guard let scroll else { return 0 }
        return (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.maxY
    }

    /// To the last message, and to stay there.
    func irAlFinal(animado: Bool = false) {
        sujeto = nil
        if !alFinal { alFinal = true }
        bajar(animado: animado)
    }

    /// The width is about to change: the file `id` keeps its place, or what is being read if that one
    /// is not in sight; at the end, the end does.
    func sujetar(_ id: String?) {
        guard let scroll else { return }
        let clip = scroll.contentView
        let vistas = anclas.allObjects.filter { $0.window != nil && !$0.visibleRect.isEmpty }
        func alto(_ v: NSView) -> CGFloat { v.convert(v.bounds, to: clip).minY - clip.bounds.minY }
        // A row that starts over the top would keep a line nobody sees: rather the first that starts in sight.
        let lectura = { vistas.filter { alto($0) >= 0 }.min { alto($0) < alto($1) } ?? vistas.first }
        guard let v = vistas.first(where: { $0.id == id && id != nil }) ?? (alFinal ? nil : lectura()) else { sujeto = nil; return }
        sujeto = (v, alto(v), .now + .milliseconds(600))
        // A lazy stack measures the rows over it as they come.
        for ms in [0, 30, 120, 300] {
            Task {
                try? await Task.sleep(for: .milliseconds(ms))
                volver()
            }
        }
    }

    /// Back to where what is held was. False: nothing is.
    @discardableResult private func volver() -> Bool {
        guard let scroll, let s = sujeto else { return false }
        guard s.hasta > .now, s.vista.window != nil else { sujeto = nil; return false }
        let clip = scroll.contentView
        let sobra = s.vista.convert(s.vista.bounds, to: clip).minY - clip.bounds.minY - s.y
        if abs(sobra) > 0.5 {
            let fin = max(0, (scroll.documentView?.frame.height ?? 0) - clip.bounds.height)
            clip.scroll(to: NSPoint(x: 0, y: min(max(0, clip.bounds.minY + sobra), fin)))
            scroll.reflectScrolledClipView(clip)
        }
        movido() // the end may be out of sight now, or back in it
        return true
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
        if volver() { return }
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

    /// Marks a place of the thread that `sujetar` can hold.
    struct Ancla: NSViewRepresentable {
        let sitio: SitioHilo
        var id: String?

        func makeNSView(context: Context) -> Vista {
            let v = Vista()
            v.id = id
            sitio.anclas.add(v)
            return v
        }

        func updateNSView(_ v: Vista, context: Context) { v.id = id }

        final class Vista: NSView {
            var id: String?
            override func hitTest(_ p: NSPoint) -> NSView? { nil }
        }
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
            @objc private func persona() { sitio.sujeto = nil; sitio.movido() }

            /// Scrolls that are not «live»: selecting past the edge, VoiceOver going row by row. (Not
            /// the drag that resizes the window.)
            @objc private func desplazado() {
                sitio.mirarArriba()
                // Nor the one that widens a document.
                guard !inLiveResize, !sitio.sujeta else { return }
                if NSWorkspace.shared.isVoiceOverEnabled || NSApp.currentEvent?.type == .leftMouseDragged { sitio.movido() }
            }
        }
    }
}
