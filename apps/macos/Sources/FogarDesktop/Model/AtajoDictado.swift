import AppKit
import Carbon.HIToolbox

/// A shortcut for one way to dictate: a combination (⌥ Espacio) or one modifier key alone (🌐 Fn).
/// Key codes only, never the characters typed.
nonisolated struct AtajoDictado: Hashable, Codable, Sendable {
    var tecla: UInt16
    /// `NSEvent.ModifierFlags`, only ⌃⌥⇧⌘; 0 for a modifier key alone.
    var modificadoras: UInt = 0
    /// `true`: that modifier key alone, tapped twice. Optional, never `false`: the shortcuts stored
    /// before it existed have no such field.
    var doble: Bool?

    static let fn = AtajoDictado(tecla: UInt16(kVK_Function))
    static let porDefecto: [ModoDictado: AtajoDictado] = [
        .mantener: fn,
        .manosLibres: fn.deDosToques,
        .hastaCallar: AtajoDictado(UInt16(kVK_Space), [.option, .shift]),
    ]

    /// The modifier keys that work alone, their bit while held (the right-hand ones are
    /// IOLLEvent.h's NX_DEVICER…KEYMASK) and the flag they add to a combination. The left-hand ones
    /// are left out: each ⌘C would open the microphone.
    private static let sueltas: [UInt16: (bit: UInt, flag: NSEvent.ModifierFlags, nombre: String)] = [
        UInt16(kVK_Function): (NSEvent.ModifierFlags.function.rawValue, .function, "🌐 Fn"),
        UInt16(kVK_RightCommand): (0x10, .command, "⌘ derecho"),
        UInt16(kVK_RightOption): (0x40, .option, "⌥ derecho"),
        UInt16(kVK_RightControl): (0x2000, .control, "⌃ derecho"),
    ]
    private static let funcion: [Int: String] = [
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7",
        kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13",
        kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]
    /// Force Quit, lock the screen, VoiceOver.
    private static let delSistema: Set<AtajoDictado> = [
        AtajoDictado(UInt16(kVK_Escape), [.option, .command]), AtajoDictado(UInt16(kVK_ANSI_Q), [.control, .command]),
        AtajoDictado(UInt16(kVK_F5), [.command]),
    ]
    private static let conFn: Set<Int> = [kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete]
    private static let conNombre: [Int: String] = [
        kVK_Space: "Espacio", kVK_Return: "↩", kVK_ANSI_KeypadEnter: "⌅", kVK_Tab: "⇥", kVK_Delete: "⌫",
        kVK_ForwardDelete: "⌦", kVK_Escape: "Esc", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑",
        kVK_DownArrow: "↓", kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
    ]

    init(tecla: UInt16) { self.tecla = tecla }

    init(_ tecla: UInt16, _ flags: NSEvent.ModifierFlags) {
        self.tecla = tecla
        modificadoras = flags.intersection([.control, .option, .shift, .command]).rawValue
    }

    var flags: NSEvent.ModifierFlags { .init(rawValue: modificadoras) }
    /// A modifier key alone: heard with an event monitor (Accessibility), not as a system hot key.
    var esSuelta: Bool { modificadoras == 0 && Self.sueltas[tecla] != nil }
    /// The key itself: what one more tap of ends the take that two started.
    var deUnToque: AtajoDictado { var a = self; a.doble = nil; return a }
    var deDosToques: AtajoDictado { var a = self; a.doble = true; return a }

    /// Whether this lone modifier key is down, from a `flagsChanged` event's flags.
    func pulsada(en flags: UInt) -> Bool { flags & (Self.sueltas[tecla]?.bit ?? 0) != 0 }

    var nombre: String {
        if modificadoras == 0, let s = Self.sueltas[tecla] { return doble == true ? "\(s.nombre) dos veces" : s.nombre }
        let signos: [(NSEvent.ModifierFlags, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        let codigo = Int(tecla)
        let letra = Self.funcion[codigo] ?? Self.conNombre[codigo] ?? Self.letra(tecla) ?? "tecla \(tecla)"
        return (signos.filter { flags.contains($0.0) }.map(\.1) + [letra]).joined(separator: " ")
    }

    /// Why it cannot be `modo`'s shortcut next to the others; `nil` if it can.
    func problema(para modo: ModoDictado, en atajos: [ModoDictado: AtajoDictado]) -> String? {
        if Self.delSistema.contains(self) { return "Ese atajo es de macOS. Elige otro." }
        if doble == true, !esSuelta || modo == .mantener { return "Dos toques solo valen con una tecla sola y para empezar con un toque." }
        if !esSuelta, Self.funcion[Int(tecla)] == nil {
            // ⌃C, ⌥2 (@), ⌘⇧S… belong to the app in front, and a hot key would take them from it.
            let propias = Int(tecla) == kVK_Space
                ? !flags.isDisjoint(with: [.control, .option])
                : flags.isSuperset(of: [.control, .option]) || flags.isSuperset(of: [.control, .command])
                    || flags.isSuperset(of: [.option, .command])
            if !propias { return "Las demás apps ya usan esa combinación. Prueba con dos de estas teclas: ⌃, ⌥ y ⌘." }
        }
        for (otro, a) in atajos where otro != modo {
            if a == self {
                let salida = esSuelta && doble != true && otro == .mantener ? " Púlsala dos veces seguidas para usar dos toques." : ""
                return "Ya lo usa «\(otro.titulo)».\(salida)"
            }
            // One key, once and twice: only holding tells itself apart from the first tap at once.
            if esSuelta, a.esSuelta, a.tecla == tecla, (doble == true ? otro : modo) != .mantener {
                return "Choca con «\(otro.titulo)» (\(a.nombre)): empiezan con la misma tecla."
            }
            if let f = [self, a].first(where: { $0.seEscribeConFn }), a.deUnToque == .fn || deUnToque == .fn {
                return "En un portátil, \(f.nombre) se pulsa con 🌐 Fn: choca con «\(otro.titulo)»."
            }
            // The lone key goes down first and would start its own take before the combination.
            if solapa(a) || a.solapa(self) { return "Choca con «\(otro.titulo)» (\(a.nombre)): empiezan con la misma tecla." }
        }
        return nil
    }

    private var seEscribeConFn: Bool { Self.conFn.contains(Int(tecla)) || Self.funcion[Int(tecla)] != nil }

    /// What was stored, without what could not be chosen today (an edited or older preference).
    static func validos(_ atajos: [ModoDictado: AtajoDictado]) -> [ModoDictado: AtajoDictado] {
        var r: [ModoDictado: AtajoDictado] = [:]
        for m in ModoDictado.allCases {
            if let a = atajos[m], a.problema(para: m, en: r) == nil { r[m] = a }
        }
        return r
    }

    private func solapa(_ otro: AtajoDictado) -> Bool {
        guard esSuelta, let mia = Self.sueltas[tecla] else { return false }
        return otro.flags.contains(mia.flag)
    }

    /// The key that makes ⌘ + `letra` on the current keyboard layout («Dvorak - QWERTY ⌘» moves it).
    static func tecla(de letra: String) -> UInt16? {
        (0..<UInt16(kVK_ANSI_KeypadDecimal)).first { Self.letra($0, UInt32(cmdKey >> 8)) == letra }
    }

    /// The key's letter on the current keyboard layout.
    private static func letra(_ tecla: UInt16, _ modificadoras: UInt32 = 0) -> String? {
        guard let fuente = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let p = TISGetInputSourceProperty(fuente, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        // `p` belongs to `fuente`.
        let datos = withExtendedLifetime(fuente) { Unmanaged<CFData>.fromOpaque(p).takeUnretainedValue() as Data }
        var muertas: UInt32 = 0
        var n = 0
        var letras = [UniChar](repeating: 0, count: 4)
        let r = datos.withUnsafeBytes { b -> OSStatus in
            guard let mapa = b.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return OSStatus(paramErr) }
            return UCKeyTranslate(mapa, tecla, UInt16(kUCKeyActionDisplay), modificadoras, UInt32(LMGetKbdType()),
                                  OptionBits(kUCKeyTranslateNoDeadKeysMask), &muertas, letras.count, &n, &letras)
        }
        let s = String(utf16CodeUnits: letras, count: n).trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        return r == noErr && !s.isEmpty ? s.uppercased() : nil
    }
}

/// Reads one shortcut from the keyboard: a combination on its key, a lone modifier on its release
/// (until then it may be the start of a combination).
nonisolated struct GrabadorAtajo: Equatable, Sendable {
    nonisolated enum Resultado: Equatable, Sendable { case atajo(AtajoDictado), cancela }

    private var suelta: AtajoDictado?

    mutating func tecla(_ codigo: UInt16, _ flags: NSEvent.ModifierFlags) -> Resultado {
        suelta = nil
        let a = AtajoDictado(codigo, flags)
        return Int(codigo) == kVK_Escape && a.modificadoras == 0 ? .cancela : .atajo(a)
    }

    mutating func modificadora(_ codigo: UInt16, _ flags: NSEvent.ModifierFlags) -> Resultado? {
        let a = AtajoDictado(tecla: codigo)
        let antes = suelta
        suelta = nil
        guard a.esSuelta else { return nil }
        if a.pulsada(en: flags.rawValue) {
            // Only if it is the first one down.
            if flags.intersection([.control, .option, .shift, .command, .function]).rawValue.nonzeroBitCount == 1 { suelta = a }
            return nil
        }
        return antes == a ? .atajo(a) : nil
    }
}

/// System-wide combinations (Carbon hot keys): no permission, nothing awake at rest, both edges,
/// and the app in front never sees the key.
final class TeclasGlobales {
    /// The combination's id, and whether it went down.
    var alPulsar: (UInt32, Bool) -> Void = { _, _ in }
    private var registradas: [UInt32: EventHotKeyRef] = [:]
    private var manejador: EventHandlerRef?
    private static let firma: OSType = 0x4647_5244 // "FGRD"

    /// `false`: the system did not take it. Another app with the same hot key is not told apart:
    /// macOS lets both have it.
    func registrar(_ id: UInt32, _ a: AtajoDictado) -> Bool {
        guard instalar() else { return false }
        quitar(id)
        var mods = 0
        for (flag, carbon) in [(NSEvent.ModifierFlags.control, controlKey), (.option, optionKey), (.shift, shiftKey), (.command, cmdKey)]
        where a.flags.contains(flag) { mods |= carbon }
        var ref: EventHotKeyRef?
        let r = RegisterEventHotKey(UInt32(a.tecla), UInt32(mods), EventHotKeyID(signature: Self.firma, id: id),
                                    GetEventDispatcherTarget(), 0, &ref)
        guard r == noErr, let ref else { return false }
        registradas[id] = ref
        return true
    }

    func quitar(_ id: UInt32) {
        if let ref = registradas.removeValue(forKey: id) { UnregisterEventHotKey(ref) }
    }

    func quitarTodas() { registradas.keys.forEach(quitar) }

    /// Once; the owner lives as long as the app, so the handler is never removed.
    private func instalar() -> Bool {
        guard manejador == nil else { return true }
        let tipos = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        return InstallEventHandler(GetEventDispatcherTarget(), { _, evento, yo in
            var id = EventHotKeyID()
            guard let evento, let yo,
                  GetEventParameter(evento, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr
            else { return OSStatus(eventNotHandledErr) }
            let baja = GetEventKind(evento) == UInt32(kEventHotKeyPressed)
            let (n, firma) = (id.id, id.signature)
            nonisolated(unsafe) let puntero = yo
            // Carbon calls it on the main thread, from the app's event loop.
            return MainActor.assumeIsolated {
                guard firma == TeclasGlobales.firma else { return OSStatus(eventNotHandledErr) }
                Unmanaged<TeclasGlobales>.fromOpaque(puntero).takeUnretainedValue().alPulsar(n, baja)
                return noErr
            }
        }, tipos.count, tipos, Unmanaged.passUnretained(self).toOpaque(), &manejador) == noErr
    }
}

nonisolated extension ModoDictado {
    var titulo: String {
        switch self {
        case .mantener: "Mantener pulsado"
        case .manosLibres: "Manos libres"
        case .hastaCallar: "Hasta que te calles"
        }
    }

    var explicacion: String {
        switch self {
        case .mantener: "Hablas mientras lo mantienes pulsado. Termina al soltarlo."
        case .manosLibres: "Empieza al pulsar el atajo y termina con otro toque. Las pausas no lo cortan."
        case .hastaCallar: "Empieza al pulsar el atajo. Termina solo cuando te callas."
        }
    }
}
