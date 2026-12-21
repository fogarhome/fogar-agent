import AppKit
import Testing
@testable import FogarDesktop

/// The three ways to dictate (Sito, 2026-12-22): held, hands free, until silence.
@Suite struct GestoDictadoTests {
    private func corre(_ pasos: [GestoDictado.Evento]) -> [GestoDictado.Accion?] {
        var g = GestoDictado()
        return pasos.map { g.on($0) }
    }

    @Test func holdRecordsWhileDownAndReleaseEnds() {
        #expect(corre([.pulsa(.mantener), .suelta(.mantener), .pulsa(.mantener)])
            == [.empieza(.mantener), .termina, .empieza(.mantener)])
    }

    @Test(arguments: [ModoDictado.manosLibres, .hastaCallar])
    func onePressStartsAndTheNextEnds(_ m: ModoDictado) {
        #expect(corre([.pulsa(m), .suelta(m), .pulsa(m), .suelta(m), .pulsa(m)])
            == [.empieza(m), nil, .termina, nil, .empieza(m)])
    }

    @Test func theOtherShortcutsDoNothingDuringATake() {
        #expect(corre([.pulsa(.manosLibres), .suelta(.manosLibres), .pulsa(.mantener), .suelta(.mantener),
                       .pulsa(.hastaCallar), .pulsa(.manosLibres)])
            == [.empieza(.manosLibres), nil, nil, nil, nil, .termina])
    }

    @Test func anotherKeyCancelsOnlyWhileTheShortcutIsHeld() {
        // Right ⌥ + 2 = @ must not dictate; hands free, typing goes on.
        #expect(corre([.pulsa(.mantener), .otraTecla, .suelta(.mantener)]) == [.empieza(.mantener), .cancela, nil])
        #expect(corre([.pulsa(.manosLibres), .suelta(.manosLibres), .otraTecla]) == [.empieza(.manosLibres), nil, nil])
    }

    @Test func escapeCancelsAnyTakeAndNothingElse() {
        #expect(corre([.escape]) == [nil])
        for m in ModoDictado.allCases {
            #expect(corre([.pulsa(m), .escape, .suelta(m), .pulsa(m)]) == [.empieza(m), .cancela, nil, .empieza(m)])
        }
    }

    @Test func aTakeEndedByTheCoreLeavesTheKeyReady() {
        #expect(corre([.pulsa(.mantener), .tomaTerminada, .suelta(.mantener), .pulsa(.mantener)])
            == [.empieza(.mantener), nil, nil, .empieza(.mantener)])
    }

    private func suelta(_ m: ModoDictado, _ pasos: [Bool?]) -> [GestoDictado.Accion?] {
        var t = TeclaSuelta()
        var g = GestoDictado()
        return pasos.flatMap { p in (p.map { t.cambia(m, baja: $0) } ?? t.otra()).map { g.on($0) } }
    }

    /// `true`/`false`: the lone key down/up; `nil`: another key.
    @Test func aLoneKeyTapsOnACleanRelease() {
        #expect(suelta(.manosLibres, [true, false, true, false]) == [.empieza(.manosLibres), nil, .termina, nil])
        // Right ⌥ + 2 = @: neither starts a take nor ends the open one.
        #expect(suelta(.manosLibres, [true, nil, false]) == [])
        #expect(suelta(.manosLibres, [true, false, true, nil, false, nil]) == [.empieza(.manosLibres), nil])
    }

    @Test func aLoneKeyHeldActsAtOnceAndSurvivesALostRelease() {
        #expect(suelta(.mantener, [true, false]) == [.empieza(.mantener), .termina])
        #expect(suelta(.mantener, [true, nil, false]) == [.empieza(.mantener), .cancela, nil])
        #expect(suelta(.mantener, [true, true, false, true]) == [.empieza(.mantener), .termina, nil, .empieza(.mantener)])
    }

    @Test func twoLoneKeysAtOnceAreNobodysTap() {
        var t = TeclaSuelta()
        #expect(t.cambia(.mantener, baja: true) == [.pulsa(.mantener)])
        #expect(t.cambia(.manosLibres, baja: true) == [.otraTecla])
        #expect(t.cambia(.manosLibres, baja: false) == [])
        _ = t.cambia(.mantener, baja: false)
        // Even if a release was lost, the next tap works.
        #expect(t.cambia(.manosLibres, baja: true) == [])
        #expect(t.cambia(.manosLibres, baja: false) == [.pulsa(.manosLibres), .suelta(.manosLibres)])
    }

    @Test func aHeldKeyWhoseReleaseWasLostEndsOnTheNextPress() {
        #expect(corre([.pulsa(.mantener), .pulsa(.mantener), .suelta(.mantener)]) == [.empieza(.mantener), .termina, nil])
    }
}

@Suite struct AtajoDictadoTests {
    private let espacio: UInt16 = 49
    private let opcionDerecha: UInt16 = 61
    private let opcionIzquierda: UInt16 = 58
    /// ⌥ with the right key's own bit, as `flagsChanged` brings it.
    private let conOpcionDerecha = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x40)

    private func defaults() -> UserDefaults {
        let nombre = "atajos-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: nombre)!
        d.removePersistentDomain(forName: nombre)
        return d
    }

    @Test func theDefaultsFitTogether() {
        for (m, a) in AtajoDictado.porDefecto { #expect(a.problema(para: m, en: AtajoDictado.porDefecto) == nil) }
        #expect(AtajoDictado.porDefecto.count == ModoDictado.allCases.count)
        #expect(AtajoDictado.fn.nombre == "🌐 Fn")
        #expect(AtajoDictado(espacio, [.option, .shift]).nombre == "⌥ ⇧ Espacio")
    }

    @Test func whatWouldBreakOtherKeysIsRefused() {
        let otros = AtajoDictado.porDefecto
        // ⌘C, a letter, a left-hand modifier alone.
        #expect(AtajoDictado(8, [.command]).problema(para: .mantener, en: otros) != nil)
        #expect(AtajoDictado(8, []).problema(para: .mantener, en: otros) != nil)
        #expect(AtajoDictado(tecla: opcionIzquierda).problema(para: .mantener, en: otros) != nil)
        // Other apps' own: ⌃C, ⌥2 (@), ⌥⇧2; two of ⌃⌥⌘ are free.
        for f: NSEvent.ModifierFlags in [.control, .option, [.option, .shift], [.command, .shift]] {
            #expect(AtajoDictado(8, f).problema(para: .mantener, en: otros) != nil)
        }
        #expect(AtajoDictado(8, [.control, .option]).problema(para: .mantener, en: otros) == nil)
        // ⌥⌘Esc is the system's.
        #expect(AtajoDictado(53, [.option, .command]).problema(para: .mantener, en: [:]) != nil)
        // F5 alone is fine, but not next to a lone Fn (it is typed with it); a repeated shortcut is not.
        #expect(AtajoDictado(96, []).problema(para: .mantener, en: otros) == nil)
        #expect(AtajoDictado(96, []).problema(para: .manosLibres, en: otros) != nil)
        #expect(AtajoDictado(espacio, [.option]).problema(para: .mantener, en: otros) != nil)
        // Right ⌥ alone would start before ⌥ Espacio, in either order of choosing them.
        let derecha = AtajoDictado(tecla: opcionDerecha)
        #expect(derecha.problema(para: .mantener, en: otros) != nil)
        #expect(AtajoDictado(espacio, [.option]).problema(para: .manosLibres, en: [.mantener: derecha]) != nil)
        #expect(AtajoDictado(espacio, [.control]).problema(para: .manosLibres, en: [.mantener: derecha]) == nil)
    }

    @Test func theReaderTellsALoneModifierFromACombination() {
        var g = GrabadorAtajo()
        #expect(g.modificadora(opcionDerecha, conOpcionDerecha) == nil)
        #expect(g.modificadora(opcionDerecha, []) == .atajo(AtajoDictado(tecla: opcionDerecha)))
        // ⌥ Espacio: the release of ⌥ afterwards is not another shortcut.
        #expect(g.modificadora(opcionDerecha, conOpcionDerecha) == nil)
        #expect(g.tecla(espacio, conOpcionDerecha) == .atajo(AtajoDictado(espacio, [.option])))
        #expect(g.modificadora(opcionDerecha, []) == nil)
        // Two modifiers and no key: nothing.
        #expect(g.modificadora(56, .shift) == nil)
        #expect(g.modificadora(opcionDerecha, conOpcionDerecha.union(.shift)) == nil)
        #expect(g.modificadora(opcionDerecha, .shift) == nil)
        #expect(g.tecla(53, []) == .cancela)
        #expect(g.modificadora(63, .function) == nil)
        #expect(g.modificadora(63, []) == .atajo(.fn))
    }

    @Test func theLeftKeyIsNotTheRightOne() {
        let izquierda = NSEvent.ModifierFlags.option.rawValue | 0x20
        #expect(!AtajoDictado(tecla: opcionDerecha).pulsada(en: izquierda))
        #expect(AtajoDictado(tecla: opcionDerecha).pulsada(en: conOpcionDerecha.rawValue))
    }

    /// An edited preference never registers a plain letter or two equal shortcuts.
    @Test func badStoredShortcutsAreDropped() throws {
        let d = defaults()
        d.set(try JSONEncoder().encode([ModoDictado.mantener: AtajoDictado(8, []), .manosLibres: .fn, .hastaCallar: .fn]),
              forKey: DictadoSistema.claveAtajos)
        #expect(DictadoSistema(defaults: d).atajos == [.manosLibres: .fn])
        d.set(Data("x".utf8), forKey: DictadoSistema.claveAtajos)
        #expect(DictadoSistema(defaults: d).atajos == AtajoDictado.porDefecto)
    }

    /// Off (as by default) nothing is registered, so the shortcuts can be tried without the keyboard.
    @Test func changesAreRememberedAndRefusedOnesAreNot() {
        let d = defaults()
        let uno = DictadoSistema(defaults: d)
        #expect(uno.atajos == AtajoDictado.porDefecto)
        #expect(uno.cambiar(.hastaCallar, nil) == nil)
        #expect(uno.cambiar(.manosLibres, AtajoDictado(espacio, [.control, .option])) == nil)
        #expect(uno.cambiar(.mantener, AtajoDictado(8, [.command])) != nil)
        let otro = DictadoSistema(defaults: d)
        #expect(otro.atajos == [.mantener: .fn, .manosLibres: AtajoDictado(espacio, [.control, .option])])
    }
}
