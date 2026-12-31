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

// MARK: PDF

struct LienzoPDF: NSViewRepresentable {
    let documento: PDFDocument
    let nombre: String
    let visor: Visor

    func makeNSView(context: Context) -> Vista {
        let v = Vista(visor)
        v.setAccessibilityLabel("Páginas de \(nombre)")
        v.document = documento
        v.empezar()
        return v
    }

    func updateNSView(_ v: Vista, context: Context) {}
    static func dismantleNSView(_ v: Vista, coordinator: ()) { v.soltar() }

    final class Vista: PDFView, DelVisor, Lienzo, @preconcurrency PDFDocumentDelegate {
        private let visor: Visor
        private var mando: MandoArchivo { visor.mandoDocumento }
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
        }

        private func ajustar() {
            guard let p = document?.page(at: 0) else { return }
            let e = min(scaleFactorForSizeToFit, Self.anchoMax / max(1, p.bounds(for: displayBox).width))
            if e > 0, abs(e - scaleFactor) > 0.001 { scaleFactor = e }
        }

        @objc private func pagina() {
            guard let p = currentPage, let n = document?.index(for: p) else { return }
            if mando.pagina != n + 1 { mando.pagina = n + 1 }
        }

        @objc private func escala() {
            if mando.escala != scaleFactor { mando.escala = scaleFactor }
            let grande = (documentView?.frame.width ?? 0) > bounds.width + 2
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

        private func ver() { go(to: hallados[actual - 1]) }

        private func marcar() {
            for (i, s) in hallados.enumerated() { s.color = i == actual - 1 ? NSColor(srgbRed: 1, green: 0.68, blue: 0.25, alpha: 1) : NSColor(srgbRed: 1, green: 0.93, blue: 0.6, alpha: 1) }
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
    let nombre: String
    let visor: Visor

    func makeNSView(context: Context) -> Vista { Vista(texto, fija: fija, nombre: nombre, visor) }
    func updateNSView(_ v: Vista, context: Context) {}

    final class Vista: NSScrollView, DelVisor, Lienzo {
        private let visor: Visor
        private var mando: MandoArchivo { visor.mandoDocumento }
        private let fija: Bool
        let campo: NSTextView
        private var hallados: [NSRange] = []
        private var actual = 0
        private static let marcas = 2000

        init(_ t: String, fija: Bool, nombre: String, _ v: Visor) {
            visor = v
            self.fija = fija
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
            campo.autoresizingMask = .width
            campo.textContainer?.widthTracksTextView = true
            campo.setAccessibilityLabel("Texto de \(nombre)")
            let p = NSMutableParagraphStyle()
            p.lineHeightMultiple = 1.3
            campo.defaultParagraphStyle = p
            campo.textStorage?.setAttributedString(NSAttributedString(string: t, attributes: [
                .font: letra(1), .foregroundColor: NSColor(Color.hueso), .paragraphStyle: p]))
            drawsBackground = true
            backgroundColor = NSColor(Color.piedra)
            hasVerticalScroller = true
            autohidesScrollers = true
            documentView = campo
            mando.lienzo = self
        }

        required init?(coder: NSCoder) { nil }

        private func letra(_ e: CGFloat) -> NSFont {
            if fija { return .monospacedSystemFont(ofSize: 14 * e, weight: .regular) }
            return Tipo.instancia("Figtree", 14 * e, peso: 400).map { $0 as NSFont } ?? .systemFont(ofSize: 14 * e)
        }

        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); campo.tomarFoco(visor) }
        func enfocar() { campo.ponerFoco() }

        func tamano(_ t: MandoArchivo.Tamano) {
            let e: CGFloat = switch t {
            case .mas: min(mando.escala * 1.25, 3)
            case .menos: max(mando.escala / 1.25, 0.8)
            case .ajustado, .ancho: 1
            }
            guard abs(e - mando.escala) > 0.001, let todo = campo.textStorage else { return }
            // What was at the top stays there.
            let arriba = campo.characterIndexForInsertion(at: NSPoint(x: 20, y: contentView.bounds.minY + 20))
            mando.escala = e
            todo.addAttribute(.font, value: letra(e), range: NSRange(location: 0, length: todo.length))
            if arriba > 0, let l = campo.layoutManager, todo.length > 0 {
                let r = l.lineFragmentRect(forGlyphAt: l.glyphIndexForCharacter(at: min(arriba, todo.length - 1)), effectiveRange: nil)
                campo.scroll(NSPoint(x: 0, y: r.minY + campo.textContainerInset.height))
            }
        }

        func buscar(_ q: String) {
            let s = campo.string as NSString
            campo.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: s.length))
            campo.layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: s.length))
            (hallados, actual) = ([], 0)
            var desde = 0
            while !q.isEmpty, desde < s.length {
                let r = s.range(of: q, options: [.caseInsensitive, .diacriticInsensitive], range: NSRange(location: desde, length: s.length - desde))
                guard r.location != NSNotFound, r.length > 0 else { break }
                hallados.append(r)
                desde = r.location + r.length
            }
            for r in hallados.prefix(Self.marcas) { marcar(r, false) }
            if !hallados.isEmpty { actual = 1; ver() }
            mando.hallado(total: hallados.count, actual: actual)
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
                ? [.backgroundColor: NSColor.findHighlightColor, .foregroundColor: NSColor.black]
                : [.backgroundColor: NSColor(Color.veloPulsado), .foregroundColor: NSColor(Color.hueso)], forCharacterRange: r)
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
