import AppKit
import PDFKit
import SwiftUI

// What draws an open file: AppKit's own views, which select, scroll, zoom and speak as in any Mac
// app. Nothing in a file is followed or run: not a link, not an address in its text, not an action.

/// A view of the viewer's: with the keyboard in it, the arrows go from file to file.
protocol DelVisor: NSView {}

extension NSView {
    var enElVisor: Bool { sequence(first: self, next: \.superview).contains { $0 is any DelVisor } }

    /// The file just opened has the keyboard; one that comes later takes it only from the viewer
    /// itself, never from someone who has gone on to write.
    fileprivate func tomarFoco(_ visor: Visor) {
        guard let window else { return }
        let suyo = window.firstResponder === window || (window.firstResponder as? NSView)?.enElVisor == true
        guard visor.tomaFoco || suyo else { return }
        visor.tomaFoco = false
        window.makeFirstResponder(self)
    }

    fileprivate func ponerFoco() { window?.makeFirstResponder(self) }
}

/// Holds the keyboard while there is nothing to draw: it loads, or it is said why not.
struct FocoVisor: NSViewRepresentable {
    let visor: Visor

    func makeNSView(context: Context) -> Vista { Vista(visor) }
    func updateNSView(_ v: Vista, context: Context) {}

    final class Vista: NSView, DelVisor {
        private let visor: Visor
        init(_ v: Visor) { visor = v; super.init(frame: .zero) }
        required init?(coder: NSCoder) { nil }
        override var acceptsFirstResponder: Bool { true }
        override func hitTest(_ p: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); tomarFoco(visor) }
    }
}

/// What is searched for, on a page and in a text alike; the one on show stands out.
private extension NSColor {
    static let hallazgo = NSColor(srgbRed: 1, green: 0.93, blue: 0.6, alpha: 1)
    static let hallazgoActual = NSColor(srgbRed: 1, green: 0.68, blue: 0.25, alpha: 1)
}

// MARK: PDF

struct LienzoPDF: NSViewRepresentable {
    let documento: PDFDocument
    let nombre: String
    let visor: Visor

    func makeNSView(context: Context) -> Vista {
        if let v = visor.mandoDocumento.lienzo as? Vista { return v } // back from another section
        let v = Vista(visor)
        v.setAccessibilityLabel("Páginas de \(nombre)")
        v.document = documento
        v.empezar()
        return v
    }

    func updateNSView(_ v: Vista, context: Context) {}
    /// Off the screen with its file still open, it is kept as it is.
    static func dismantleNSView(_ v: Vista, coordinator: ()) { if v.mando.lienzo !== v { v.soltar() } }

    final class Vista: PDFView, DelVisor, Lienzo, @preconcurrency PDFDocumentDelegate {
        private let visor: Visor
        fileprivate var mando: MandoArchivo { visor.mandoDocumento }
        /// It follows the panel's width, until the person sets a size.
        private var ajustado = true
        private var hallados: [PDFSelection] = []
        private var actual = 0
        private static let anchoMax: CGFloat = 820
        /// More than anyone goes through; a common letter pair in a long book would mark every line.
        private static let tope = 2000

        init(_ v: Visor) {
            visor = v
            super.init(frame: .zero)
            delegate = guarda
            acceptsDraggedFiles = false
            displayMode = .singlePageContinuous
            pageBreakMargins = NSEdgeInsets(top: 7, left: 7, bottom: 7, right: 7)
            backgroundColor = NSColor(Color.piedra)
            minScaleFactor = 0.1
            maxScaleFactor = 8
        }

        required init?(coder: NSCoder) { nil }

        func empezar() {
            enableDataDetectors = false // a document that is set turns it on again
            document?.delegate = self
            let c = NotificationCenter.default
            c.addObserver(self, selector: #selector(pagina), name: .PDFViewPageChanged, object: self)
            c.addObserver(self, selector: #selector(escala), name: .PDFViewScaleChanged, object: self)
            c.addObserver(self, selector: #selector(finBusqueda), name: .PDFDocumentDidEndFind, object: document)
            mando.lienzo = self
            mando.paginas = document?.pageCount ?? 0
        }

        func soltar() {
            NotificationCenter.default.removeObserver(self)
            document?.cancelFindString()
            hallados = []
            highlightedSelections = nil
            document = nil
        }

        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); tomarFoco(visor) }

        override func layout() {
            super.layout()
            if ajustado { ajustar() }
            escala()
        }

        private func ajustar() {
            guard bounds.width > 1, let p = document?.page(at: 0) else { return }
            let e = min(scaleFactorForSizeToFit, Self.anchoMax / max(1, p.bounds(for: displayBox).width))
            if e > 0, abs(e - scaleFactor) > 0.001 { scaleFactor = e }
        }

        @objc private func pagina() {
            guard mando.lienzo === self, let p = currentPage, let n = document?.index(for: p) else { return }
            if mando.pagina != n + 1 { mando.pagina = n + 1 }
        }

        /// One that is leaving says nothing of the next one's.
        @objc private func escala() {
            guard mando.lienzo === self else { return }
            if mando.escala != scaleFactor { mando.escala = scaleFactor }
            guard bounds.width > 1, let d = documentView else { return }
            let grande = d.convert(d.bounds, to: self).width > bounds.width + 2
            if mando.ampliado != grande { mando.ampliado = grande }
        }

        /// Pinched: the size is the person's from here on.
        override func magnify(with e: NSEvent) { ajustado = false; super.magnify(with: e) }

        func tamano(_ t: MandoArchivo.Tamano) {
            ajustado = t == .ajustado
            switch t {
            case .mas: scaleFactor = min(scaleFactor * 1.25, maxScaleFactor)
            case .menos: scaleFactor = max(scaleFactor / 1.25, minScaleFactor)
            case .ajustado, .ancho: ajustar()
            }
        }

        func enfocar() { ponerFoco() }

        /// PDFKit's own changes the size and the pages behind the buttons' back, and looks things up outside.
        override func menu(for e: NSEvent) -> NSMenu? {
            guard currentSelection?.string?.isEmpty == false else { return nil }
            let m = NSMenu()
            m.addItem(withTitle: "Copiar", action: #selector(copy(_:)), keyEquivalent: "")
            return m
        }

        /// Nothing leads out of the file, whatever it brings. (The view cannot be its own delegate: it asks itself.)
        private final class Guarda: NSObject, @preconcurrency PDFViewDelegate {
            func pdfViewWillClick(onLink sender: PDFView, with url: URL) {}
            func pdfViewOpenPDF(_ sender: PDFView, forRemoteGoToAction action: PDFActionRemoteGoTo) {}
            func pdfViewPerformPrint(_ sender: PDFView) {}
        }
        private let guarda = Guarda()
        override func perform(_ action: PDFAction) {}

        func buscar(_ q: String) {
            document?.cancelFindString()
            (hallados, actual, highlightedSelections) = ([], 0, nil)
            clearSelection()
            guard !q.isEmpty else { return mando.hallado(total: 0, actual: 0) }
            mando.hallado(total: 0, actual: 0, sigue: true)
            document?.beginFindString(q, withOptions: [.caseInsensitive, .diacriticInsensitive])
        }

        func didMatchString(_ s: PDFSelection) {
            // Its own copy: the one that comes is used again for the next.
            guard hallados.count < Self.tope, let s = s.copy() as? PDFSelection else { return }
            hallados.append(s)
            if hallados.count == 1 { actual = 1; ver() }
            if hallados.count == Self.tope { document?.cancelFindString() }
        }

        @objc private func finBusqueda() {
            guard mando.busqueda?.sigue == true else { return }
            mando.hallado(total: hallados.count, actual: actual)
            marcar()
        }

        func resultado(_ paso: Int) {
            guard !hallados.isEmpty else { return }
            actual = (actual - 1 + paso + hallados.count) % hallados.count + 1
            mando.hallado(total: hallados.count, actual: actual, sigue: mando.busqueda?.sigue ?? false)
            ver()
            marcar()
        }

        /// A third of the way down, with its lines around it; sideways, only if it is out of sight.
        private func ver() {
            let s = hallados[actual - 1]
            guard let p = s.pages.first, let rollo = documentView?.enclosingScrollView else { return go(to: s) }
            let clip = rollo.contentView, x = clip.bounds.minX
            go(to: s) // to its page, which the view would not notice below
            let r = clip.convert(convert(s.bounds(for: p), from: p), from: self)
            var v = clip.bounds
            v.origin.x = x
            v.origin.y = clip.isFlipped ? r.midY - v.height * 0.35 : r.midY - v.height * 0.65
            if r.minX < v.minX || r.maxX > v.maxX { v.origin.x = r.midX - v.width / 2 }
            clip.scroll(to: clip.constrainBoundsRect(v).origin)
            rollo.reflectScrolledClipView(clip)
        }

        private func marcar() {
            for (i, s) in hallados.enumerated() { s.color = i == actual - 1 ? .hallazgoActual : .hallazgo }
            highlightedSelections = nil // the same ones with another color are not drawn again
            highlightedSelections = hallados
        }
    }
}

// MARK: Text

/// A text as it is, letter by letter: read only, with nothing made a link.
struct LienzoTexto: NSViewRepresentable {
    let texto: String
    /// Columns that line up (CSV, JSON).
    let fija: Bool
    /// A row in a line, however long, under its first one.
    var tabla = false
    let nombre: String
    let visor: Visor

    func makeNSView(context: Context) -> Vista {
        visor.mandoDocumento.lienzo as? Vista ?? Vista(texto, fija: fija, tabla: tabla, nombre: nombre, visor)
    }
    func updateNSView(_ v: Vista, context: Context) {}

    final class Vista: NSScrollView, DelVisor, Lienzo {
        private let visor: Visor
        private var mando: MandoArchivo { visor.mandoDocumento }
        private let fija: Bool
        private let tabla: Bool
        let campo: NSTextView
        private var hallados: [NSRange] = []
        private var actual = 0
        private static let marcas = 2000
        private var busca: Task<Void, Never>?
        private var deja: Int?

        deinit { busca?.cancel() }

        init(_ t: String, fija: Bool, tabla: Bool, nombre: String, _ v: Visor) {
            visor = v
            (self.fija, self.tabla) = (fija, tabla)
            // TextKit 1 lays out only what is on screen of a long text (`allowsNonContiguousLayout`).
            campo = NSTextView(usingTextLayoutManager: false)
            super.init(frame: .zero)
            campo.layoutManager?.allowsNonContiguousLayout = true
            campo.isEditable = false
            campo.isRichText = false
            campo.importsGraphics = false
            campo.isAutomaticLinkDetectionEnabled = false
            campo.isAutomaticDataDetectionEnabled = false
            campo.drawsBackground = false
            campo.textColor = NSColor(Color.hueso)
            campo.textContainerInset = NSSize(width: 14, height: 16)
            campo.isVerticallyResizable = true
            campo.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            campo.autoresizingMask = tabla ? [] : .width
            campo.textContainer?.widthTracksTextView = !tabla
            if tabla {
                campo.isHorizontallyResizable = true
                campo.textContainer?.size = campo.maxSize
                hasHorizontalScroller = true
            }
            campo.setAccessibilityLabel("Texto de \(nombre)")
            let p = NSMutableParagraphStyle()
            p.lineHeightMultiple = 1.3
            campo.defaultParagraphStyle = p
            campo.textStorage?.setAttributedString(NSAttributedString(string: t, attributes: [
                .foregroundColor: NSColor(Color.hueso), .paragraphStyle: p]))
            vestir(1)
            drawsBackground = true
            backgroundColor = NSColor(Color.piedra)
            hasVerticalScroller = true
            autohidesScrollers = true
            documentView = campo
            mando.lienzo = self
        }

        required init?(coder: NSCoder) { nil }

        private func vestir(_ e: CGFloat) {
            guard let todo = campo.textStorage else { return }
            todo.addAttribute(.font, value: letra(e), range: NSRange(location: 0, length: todo.length))
            guard tabla else { return }
            todo.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: 14 * e, weight: .bold), range: (todo.string as NSString).lineRange(for: NSRange(location: 0, length: 0)))
        }

        private func letra(_ e: CGFloat) -> NSFont {
            if fija { return .monospacedSystemFont(ofSize: 14 * e, weight: .regular) }
            return Tipo.instancia("Figtree", 14 * e, peso: 400).map { $0 as NSFont } ?? .systemFont(ofSize: 14 * e)
        }

        /// Out of the window SwiftUI makes it nothing, which would lay the whole text out again somewhere else.
        override func setFrameSize(_ n: NSSize) { if n.width > 0 { super.setFrameSize(n) } }

        override func viewWillMove(toWindow w: NSWindow?) {
            super.viewWillMove(toWindow: w)
            if w == nil, window != nil { deja = primera }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            // Its first size leaves the margin over the first line out of sight.
            if let deja {
                // What is over it, whole: laid out later, it would push it a line or two each time.
                campo.layoutManager?.ensureLayout(forCharacterRange: NSRange(location: 0, length: deja))
                subir(a: deja)
            } else {
                campo.scroll(.zero)
            }
            campo.tomarFoco(visor)
        }

        func enfocar() { campo.ponerFoco() }

        func tamano(_ t: MandoArchivo.Tamano) {
            let e: CGFloat = switch t {
            case .mas: min(mando.escala * 1.25, 3)
            case .menos: max(mando.escala / 1.25, 0.8)
            case .ajustado, .ancho: 1
            }
            guard abs(e - mando.escala) > 0.001 else { return }
            let arriba = primera
            mando.escala = e
            vestir(e)
            subir(a: arriba) // what was at the top stays there
        }

        /// The first letter in sight, and back to it. (Just under the edge: a small line is lower than 20 points.)
        private var primera: Int { campo.characterIndexForInsertion(at: NSPoint(x: 20, y: contentView.bounds.minY + 4)) }
        private func subir(a letra: Int) {
            guard letra > 0, let l = campo.layoutManager, let n = campo.textStorage?.length, n > 0 else { return }
            let r = l.lineFragmentRect(forGlyphAt: l.glyphIndexForCharacter(at: min(letra, n - 1)), effectiveRange: nil)
            campo.scroll(NSPoint(x: contentView.bounds.minX, y: r.minY + campo.textContainerInset.height))
        }

        func buscar(_ q: String) {
            busca?.cancel()
            let todo = NSRange(location: 0, length: campo.textStorage?.length ?? 0)
            campo.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: todo)
            campo.layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: todo)
            (hallados, actual) = ([], 0)
            guard !q.isEmpty else { return mando.hallado(total: 0, actual: 0) }
            mando.hallado(total: 0, actual: 0, sigue: true)
            busca = Task { [weak self, t = campo.string] in
                let r = await Self.hallar(q, en: t)
                guard let self, !Task.isCancelled else { return }
                hallados = r
                for r in hallados.prefix(Self.marcas) { marcar(r, false) }
                if !hallados.isEmpty { actual = 1; ver() }
                mando.hallado(total: hallados.count, actual: actual)
            }
        }

        /// By pieces: thousands of accents on one letter take the system the square of their number,
        /// in one go that cannot be stopped.
        /// shortcut: a result with more accents than a piece's overlap is missed; nobody writes one.
        @concurrent private nonisolated static func hallar(_ q: String, en t: String) async -> [NSRange] {
            let s = t as NSString, solape = q.utf16.count * 3 + 16, pieza = max(4096, solape * 4)
            var r: [NSRange] = [], desde = 0
            while desde < s.length, !Task.isCancelled {
                let largo = min(pieza, s.length - desde)
                let h = s.range(of: q, options: [.caseInsensitive, .diacriticInsensitive], range: NSRange(location: desde, length: largo))
                if h.location != NSNotFound, h.length > 0 {
                    r.append(h)
                    desde = h.location + h.length
                } else {
                    desde += desde + largo < s.length ? largo - solape : largo
                }
            }
            return r
        }

        func resultado(_ paso: Int) {
            guard !hallados.isEmpty else { return }
            marcar(hallados[actual - 1], false)
            actual = (actual - 1 + paso + hallados.count) % hallados.count + 1
            ver()
            mando.hallado(total: hallados.count, actual: actual)
        }

        private func ver() {
            marcar(hallados[actual - 1], true)
            campo.scrollRangeToVisible(hallados[actual - 1])
        }

        private func marcar(_ r: NSRange, _ aqui: Bool) {
            campo.layoutManager?.addTemporaryAttributes(aqui
                ? [.backgroundColor: NSColor.hallazgoActual, .foregroundColor: NSColor.black]
                : [.backgroundColor: NSColor.hallazgo, .foregroundColor: NSColor.black], forCharacterRange: r)
        }
    }
}

// MARK: Image

/// An image whole in its room, never larger than itself; larger, with the buttons, the pinch or a
/// double click, it is moved with the hand.
struct LienzoImagen: NSViewRepresentable {
    let imagen: CGImage
    let entera: CGSize
    let nombre: String
    let visor: Visor
    /// A click beside it.
    let fuera: () -> Void

    func makeNSView(context: Context) -> Vista { Vista(entera, nombre: nombre, visor, fuera: fuera) }
    func updateNSView(_ v: Vista, context: Context) { v.lamina.layer?.contents = imagen }

    final class Vista: NSScrollView, DelVisor, Lienzo {
        private let visor: Visor
        private var mando: MandoArchivo { visor.mandoImagen }
        private let entera: CGSize
        /// Whole, whatever the room, until the person sets a size. Only they do: the clip view moves
        /// on its own while it is laid out.
        private var ajustada = true
        let lamina: Lamina

        init(_ e: CGSize, nombre: String, _ v: Visor, fuera: @escaping () -> Void) {
            (entera, visor) = (e, v)
            lamina = Lamina(frame: CGRect(origin: .zero, size: e))
            super.init(frame: .zero)
            let centro = Centrada()
            centro.fuera = fuera
            centro.drawsBackground = false
            contentView = centro
            drawsBackground = false
            documentView = lamina
            allowsMagnification = true
            (hasVerticalScroller, hasHorizontalScroller, autohidesScrollers) = (true, true, true)
            scrollerStyle = .overlay
            lamina.setAccessibilityLabel(nombre)
            mando.lienzo = self
            centro.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(mirar), name: NSView.boundsDidChangeNotification, object: centro)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); lamina.tomarFoco(visor); mirar() }

        /// Whole: its size when it fits.
        private var ajuste: CGFloat {
            guard bounds.width > 1, bounds.height > 1 else { return 1 }
            return min(bounds.width / entera.width, bounds.height / entera.height, 1)
        }

        /// Its width fills the room: a long capture is read.
        private var ancho: CGFloat { min(1, bounds.width / entera.width) }

        override func layout() {
            super.layout()
            minMagnification = ajuste
            maxMagnification = max(3, ajuste * 3)
            if ajustada || magnification < ajuste { magnification = ajuste }
            mirar()
        }

        @objc private func mirar() {
            let e = magnification, grande = e > ajuste * 1.01
            if mando.escala != e { mando.escala = e }
            if mando.ampliado != grande { mando.ampliado = grande }
            let estrecha = !grande && entera.width * e < 220 && ancho > e * 1.2
            if mando.estrecha != estrecha { mando.estrecha = estrecha }
            lamina.mano = grande
            let px = window?.backingScaleFactor ?? 2
            if bounds.width > 1 { visor.ajustar(a: CGSize(width: entera.width * e * px, height: entera.height * e * px)) }
        }

        func tamano(_ t: MandoArchivo.Tamano) {
            let v = contentView.bounds
            var c = NSPoint(x: v.midX, y: v.midY)
            if t == .ancho { c.y = lamina.isFlipped ? 0 : entera.height }
            let e = switch t {
            case .mas: magnification * 1.25
            case .menos: magnification / 1.25
            case .ajustado: ajuste
            case .ancho: ancho
            }
            poner(e, en: c)
        }

        private func poner(_ e: CGFloat, en c: NSPoint) {
            setMagnification(min(max(e, minMagnification), maxMagnification), centeredAt: c)
            ajustada = magnification <= ajuste * 1.01
            mirar()
        }

        override func magnify(with e: NSEvent) { super.magnify(with: e); ajustada = magnification <= ajuste * 1.01 }

        /// A double click, and its way back.
        func alternar(en p: NSPoint) { poner(mando.ampliado ? ajuste : max(ajuste * 2, ancho), en: p) }
        override func smartMagnify(with e: NSEvent) { alternar(en: lamina.convert(e.locationInWindow, from: nil)) }

        override func scrollWheel(with e: NSEvent) {
            guard e.modifierFlags.contains(.command) else { return super.scrollWheel(with: e) }
            poner(magnification * (1 + min(max(e.scrollingDeltaY, -10), 10) * 0.01), en: lamina.convert(e.locationInWindow, from: nil))
        }

        override func keyDown(with e: NSEvent) {
            let paso: [UInt16: (CGFloat, CGFloat)] = [123: (-60, 0), 124: (60, 0), 125: (0, 60), 126: (0, -60)]
            guard mando.ampliado, let (x, y) = paso[e.keyCode] else { return super.keyDown(with: e) }
            mover(x, y)
        }

        /// In points of the screen, down and to the right.
        func mover(_ x: CGFloat, _ y: CGFloat) {
            let o = contentView.bounds.origin
            contentView.scroll(to: contentView.constrainBoundsRect(CGRect(
                origin: NSPoint(x: o.x + x / magnification, y: o.y + y / magnification), size: contentView.bounds.size)).origin)
            reflectScrolledClipView(contentView)
        }

        func enfocar() { lamina.ponerFoco() }
        // Images are not searched.
        func buscar(_ q: String) {}
        func resultado(_ paso: Int) {}
    }

    /// Smaller than its room, in the middle of it.
    final class Centrada: NSClipView {
        var fuera: () -> Void = {}

        override func constrainBoundsRect(_ r: NSRect) -> NSRect {
            var b = super.constrainBoundsRect(r)
            guard let d = documentView?.frame else { return b }
            if d.width < b.width { b.origin.x = (d.width - b.width) / 2 }
            if d.height < b.height { b.origin.y = (d.height - b.height) / 2 }
            return b
        }

        override func mouseUp(with e: NSEvent) {
            guard let d = documentView, !d.frame.contains(convert(e.locationInWindow, from: nil)) else { return }
            fuera()
        }
    }

    final class Lamina: NSView {
        /// It can be moved: the pointer says so.
        var mano = false { didSet { if mano != oldValue { window?.invalidateCursorRects(for: self) } } }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.contentsGravity = .resize
            layer?.minificationFilter = .trilinear
            setAccessibilityRole(.image)
            setAccessibilityElement(true)
        }

        required init?(coder: NSCoder) { nil }

        override var isFlipped: Bool { true }
        /// A scroll view hands the keyboard to what it shows; the keys come back up to it.
        override var acceptsFirstResponder: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func resetCursorRects() { if mano { addCursorRect(visibleRect, cursor: .openHand) } }

        override func mouseDown(with e: NSEvent) {
            let v = enclosingScrollView as? Vista
            window?.makeFirstResponder(self)
            if e.clickCount == 2 { v?.alternar(en: convert(e.locationInWindow, from: nil)) } else if mano { NSCursor.closedHand.push() }
        }

        override func mouseDragged(with e: NSEvent) { if mano { (enclosingScrollView as? Vista)?.mover(-e.deltaX, -e.deltaY) } }
        override func mouseUp(with e: NSEvent) { if mano { NSCursor.pop() }; window?.invalidateCursorRects(for: self) }
    }
}

// MARK: The panel's edge

/// The document's left edge: dragged as any sidebar's; a double click gives each its half, and with
/// the keyboard the arrows move it.
struct Asa: NSViewRepresentable {
    let ancho: CGFloat
    let maximo: CGFloat
    /// The width asked for; nil, half.
    let poner: (CGFloat?) -> Void

    func makeNSView(context: Context) -> Vista {
        let v = Vista()
        v.setAccessibilityElement(true)
        v.setAccessibilityRole(.splitter)
        v.setAccessibilityLabel("Ancho del archivo")
        v.setAccessibilityHelp("Con las flechas se hace más ancho o más estrecho")
        return v
    }

    func updateNSView(_ v: Vista, context: Context) {
        (v.ancho, v.maximo, v.poner) = (ancho, maximo, poner)
        v.setAccessibilityValue(Int(ancho))
        v.setAccessibilityMinValue(Int(RepartoVisor.panelMin))
        v.setAccessibilityMaxValue(Int(maximo))
    }

    final class Vista: NSView {
        var ancho: CGFloat = 0
        var maximo: CGFloat = 0
        var poner: (CGFloat?) -> Void = { _ in }
        private var agarre: (x: CGFloat, ancho: CGFloat)?
        /// The system itself drags the window by its top band, over whatever is there: not by this.
        private var encima = false { didSet { needsDisplay = true; window?.isMovable = !encima } }

        /// Out of the window, or with another in front, nobody says that the pointer has left.
        override func viewWillMove(toWindow w: NSWindow?) {
            suelta()
            NotificationCenter.default.removeObserver(self)
            if let w { NotificationCenter.default.addObserver(self, selector: #selector(suelta), name: NSWindow.didResignKeyNotification, object: w) }
            super.viewWillMove(toWindow: w)
        }

        @objc private func suelta() { (agarre, encima) = (nil, false) }

        override var mouseDownCanMoveWindow: Bool { false }
        // As any control: only when the person goes through them with the keyboard.
        override var acceptsFirstResponder: Bool { NSApp.isFullKeyboardAccessEnabled }
        override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
        override func resignFirstResponder() -> Bool { needsDisplay = true; return true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self))
            // The edge moved from under the pointer, or to it: nobody says so.
            guard agarre == nil, let window else { return }
            let e = window.isKeyWindow && bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
            if e != encima { encima = e }
        }

        override func mouseEntered(with e: NSEvent) { encima = true }
        override func mouseExited(with e: NSEvent) { if agarre == nil { encima = false } }

        override func draw(_ r: NSRect) {
            guard encima || window?.firstResponder === self else { return }
            NSColor(Color.bordeControl).setFill()
            CGRect(x: bounds.midX - 1.5, y: 0, width: 3, height: bounds.height).fill()
        }

        override func mouseDown(with e: NSEvent) {
            if e.clickCount == 2 { agarre = nil; poner(nil) } else { agarre = (e.locationInWindow.x, ancho) }
        }

        override func mouseDragged(with e: NSEvent) {
            if let agarre { poner(agarre.ancho + agarre.x - e.locationInWindow.x) }
        }

        override func mouseUp(with e: NSEvent) {
            agarre = nil
            encima = bounds.contains(convert(e.locationInWindow, from: nil))
        }

        override func keyDown(with e: NSEvent) {
            switch e.keyCode {
            case 123: poner(ancho + 24)
            case 124: poner(ancho - 24)
            default: super.keyDown(with: e)
            }
        }

        override func accessibilityPerformIncrement() -> Bool { poner(ancho + 24); return true }
        override func accessibilityPerformDecrement() -> Bool { poner(ancho - 24); return true }
    }
}
