import AppKit
import Carbon.HIToolbox

/// Puts a dictation where the person was typing: on the clipboard always, and pasted with ⌘V when
/// it is safe to.
enum Pegado {
    /// `true`: pasted. `false`: only on the clipboard. `destino`: the app the take started in; the
    /// text goes to no other, nor to a password field, nor without the Accessibility grant.
    static func entregar(_ texto: String, en destino: pid_t?, portapapeles: NSPasteboard = .general) -> Bool {
        copiar(texto, en: portapapeles)
        guard let destino, NSWorkspace.shared.frontmostApplication?.processIdentifier == destino,
              AXIsProcessTrusted(), !IsSecureEventInputEnabled(), let v = AtajoDictado.tecla(de: "V")
        else { return false }
        let fuente = CGEventSource(stateID: .privateState)
        guard let baja = CGEvent(keyboardEventSource: fuente, virtualKey: v, keyDown: true),
              let sube = CGEvent(keyboardEventSource: fuente, virtualKey: v, keyDown: false)
        else { return false }
        // Only ⌘, whatever the person still holds from the shortcut.
        baja.flags = .maskCommand
        sube.flags = .maskCommand
        baja.post(tap: .cghidEventTap)
        sube.post(tap: .cghidEventTap)
        return true
    }

    /// Marked so clipboard managers do not keep what was said (nspasteboard.org).
    static func copiar(_ texto: String, en p: NSPasteboard) {
        p.clearContents()
        p.setString(texto, forType: .string)
        for t in ["org.nspasteboard.TransientType", "org.nspasteboard.ConcealedType"] {
            p.setData(Data(), forType: NSPasteboard.PasteboardType(t))
        }
    }

    /// One line, without control characters: a line break pasted in a terminal runs a command.
    static func limpio(_ texto: String) -> String {
        texto.components(separatedBy: .controlCharacters.union(.newlines)).filter { !$0.isEmpty }.joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}
