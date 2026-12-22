import AppKit
import Carbon.HIToolbox

/// Puts a dictation where the person was typing: on the clipboard always, and pasted with ⌘V when
/// it is safe to.
enum Pegado {
    enum Resultado {
        case pegado
        /// ⌘V was sent, but nothing says that a text field was listening.
        case quiza
        case copiado
        /// Copied, and not to be shown on the screen either: a password field, or a take that was cut.
        case oculto
        /// Another app holds the clipboard.
        case nada
    }

    /// `destino`: the app the take started in; the text goes to no other, nor to a password field,
    /// nor without the Accessibility grant. `seguido`: right after the last one, for the apps that
    /// do not say what is before the cursor.
    static func entregar(_ texto: String, en destino: pid_t?, seguido: Bool = false,
                         portapapeles: NSPasteboard = .general) -> Resultado {
        // The slow questions first (they may wait): the rest is checked right before ⌘V.
        let foco = destino.map(foco)
        let separado = foco.map { !$0.otra && pideEspacio(antes: $0.antes, seguido: seguido) } ?? false
        let escrito = separado ? " " + texto : texto
        guard copiar(escrito, en: portapapeles) || copiar(escrito, en: portapapeles) else { return .nada }
        guard let destino, let foco, !IsSecureEventInputEnabled() else { return .oculto }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == destino,
              AXIsProcessTrusted(), !foco.otra, let v = AtajoDictado.tecla(de: "V")
        else { return .copiado }
        let fuente = CGEventSource(stateID: .privateState)
        guard let baja = CGEvent(keyboardEventSource: fuente, virtualKey: v, keyDown: true),
              let sube = CGEvent(keyboardEventSource: fuente, virtualKey: v, keyDown: false)
        else { return .copiado }
        // Only ⌘, whatever the person still holds from the shortcut.
        baja.flags = .maskCommand
        sube.flags = .maskCommand
        baja.post(tap: .cghidEventTap)
        sube.post(tap: .cghidEventTap)
        return foco.campo ? .pegado : .quiza
    }

    /// Who has the keyboard.
    /// `otra`: a panel that takes it without coming to the front (Spotlight, a launcher). An app
    /// that does not say who listens is taken at its word: it is the one in front.
    /// `campo`: it says that it is a text field. `antes`: the character before the cursor, empty at
    /// the start, `nil` if it does not say.
    /// shortcut: a read-only text view passes for a field (Terminal's looks the same), until one is
    /// seen to swallow a dictation.
    private static func foco(_ destino: pid_t) -> (otra: Bool, campo: Bool, antes: String?) {
        let sistema = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sistema, 0.25)
        var pid: pid_t = 0
        if let app = elemento(sistema, kAXFocusedApplicationAttribute), AXUIElementGetPid(app, &pid) == .success, pid != destino {
            return (true, false, nil)
        }
        guard let e = elemento(sistema, kAXFocusedUIElementAttribute), let rol = valor(e, kAXRoleAttribute) as? String,
              [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(rol) else { return (false, false, nil) }
        var r = CFRange()
        guard let seleccion = valor(e, kAXSelectedTextRangeAttribute), CFGetTypeID(seleccion) == AXValueGetTypeID(),
              AXValueGetValue(seleccion as! AXValue, .cfRange, &r) else { return (false, true, nil) }
        guard r.location > 0 else { return (false, true, "") }
        r = CFRange(location: r.location - 1, length: 1)
        var antes: CFTypeRef?
        guard let rango = AXValueCreate(.cfRange, &r), AXUIElementCopyParameterizedAttributeValue(
            e, kAXStringForRangeParameterizedAttribute as CFString, rango, &antes) == .success else { return (false, true, nil) }
        return (false, true, antes as? String)
    }

    private static func valor(_ e: AXUIElement, _ atributo: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, atributo as CFString, &v) == .success ? v : nil
    }

    private static func elemento(_ e: AXUIElement, _ atributo: String) -> AXUIElement? {
        guard let v = valor(e, atributo), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    /// Two dictations in a row are two sentences, not «bien.Pero».
    static func pideEspacio(antes: String?, seguido: Bool) -> Bool {
        guard let antes else { return seguido }
        guard let c = antes.last else { return false }
        return !c.isWhitespace && !"([{¿¡«“‘/@#".contains(c)
    }

    /// The keys and clicks of the keyboard and the mouse so far: a count, never which ones.
    static var pulsaciones: UInt32 {
        [CGEventType.keyDown, .leftMouseDown].reduce(0) { $0 &+ CGEventSource.counterForEventType(.hidSystemState, eventType: $1) }
    }

    /// `false`: another app took the clipboard meanwhile. In one write, already marked, so no
    /// clipboard manager keeps what was said (nspasteboard.org), and only for this Mac.
    static func copiar(_ texto: String, en p: NSPasteboard) -> Bool {
        let i = NSPasteboardItem()
        i.setString(texto, forType: .string)
        for t in ["org.nspasteboard.TransientType", "org.nspasteboard.ConcealedType"] {
            i.setData(Data(), forType: NSPasteboard.PasteboardType(t))
        }
        p.prepareForNewContents(with: .currentHostOnly)
        return p.writeObjects([i])
    }

    /// One line, without control characters: a line break pasted in a terminal runs a command.
    static func limpio(_ texto: String) -> String {
        texto.components(separatedBy: .controlCharacters.union(.newlines)).filter { !$0.isEmpty }.joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}
