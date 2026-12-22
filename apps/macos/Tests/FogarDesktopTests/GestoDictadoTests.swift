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
        return pasos.flatMap { p in (p.map { t.cambia(.init(codigo: 1, simple: m), baja: $0) } ?? t.otra()).map { g.on($0) } }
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
        let fn = TeclaSuelta.Tecla(codigo: 63, simple: .mantener)
        let opcion = TeclaSuelta.Tecla(codigo: 61, simple: .manosLibres)
        #expect(t.cambia(fn, baja: true) == [.pulsa(.mantener)])
        #expect(t.cambia(opcion, baja: true) == [.otraTecla])
        #expect(t.cambia(opcion, baja: false) == [])
        _ = t.cambia(fn, baja: false)
        // Even if a release was lost, the next tap works.
        #expect(t.cambia(opcion, baja: true) == [])
        #expect(t.cambia(opcion, baja: false) == [.pulsa(.manosLibres), .suelta(.manosLibres)])
    }

    /// 🌐 Fn held and tapped twice, at the times given; `nil`: another key.
    private func fnDoble(_ simple: ModoDictado?, _ pasos: [(Bool?, Double)]) -> [GestoDictado.Accion] {
        var t = TeclaSuelta()
        var g = GestoDictado()
        let k = TeclaSuelta.Tecla(codigo: 63, simple: simple, doble: .manosLibres)
        return pasos.flatMap { baja, cuando in
            let eventos = baja.map { t.cambia(k, baja: $0, en: cuando, enCurso: g.enCurso) } ?? t.otra()
            return eventos.compactMap { g.on($0) }
        }
    }

    @Test func twoTapsStartHandsFreeAndOneMoreEndsIt() {
        let toque: [(Bool?, Double)] = [(true, 0), (false, 0.1)]
        let dos: [(Bool?, Double)] = toque + [(true, 0.3), (false, 0.4)]
        #expect(fnDoble(.mantener, dos) == [.empieza(.mantener), .termina, .empieza(.manosLibres)])
        #expect(fnDoble(.mantener, dos + [(true, 9), (false, 9.1)]) == [.empieza(.mantener), .termina, .empieza(.manosLibres), .termina])
        // The key only for two taps: one does nothing.
        #expect(fnDoble(nil, toque) == [])
        #expect(fnDoble(nil, dos + [(true, 9), (false, 9.1)]) == [.empieza(.manosLibres), .termina])
        // The tap that ends it is not the first of another two.
        #expect(fnDoble(nil, dos + [(true, 9), (false, 9.1), (true, 9.2), (false, 9.3)]) == [.empieza(.manosLibres), .termina])
    }

    /// The take failed while the key that would end it was down.
    @Test func theEndingTapOfALostTakeStartsNothing() {
        var t = TeclaSuelta()
        let k = TeclaSuelta.Tecla(codigo: 63, simple: .mantener, doble: .manosLibres)
        #expect(t.cambia(k, baja: true, en: 9, enCurso: .manosLibres) == [])
        #expect(t.cambia(k, baja: false, en: 9.1, enCurso: nil) == [])
    }

    @Test func whatIsNotTwoQuickTapsIsNotHandsFree() {
        let dictados: [GestoDictado.Accion] = [.empieza(.mantener), .termina, .empieza(.mantener), .termina]
        // Too far apart; and the end of a dictation held, then another one.
        #expect(fnDoble(.mantener, [(true, 0), (false, 0.1), (true, 0.6), (false, 0.7)]) == dictados)
        #expect(fnDoble(.mantener, [(true, 0), (false, 3), (true, 3.1), (false, 5)]) == dictados)
        // Fn + arrow, twice; and a key typed between the two taps.
        #expect(fnDoble(nil, [(true, 0), (nil, 0.05), (false, 0.1), (true, 0.2), (nil, 0.25), (false, 0.3)]) == [])
        #expect(fnDoble(nil, [(true, 0), (false, 0.1), (nil, 0.2), (true, 0.3), (false, 0.4)]) == [])
        // The second press was for another shortcut.
        #expect(fnDoble(nil, [(true, 0), (false, 0.1), (true, 0.2), (nil, 0.3), (false, 0.4)]) == [.empieza(.manosLibres), .cancela])
        // Hands free, Fn + arrow moves the cursor and the take goes on.
        #expect(fnDoble(nil, [(true, 0), (false, 0.1), (true, 0.2), (false, 0.3), (true, 5), (nil, 5.1), (false, 5.2)])
            == [.empieza(.manosLibres)])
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
        let otros: [ModoDictado: AtajoDictado] = [.mantener: .fn, .manosLibres: AtajoDictado(espacio, [.option]),
                                                  .hastaCallar: AtajoDictado(espacio, [.option, .shift])]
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

    @Test func twoTapsFitOnlyNextToTheHeldOne() throws {
        let doble = AtajoDictado.fn.deDosToques
        #expect(doble.nombre == "🌐 Fn dos veces" && doble.teclas == ["🌐 Fn", "🌐 Fn"])
        #expect(doble.problema(para: .manosLibres, en: [.mantener: .fn]) == nil)
        #expect(AtajoDictado.fn.problema(para: .mantener, en: [.manosLibres: doble]) == nil)
        // One tap would always come before the two.
        #expect(doble.problema(para: .manosLibres, en: [.hastaCallar: .fn]) != nil)
        #expect(AtajoDictado.fn.problema(para: .hastaCallar, en: [.manosLibres: doble]) != nil)
        #expect(doble.problema(para: .hastaCallar, en: [.manosLibres: doble]) != nil)
        #expect(doble.problema(para: .mantener, en: [:]) != nil)
        #expect(AtajoDictado(espacio, [.option]).deDosToques.problema(para: .manosLibres, en: [:]) != nil)
        // Stored before two taps existed.
        let viejo = Data(#"{"tecla":63,"modificadoras":0}"#.utf8)
        #expect(try JSONDecoder().decode(AtajoDictado.self, from: viejo) == .fn)
        #expect(try JSONDecoder().decode(AtajoDictado.self, from: JSONEncoder().encode(doble)) == doble)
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

    private func opcion(_ baja: Bool) -> NSEvent {
        NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: baja ? conOpcionDerecha : [], timestamp: 0,
                         windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                         isARepeat: false, keyCode: opcionDerecha)!
    }

    @Test func theSettingsReadOneTapOrTwo() async throws {
        let m = DictadoSistema(defaults: defaults(), enPantalla: false)
        let derecha = AtajoDictado(tecla: opcionDerecha)
        #expect(m.cambiar(.hastaCallar, nil) == nil)
        m.leer(.manosLibres)
        for baja in [true, false] { _ = m.leida(opcion(baja)) }
        #expect(await esperar { m.leyendo == nil })
        #expect(m.atajos[.manosLibres] == derecha)
        m.leer(.manosLibres)
        for baja in [true, false, true] { _ = m.leida(opcion(baja)) }
        try await Task.sleep(for: .milliseconds(700)) // The second one, held longer than the wait.
        #expect(m.leyendo == .manosLibres)
        _ = m.leida(opcion(false))
        #expect(m.leyendo == nil && m.atajos[.manosLibres] == derecha.deDosToques)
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
