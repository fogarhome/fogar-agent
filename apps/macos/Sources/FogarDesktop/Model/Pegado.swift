import AppKit
import Carbon.HIToolbox

/// Puts a dictation where the person was typing: on the clipboard always, and pasted with ⌘V when
/// it is safe to.
enum Pegado {
    enum Resultado { case pegado, copiado, nada }

    /// `nada`: another app holds the clipboard. `destino`: the app the take started in; the
    /// text goes to no other, nor to a password field, nor without the Accessibility grant.
    static func entregar(_ texto: String, en destino: pid_t?, portapapeles: NSPasteboard = .general) -> Resultado {
        // The slow question first (it may wait): the rest is checked right before ⌘V.
        let otra = destino.map(otraEscucha) ?? true
        guard copiar(texto, en: portapapeles) || copiar(texto, en: portapapeles) else { return .nada }
        guard let destino, NSWorkspace.shared.frontmostApplication?.processIdentifier == destino,
              AXIsProcessTrusted(), !IsSecureEventInputEnabled(), !otra, let v = AtajoDictado.tecla(de: "V")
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
        return .pegado
    }

    /// A panel that takes the keyboard without coming to the front (Spotlight, a launcher). An app
    /// that does not say who listens is taken at its word: it is the one in front.
    private static func otraEscucha(_ destino: pid_t) -> Bool {
        let sistema = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sistema, 0.25)
        var v: CFTypeRef?
        var pid: pid_t = 0
        guard AXUIElementCopyAttributeValue(sistema, kAXFocusedApplicationAttribute as CFString, &v) == .success,
              let v, CFGetTypeID(v) == AXUIElementGetTypeID(),
              AXUIElementGetPid(v as! AXUIElement, &pid) == .success else { return false }
        return pid != destino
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
