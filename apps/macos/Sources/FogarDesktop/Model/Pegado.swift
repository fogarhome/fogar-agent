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
    /// do not say what is before the cursor. `pegar`: `false` only copies (words are missing).
    static func entregar(_ texto: String, en destino: pid_t?, seguido: Bool = false, pegar: Bool = true,
                         portapapeles: NSPasteboard = .general) -> Resultado {
        // The slow questions first (they may wait): the rest is checked right before ⌘V.
        let foco = destino.map(foco)
        // A line break pasted in a terminal may run a command.
        let texto = destino.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
            .map(tieneTerminal) == true ? enUnaLinea(texto) : texto
        let separado = pegar && (foco.map { !$0.otra && pideEspacio(antes: $0.antes, seguido: seguido) } ?? false)
        let escrito = separado ? " " + texto : texto
        guard copiar(escrito, en: portapapeles) || copiar(escrito, en: portapapeles) else { return .nada }
        guard let destino, let foco, !foco.secreto, !IsSecureEventInputEnabled() else { return .oculto }
        guard pegar, NSWorkspace.shared.frontmostApplication?.processIdentifier == destino,
              AXIsProcessTrusted(), !foco.otra, oyente().pid ?? destino == destino, let v = AtajoDictado.tecla(de: "V")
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
    /// `secreto`: a password field. `campo`: it says that it is a text field. `antes`: the character before the cursor, empty at
    /// the start, `nil` if it does not say.
    /// shortcut: a read-only text view passes for a field (Terminal's looks the same), until one is
    /// seen to swallow a dictation.
    private static func foco(_ destino: pid_t) -> (otra: Bool, secreto: Bool, campo: Bool, antes: String?) {
        let (pid, colgada) = oyente()
        if let pid, pid != destino { return (true, false, false, nil) }
        // It does not answer: no more waiting for it.
        guard !colgada, let e = elemento(sistema, kAXFocusedUIElementAttribute) else { return (false, false, false, nil) }
        if valor(e, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole { return (false, true, false, nil) }
        guard let rol = valor(e, kAXRoleAttribute) as? String,
              [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(rol) else { return (false, false, false, nil) }
        var r = CFRange()
        guard let seleccion = valor(e, kAXSelectedTextRangeAttribute), CFGetTypeID(seleccion) == AXValueGetTypeID(),
              AXValueGetValue(seleccion as! AXValue, .cfRange, &r) else { return (false, false, true, nil) }
        guard r.location > 0 else { return (false, false, true, "") }
        r = CFRange(location: r.location - 1, length: 1)
        var antes: CFTypeRef?
        guard let rango = AXValueCreate(.cfRange, &r), AXUIElementCopyParameterizedAttributeValue(
            e, kAXStringForRangeParameterizedAttribute as CFString, rango, &antes) == .success else { return (false, false, true, nil) }
        return (false, false, true, antes as? String)
    }

    private static let sistema = {
        let s = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(s, 0.25)
        return s
    }()

    /// The app that has the keyboard, and whether the question got no answer in time.
    private static func oyente() -> (pid: pid_t?, colgada: Bool) {
        var v: CFTypeRef?
        let r = AXUIElementCopyAttributeValue(sistema, kAXFocusedApplicationAttribute as CFString, &v)
        var pid: pid_t = 0
        guard r == .success, let v, CFGetTypeID(v) == AXUIElementGetTypeID(),
              AXUIElementGetPid(v as! AXUIElement, &pid) == .success else { return (nil, r == .cannotComplete) }
        return (pid, false)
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

    /// Without control characters; the line breaks (a dictated list) stay, one empty line at most.
    static func limpio(_ texto: String) -> String {
        texto.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { linea in
            linea.components(separatedBy: .controlCharacters).filter { !$0.isEmpty }.joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
        }
        .reduce(into: [String]()) { if !($1.isEmpty && $0.last?.isEmpty != false) { $0.append($1) } }
        .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func enUnaLinea(_ texto: String) -> String {
        texto.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    /// Terminals, and editors with one inside: from outside, their terminal is one more text field.
    /// The chats that carry a terminal too (Claude, Codex) are not here: lists are dictated to them.
    /// shortcut: a list by hand. In one that is missing, only the shell's bracketed paste (zsh, fish
    /// and bash 5.1 have it on) keeps the lines from running.
    static func tieneTerminal(_ id: String) -> Bool {
        ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "com.github.wez.wezterm",
         "net.kovidgoyal.kitty", "org.alacritty", "io.alacritty", "co.zeit.hyper", "org.tabby", "dev.warp.",
         "com.microsoft.VSCode", "com.vscodium", "com.todesktop.", "com.exafunction.windsurf", "dev.zed.",
         "com.jetbrains.", "com.google.android.studio", "dev.kiro."].contains { id.hasPrefix($0) }
    }
}
