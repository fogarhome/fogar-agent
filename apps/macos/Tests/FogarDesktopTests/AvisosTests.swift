import AppKit
import FogarWire
import SwiftUI
import Testing
@testable import FogarDesktop

private let t0 = Date(timeIntervalSince1970: 1_800_000_000) // Friday 15 January 2027, 8:00 UTC
private let utc = TimeZone(identifier: "UTC")!

nonisolated private func aviso(_ id: String = "a", _ texto: String? = "Llamar al taller", kind: WireAlertKind = .reminder, hace: Int = 0, late: Bool = false,
                   ring: Bool = true, hasta: Int? = nil, home: Bool = false, voz: WireListenState? = nil,
                   resultado: WireOrderOutcome? = nil, fijo: Bool = false) -> WireAlert {
    WireAlert(id: id, kind: kind, text: texto, due_ms: 1_800_000_000_000 - hace * 1000, late: late, ring: ring,
              ring_until_ms: hasta.map { 1_800_000_000_000 + $0 * 1000 }, home: home, conversation: "c1", voice: voz,
              outcome: resultado, sticky: fijo)
}

/// An order's: silent, as they come unless the person chose a voice.
nonisolated private func encargo(_ id: String = "e", _ resultado: WireOrderOutcome? = .done, hace: Int = 0, ring: Bool = false,
                                 fijo: Bool = false) -> WireAlert {
    aviso(id, "Correo", kind: .order, hace: hace, ring: ring, hasta: 600, resultado: resultado, fijo: fijo)
}

/// Settings of their own, empty.
@MainActor private func ajustes(_ nombre: String = #function) -> UserDefaults {
    let d = UserDefaults(suiteName: "avisos-\(nombre)")!
    d.removePersistentDomain(forName: "avisos-\(nombre)")
    return d
}

/// «Recibir avisos en este Mac».
@MainActor private func recibeAvisos(_ m: Avisos, _ si: Bool?) { m.link.recibir(.conversation(vista([], avisos: si))) }

/// Waits are recorded, and end when the test says.
@MainActor private final class Reloj {
    var ahora = t0
    private(set) var plazos: [Duration] = []
    private var esperan: [CheckedContinuation<Void, Never>] = []

    func dormir(_ d: Duration) async {
        plazos.append(d)
        await withCheckedContinuation { esperan.append($0) }
    }

    func vencer() {
        let e = esperan
        esperan = []
        e.forEach { $0.resume() }
    }
}

/// Notification Center, without macOS's.
@MainActor private final class CentroFalso: CentroAvisos {
    var alResponder: (String, RespuestaAviso) -> Void = { _, _ in }
    private(set) var tiene: [String: String?] = [:]
    func poner(_ a: WireAlert, fallo: String?) { tiene.updateValue(fallo, forKey: a.id) }
    func quitar(_ id: String) { tiene.removeValue(forKey: id) }
    func conservar(_ ids: Set<String>) { tiene = tiene.filter { ids.contains($0.key) } }
}

/// The model with alerts pushed by hand, without an agent or a panel.
@MainActor private func modelo(_ r: Reloj, _ d: UserDefaults? = nil, centro: CentroFalso? = nil) -> Avisos {
    Avisos(link: ConversationLink(socketPath: "/nonexistent"), enPantalla: false, centro: centro, defaults: d ?? ajustes("modelo"),
           ahora: { r.ahora }, dormir: { await r.dormir($0) })
}

@MainActor private func llegan(_ m: Avisos, _ a: [WireAlert]?) { m.link.recibir(.alerts(WireAlerts(alerts: a))) }

@Suite struct AvisoFlotante {
    @Test func soloSeAbreElQueSuenaAqui() {
        let r = Reloj(), m = modelo(r)
        llegan(m, [aviso(ring: false), aviso("b", hasta: -1)])
        #expect(!m.abierto, "it does not ring here, or no longer")
        #expect(m.alertas.count == 2, "both wait in the list")
        llegan(m, [aviso("c", hasta: 1)])
        #expect(m.flotante?.id == "c")
        r.vencer()
    }

    @Test func nuncaDosVecesElMismo() {
        let r = Reloj(), m = modelo(r)
        llegan(m, [aviso()])
        m.enVista(true)
        m.cerrar()
        #expect(m.alertas.map(\.id) == ["a"], "closing is not «seen»")
        llegan(m, [aviso()])
        llegan(m, nil)
        llegan(m, [aviso()])
        #expect(!m.abierto)
        r.vencer()
    }

    @Test func seCierraALosOchoSegundosSiNadieLoRetiene() async {
        let r = Reloj(), m = modelo(r)
        llegan(m, [aviso()])
        #expect(m.plazo == nil, "not on screen yet")
        m.enVista(true)
        #expect(m.plazo == .seconds(8))
        #expect(await esperar { r.plazos == [.seconds(8)] })
        m.puntero(encima: true)
        #expect(m.plazo == nil)
        r.vencer()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(m.abierto, "the pointer is on it")
        m.puntero(encima: false)
        m.lector(encima: true)
        #expect(m.plazo == nil, "VoiceOver is on it")
        m.lector(encima: false)
        m.enfocar()
        #expect(m.plazo == nil && m.conTeclado, "the keyboard is on it")
        m.teclado(false)
        #expect(m.plazo == .seconds(8), "a whole wait again")
        try? await Task.sleep(for: .milliseconds(50))
        r.vencer()
        #expect(await esperar { !m.abierto })
        #expect(m.alertas.count == 1)
    }

    /// Closed or ignored, it is kept; opened or seen anywhere, it is not.
    @Test func cerradoOIgnoradoQuedaEnElCentro() async {
        let r = Reloj(), c = CentroFalso(), m = modelo(r, centro: c)
        llegan(m, [aviso("a", hace: 9), aviso("b", hace: 5), aviso("c")])
        m.enVista(true)
        #expect(c.tiene.isEmpty, "still on the panel")
        m.descartar()
        #expect(Set(c.tiene.keys) == ["a"] && m.flotante?.id == "b")
        m.enVista(true)
        #expect(await esperar { !r.plazos.isEmpty })
        #expect(await esperar { r.vencer(); return m.flotante?.id == "c" })
        #expect(Set(c.tiene.keys) == ["a", "b"])
        m.enVista(true)
        m.abrir(m.alertas[0])
        #expect(!m.abierto && Set(c.tiene.keys) == ["a", "b"], "its chat is open: nothing to keep")
        llegan(m, [aviso("b", hace: 5), aviso("c")])
        #expect(Set(c.tiene.keys) == ["b"], "seen on another device")
        llegan(m, nil)
        #expect(Set(c.tiene.keys) == ["b"], "the agent restarted: not known is not seen")
        m.olvidarCuenta()
        #expect(c.tiene.isEmpty)
        r.vencer()
    }

    /// The agent restarts with an alert in view: it comes back with the list.
    @Test func elQueEstabaALaVistaVuelveTrasReiniciarElAgente() {
        let r = Reloj(), m = modelo(r)
        llegan(m, [aviso()])
        m.enVista(true)
        llegan(m, nil)
        #expect(!m.abierto)
        llegan(m, [aviso()])
        #expect(m.flotante?.id == "a")
        r.vencer()
    }

    @Test func losQueDejanDeSonarBloqueadoQuedanTodosEnElCentro() {
        let r = Reloj(), c = CentroFalso(), m = modelo(r, centro: c)
        llegan(m, [aviso("a", kind: .timer, hasta: 600), aviso("b", kind: .timer, hasta: 600)])
        m.enVista(false)
        r.ahora = t0.addingTimeInterval(601)
        m.enVista(true)
        #expect(!m.abierto && Set(c.tiene.keys) == ["a", "b"])
        r.vencer()
    }

    /// The agent says itself that they no longer ring, before the screen is unlocked.
    @Test func tambienSiElAgenteLosCallaAntesDeDesbloquear() {
        let r = Reloj(), c = CentroFalso(), m = modelo(r, centro: c)
        llegan(m, [aviso("a", kind: .timer), aviso("b", kind: .timer), aviso("nunca", ring: false)])
        m.enVista(false)
        llegan(m, [aviso("a", kind: .timer, ring: false), aviso("b", kind: .timer, ring: false), aviso("nunca", ring: false)])
        m.enVista(true)
        #expect(!m.abierto && Set(c.tiene.keys) == ["a", "b"], "the one that never rang here is not kept")
        r.vencer()
    }

    /// Behind an order's card, a timer rings and stops with the screen locked.
    @Test func elQueCallaDetrasDeUnEncargoTambienQueda() {
        let r = Reloj(), c = CentroFalso(), m = modelo(r, centro: c)
        recibeAvisos(m, true)
        llegan(m, [encargo()])
        m.enVista(false)
        llegan(m, [encargo(), aviso("t", kind: .timer, hasta: 600)])
        r.ahora = t0.addingTimeInterval(601)
        m.enVista(true)
        #expect(m.flotante?.id == "e")
        m.descartar()
        #expect(!m.abierto && Set(c.tiene.keys) == ["e", "t"])
        r.vencer()
    }

    @Test func deLaCuentaQueSaleNoSeGuardaNada() {
        let r = Reloj(), c = CentroFalso(), m = modelo(r, centro: c)
        llegan(m, [aviso()])
        m.enVista(true)
        m.olvidarCuenta()
        m.descartar()
        #expect(c.tiene.isEmpty)
        r.vencer()
    }

    /// 500 characters are not read in eight seconds.
    @Test func unTextoLargoSinVozEsperaALeerse() {
        let r = Reloj(), m = modelo(r)
        llegan(m, [aviso("a", String(repeating: "a", count: 360))])
        m.enVista(true)
        #expect(m.plazo == .seconds(20))
        r.vencer()
    }

    /// The agent moves the one being heard to the front; the rows and the queue stay put.
    @Test func elOrdenNoDependeDelAgente() {
        let r = Reloj(), m = modelo(r)
        let a = aviso("a", hace: 9), b = aviso("b", hace: 9), c = aviso("c")
        for orden in [[a, b, c], [b, c, a], [c, b, a]] {
            llegan(m, orden)
            #expect(m.alertas.map(\.id) == ["c", "b", "a"])
            #expect(m.flotante?.id == "a")
            llegan(m, []) // Not seen yet: it opens again.
        }
        r.vencer()
    }

    /// VoiceOver stays on the card when another alert follows, and lets go when it fades.
    @Test func elLectorRetieneTambienElSiguiente() {
        let r = Reloj(), m = modelo(r)
        llegan(m, [aviso(hace: 9), aviso("b")])
        m.enVista(true)
        m.lector(encima: true)
        m.descartar()
        m.enVista(true)
        #expect(m.flotante?.id == "b" && m.plazo == nil)
        m.cerrar()
        m.borrado()
        llegan(m, [aviso("c")])
        m.enVista(true)
        #expect(m.plazo == .seconds(8))
        r.vencer()
    }

    /// A click or a key from before the alert could be read, or a held key, does not answer it.
    @Test func loPulsadoAntesDeTiempoNoCuenta() {
        #expect(!PanelAviso.acepta(10, desde: nil), "still fading in")
        #expect(!PanelAviso.acepta(10, desde: 10.5))
        #expect(PanelAviso.acepta(10.5, desde: 10.5))
        #expect(!PanelAviso.acepta(11, desde: 10.5, repetida: true))
    }

    @Test func deslizarLoQuitaYLaLecturaNo() {
        var d = Deslizamiento()
        #expect(d.mover(x: 5, y: 1) == .sigue(5))
        #expect(d.soltar() == .vuelve, "too short")
        #expect(d.mover(x: 80, y: 40) == .sigue(85), "still sideways")
        #expect(d.soltar() == .fuera)
        var izquierda = Deslizamiento()
        #expect(izquierda.mover(x: -90, y: 0) == .sigue(0) && izquierda.soltar() == .vuelve)
        var lectura = Deslizamiento()
        #expect(lectura.mover(x: 1, y: 6) == nil && lectura.mover(x: 90, y: 0) == nil && lectura.soltar() == nil)
    }

    /// A voice that never came out was not heard: the text still has its reading time.
    @Test func unaVozQueFallaNoAcortaLaLectura() {
        let r = Reloj(), m = modelo(r)
        let largo = String(repeating: "a", count: 360)
        llegan(m, [aviso("a", largo)])
        m.enVista(true)
        for v in [WireListenState.loading, .noVoice] { llegan(m, [aviso("a", largo, voz: v)]) }
        #expect(m.plazo == .seconds(20))
        r.vencer()
    }

    @Test func vistoEnOtroSitioLoCierraYPasaAlSiguiente() {
        let r = Reloj(), m = modelo(r)
        llegan(m, [aviso("nuevo"), aviso("viejo", hace: 60), aviso("lista", ring: false)])
        #expect(m.flotante?.id == "viejo" && m.enCola == 1)
        m.enVista(true)
        llegan(m, [aviso("nuevo"), aviso("lista", ring: false)])
        #expect(m.flotante?.id == "nuevo" && m.enCola == 0)
        llegan(m, [aviso("lista", ring: false)])
        #expect(!m.abierto)
        r.vencer()
    }

    @Test func siDejaDeSonarConLaPantallaBloqueadaEsperaEnLaLista() {
        let r = Reloj(), m = modelo(r)
        llegan(m, [aviso(kind: .timer, hasta: 600)])
        m.enVista(false)
        r.ahora = t0.addingTimeInterval(601)
        m.enVista(true)
        #expect(!m.abierto && m.alertas.count == 1)
    }

    @Test func sinLaFuncionNoHayNada() {
        let r = Reloj(), m = modelo(r)
        #expect(!m.disponible)
        llegan(m, [])
        #expect(m.disponible && !m.abierto)
        llegan(m, [aviso()])
        llegan(m, nil)
        #expect(!m.disponible && !m.abierto)
    }

    /// The panel is as big as its card, and never reaches the dictation's on the smallest screen.
    @Test(.sinCompetir) func elPanelNoPisaElDelDictado() {
        let r = Reloj(), m = modelo(r)
        llegan(m, [aviso("a", String(repeating: "palabra ", count: 62), late: true)])
        let t = NSHostingView(rootView: ContenidoAviso(modelo: m)).fittingSize
        #expect(t.width == PanelAviso.ancho && t.height > 100)
        let zona = CGRect(x: 0, y: 0, width: 1024, height: 600)
        let marco = PanelAviso.marco(t, en: zona)
        #expect(zona.contains(marco))
        #expect(!marco.intersects(CGRect(x: 512 - 230, y: 16, width: 460, height: 210)))
    }
}

/// The alerts of the orders the agent did by itself.
@Suite(.serialized) struct AvisoDeEncargo {
    @Test func calladoSaleSoloDondeSeRecibenLosAvisos() {
        let r = Reloj(), m = modelo(r)
        llegan(m, [encargo()])
        #expect(!m.abierto && m.alertas.count == 1, "not known yet: it waits in the list")
        recibeAvisos(m, false)
        #expect(!m.abierto)
        recibeAvisos(m, true)
        #expect(m.flotante?.id == "e", "also when the switch arrives after the alert")
        llegan(m, [aviso("t", ring: false)])
        #expect(!m.abierto, "a reminder that does not ring here still waits")
        r.vencer()
    }

    @Test func seRecogeSoloYNoVuelveAlReiniciar() async {
        let r = Reloj(), d = ajustes(), m = modelo(r, d)
        recibeAvisos(m, true)
        llegan(m, [encargo(hace: 3600)])
        m.enVista(true)
        #expect(m.plazo == .seconds(8))
        #expect(await esperar { !r.plazos.isEmpty })
        r.vencer()
        #expect(await esperar { !m.abierto })
        #expect(m.alertas.count == 1, "still unseen")

        let otra = modelo(r, d)
        recibeAvisos(otra, true)
        llegan(otra, nil)
        llegan(otra, [encargo(hace: 3600), encargo("nuevo")])
        #expect(otra.flotante?.id == "nuevo" && otra.enCola == 0)
        otra.enVista(true)
        r.vencer()
        let tercera = modelo(r, d)
        recibeAvisos(tercera, true)
        llegan(tercera, [encargo(hace: 3600), encargo("nuevo")])
        #expect(!tercera.abierto, "the first one is not forgotten")
        // Another account's list in between does not bring them back either.
        llegan(tercera, [encargo("tres")])
        tercera.enVista(true)
        #expect(d.stringArray(forKey: Avisos.claveRecogidos) == ["e", "nuevo", "tres"])
        r.vencer()
    }

    /// Orders piled up behind a locked screen do not go before a timer that rings.
    @Test func loQueSuenaVaDelanteDeLosCallados() {
        let r = Reloj(), m = modelo(r)
        recibeAvisos(m, true)
        llegan(m, [encargo("viejo", hace: 7200), encargo("otro", hace: 3600), aviso("t", kind: .timer, hasta: 600)])
        #expect(m.flotante?.id == "t")
        m.enVista(true)
        m.descartar()
        #expect(m.flotante?.id == "viejo")
    }

    /// A pointer left on a silent one does not keep a timer waiting; on one that rings it still holds.
    @Test func elPunteroNoRetieneAUnoCalladoSiOtroSuena() {
        let r = Reloj(), m = modelo(r)
        recibeAvisos(m, true)
        llegan(m, [encargo()])
        m.enVista(true)
        m.puntero(encima: true)
        #expect(m.plazo == nil)
        llegan(m, [encargo(), encargo("otro")])
        #expect(m.plazo == nil, "another silent one can wait")
        llegan(m, [encargo(), aviso("t", kind: .timer, hasta: 600)])
        #expect(m.plazo == .seconds(8))
        m.descartar()
        m.enVista(true)
        llegan(m, [aviso("t", kind: .timer, hasta: 600), aviso("t2", kind: .timer, hasta: 600)])
        #expect(m.flotante?.id == "t" && m.plazo == nil)
        // One that stays, about to be pressed, does not leave for a silent one.
        let n = modelo(r)
        recibeAvisos(n, true)
        llegan(n, [encargo(fijo: true)])
        n.enVista(true)
        n.puntero(encima: true)
        llegan(n, [encargo(fijo: true), encargo("f")])
        #expect(n.plazo == nil)
        n.puntero(encima: false)
        #expect(n.plazo == .zero)
        r.vencer()
    }

    /// One that stays in silence for hours does not leave unheard another that stays and has a voice.
    @Test func elFijoConVozSaleDelanteDelFijoCallado() async {
        let r = Reloj(), m = modelo(r)
        let callado = encargo(hace: 60, fijo: true), conVoz = encargo("v", ring: true, fijo: true)
        recibeAvisos(m, true)
        llegan(m, [callado])
        m.enVista(true)
        m.puntero(encima: true)
        llegan(m, [callado, conVoz])
        #expect(await esperar { r.plazos == [.zero] })
        r.vencer()
        #expect(await esperar { m.flotante?.id == "v" })
        m.puntero(encima: false)
        m.enVista(true)
        #expect(m.plazo == nil, "both said: no coming and going")
        llegan(m, [callado, conVoz, encargo("f")])
        #expect(m.plazo == .seconds(8), "time for its voice to start")
        m.descartar()
        m.enVista(true)
        m.descartar()
        #expect(m.flotante?.id == "e")
        // Both at once.
        let n = modelo(r)
        recibeAvisos(n, true)
        llegan(n, [callado, conVoz])
        #expect(n.flotante?.id == "v")
        r.vencer()
    }

    @Test func dejarDeRecibirlosLosRetira() {
        let r = Reloj(), m = modelo(r)
        recibeAvisos(m, true)
        llegan(m, [encargo(fijo: true)])
        m.enVista(true)
        recibeAvisos(m, nil)
        #expect(m.abierto, "not known: it stays")
        recibeAvisos(m, false)
        #expect(!m.abierto && m.alertas.count == 1)
    }

    @Test func daTiempoALeerElEstado() {
        let r = Reloj(), m = modelo(r)
        recibeAvisos(m, true)
        let largo = aviso("e", String(repeating: "a", count: 140), kind: .order, ring: false, resultado: .unconfirmed)
        llegan(m, [largo])
        m.enVista(true)
        #expect(m.plazo == .seconds(Double(140 + Textos.estado(largo)!.count) / 18))
        r.vencer()
    }

    @Test func elQueSeQuedaEsperaALaPersonaTambienTrasReiniciar() {
        let r = Reloj(), d = ajustes(), m = modelo(r, d)
        recibeAvisos(m, true)
        llegan(m, [encargo(ring: true, fijo: true)])
        m.enVista(true)
        #expect(m.plazo == nil)
        r.ahora = t0.addingTimeInterval(3600)
        m.enVista(false)
        m.enVista(true)
        #expect(m.abierto && r.plazos.isEmpty, "also when it no longer rings")
        let otra = modelo(r, d)
        recibeAvisos(otra, true)
        llegan(otra, [encargo(fijo: true)])
        #expect(otra.abierto, "nobody took it away")
        otra.enVista(true)
        otra.descartar()
        #expect(!otra.abierto && otra.alertas.count == 1)
        let tercera = modelo(r, d)
        recibeAvisos(tercera, true)
        llegan(tercera, [encargo(fijo: true)])
        #expect(!tercera.abierto)
    }

    /// One that stays must never hide a timer that rings.
    @Test func elQueSeQuedaCedeElSitioYVuelve() async {
        let r = Reloj(), m = modelo(r)
        recibeAvisos(m, true)
        llegan(m, [encargo(hace: 60, fijo: true)])
        m.enVista(true)
        m.puntero(encima: true)
        llegan(m, [encargo(hace: 60, fijo: true), aviso("t", kind: .timer, hasta: 600)])
        // The pointer may have been left there: it does not keep the timer waiting, unheard.
        #expect(await esperar { r.plazos == [.zero] })
        r.vencer()
        #expect(await esperar { m.flotante?.id == "t" })
        m.enVista(true)
        m.descartar()
        #expect(m.flotante?.id == "e", "it comes back")
        // Two that stay: the first one, until it is dealt with.
        llegan(m, [encargo(hace: 60, fijo: true), encargo("f", fijo: true)])
        m.enVista(true)
        #expect(m.flotante?.id == "e" && m.enCola == 1 && m.plazo == nil)
        // Both at once: what does not stay goes first.
        let n = modelo(r)
        recibeAvisos(n, true)
        llegan(n, [encargo(hace: 60, fijo: true), encargo("f")])
        #expect(n.flotante?.id == "f")
        r.vencer()
    }

    @Test(arguments: [false, true]) func abrirElChatRecogeElAviso(_ fijo: Bool) {
        let r = Reloj(), m = modelo(r)
        var abiertas: [String] = []
        m.alAbrir = { abiertas.append($0) }
        recibeAvisos(m, true)
        llegan(m, [encargo(fijo: fijo)])
        m.enVista(true)
        m.abrir(m.alertas[0])
        #expect(abiertas == ["c1"] && !m.abierto && m.alertas.count == 1, "put away, not seen")
        llegan(m, [encargo(fijo: fijo)])
        #expect(!m.abierto)
    }

    @Test func cadaFinalSeEntiende() {
        let todos: [WireOrderOutcome?] = [.done, .failed, .unconfirmed, .waiting, .paused, .limit, nil]
        let frases = todos.map { Textos.estado(encargo("e", $0)) }
        #expect(Set(frases).count == todos.count && !frases.contains(nil))
        #expect(Textos.estado(aviso()) == nil)
        // One that never started has no chat to look at.
        let sinChat = WireAlert(id: "e", kind: .order, text: "Correo", due_ms: 0, late: false, ring: false, ring_until_ms: nil,
                                home: false, conversation: nil, voice: nil, outcome: .failed, sticky: false)
        #expect(Textos.estado(sinChat)?.contains("chat") == false)
        #expect(Textos.cabecera(encargo(), ahora: t0, zona: utc) == "Encargo")
        let tarde = aviso("e", "Correo", kind: .order, hace: 86_400, late: true)
        #expect(Textos.cabecera(tarde, ahora: t0, zona: utc) == "Encargo · ayer a las 8:00")
        #expect(Textos.anuncio(encargo("e", .waiting), ahora: t0).contains("permiso"))
    }
}

/// Over a real socket, with an agent that answers like the core.
@Suite(.serialized) struct AvisosPorElSocket {
    private func montar(_ registro: Registro, _ alertas: [WireAlert],
                        cerrarTras: (@Sendable (WireRequest) -> Bool)? = nil, centro: CentroFalso? = nil, _ propia: @escaping @Sendable (WireRequest) -> [WireResponse]?)
        async throws -> (FakeAgent, Avisos, Reloj) {
        let base = agenteConversacion(registro)
        let agent = try FakeAgent(cerrarTras: cerrarTras) { req in
            if let r = propia(req) { registro.anotar(req); return r }
            if case .watchAlerts = req {
                registro.anotar(req)
                return [.alertsSubscribed, .alerts(WireAlerts(alerts: alertas)), .automations(WireAutomations(automations: []))]
            }
            return base(req)
        }
        try await Task.sleep(for: .milliseconds(200))
        let r = Reloj()
        let link = ConversationLink(socketPath: agent.path, verificacion: .rutaYUsuario)
        let m = Avisos(link: link, enPantalla: false, centro: centro, defaults: ajustes("socket"), ahora: { r.ahora }, dormir: { await r.dormir($0) })
        link.start()
        return (agent, m, r)
    }

    @Test func laVozSoloEmpiezaConElAvisoALaVista() async throws {
        let registro = Registro()
        let visto = WireRequest.alertShown(WireAlertId(id: "a"))
        let (agent, m, r) = try await montar(registro, [aviso(), aviso("b")]) { req in
            switch req {
            // The push comes before the answer: it must not take its place.
            case .alertShown(let x) where x.id == "a":
                [.alerts(WireAlerts(alerts: [aviso(voz: .playing), aviso("b")])), .alertDone]
            case .alertShown: [.alertDone]
            case .alertSeen: [.alertDone]
            default: nil
            }
        }
        defer { m.link.stop(); r.vencer(); _ = agent }
        #expect(await esperar { m.abierto })
        try await Task.sleep(for: .milliseconds(100))
        #expect(registro.cuantos(visto) == 0)
        m.enVista(true)
        m.enVista(true)
        #expect(await esperar { m.flotante.map(m.hablando) == true })
        #expect(m.plazo == nil, "it speaks")
        #expect(registro.cuantos(visto) == 1)
        await m.hecho("a")
        #expect(m.flotante?.id == "b", "the next one")
        m.enVista(true)
        #expect(await esperar { registro.cuantos(.alertShown(WireAlertId(id: "b"))) == 1 })
        #expect(try await m.link.pedir(.cancelTurn) == .turnCancelSent, "the answers keep their order")
    }

    /// The voice asked for goes on from the first `loading` to its end, locked or closed with Esc.
    @Test(arguments: [false, true]) func laVozPedidaSigueYLaOtraNo(_ esc: Bool) async throws {
        let registro = Registro()
        let (agent, m, r) = try await montar(registro, [aviso()]) { req in
            switch req {
            case .alertShown: [.alertDone]
            case .stopListening: [.listenStopped]
            case .listenAlert: [.listenStarted]
            default: nil
            }
        }
        defer { m.link.stop(); r.vencer(); _ = agent }
        #expect(await esperar { m.abierto })
        m.enVista(true)
        await m.escuchar("a")
        for v in [WireListenState.loading, .playing] { llegan(m, [aviso(voz: v)]) }
        if esc { m.descartar() } else { m.pantallaApagada() }
        llegan(m, [aviso(voz: .playing)])
        try await Task.sleep(for: .milliseconds(200))
        #expect(registro.cuantos(.stopListening) == 0, "asked for: it plays on")
        // It ended; one nobody asked for does not play unseen.
        llegan(m, [aviso()])
        llegan(m, [aviso(voz: .loading)])
        #expect(await esperar { registro.cuantos(.stopListening) == 1 })
    }

    /// From one alert's voice to another's: the old one still «speaks» until the next push.
    @Test(arguments: [false, true]) func cambiarDeVozNoCallaLaNueva(_ rechaza: Bool) async throws {
        let registro = Registro()
        func v(_ y: WireListenState?, _ x: WireListenState?) -> [WireAlert] {
            [aviso("y", ring: false, voz: y), aviso("x", ring: false, voz: x)]
        }
        let mientras = v(.playing, nil)
        let (agent, m, r) = try await montar(registro, v(nil, nil)) { req in
            switch req {
            case .listenAlert(let a) where a.id == "y": [.listenStarted]
            // A push from before the change, then the answer.
            case .listenAlert: [.alerts(WireAlerts(alerts: mientras)),
                                rechaza ? .actionRefused(WireActionRefused(reason: .notReady)) : .listenStarted]
            case .stopListening: [.listenStopped]
            default: nil
            }
        }
        defer { m.link.stop(); r.vencer(); _ = agent }
        #expect(await esperar { m.alertas.count == 2 })
        await m.escuchar("y")
        llegan(m, mientras)
        await m.escuchar("x")
        m.pantallaApagada()
        llegan(m, rechaza ? mientras : v(nil, .loading))
        try await Task.sleep(for: .milliseconds(200))
        #expect(registro.cuantos(.stopListening) == 0, "the one asked for goes on, new or old")
        // Neither was asked for any more.
        llegan(m, v(nil, nil))
        llegan(m, mientras)
        #expect(await esperar { registro.cuantos(.stopListening) == 1 })
    }

    /// Esc before the agent said the voice was loading, and during the fade-in.
    @Test func cerradoAntesDeTiempoNiSuenaNiVuelve() async throws {
        let registro = Registro()
        let (agent, m, r) = try await montar(registro, [aviso()]) { req in
            if case .stopListening = req { [.listenStopped] } else { nil }
        }
        defer { m.link.stop(); r.vencer(); _ = agent }
        #expect(await esperar { m.abierto })
        m.descartar()
        #expect(!m.abierto)
        llegan(m, [aviso(voz: .loading)])
        #expect(!m.abierto)
        #expect(await esperar { registro.cuantos(.stopListening) == 1 })
    }

    @Test func trasReconectarSeRepiteQueEstaALaVista() async throws {
        let registro = Registro()
        let visto = WireRequest.alertShown(WireAlertId(id: "a"))
        let (agent, m, r) = try await montar(registro, [aviso()], cerrarTras: { $0 == visto && registro.cuantos(visto) == 1 }) { req in
            if case .alertShown = req { [.alertDone] } else { nil }
        }
        defer { m.link.stop(); r.vencer(); _ = agent }
        #expect(await esperar { m.abierto })
        m.enVista(true)
        #expect(await esperar { registro.cuantos(visto) == 2 })
        llegan(m, [aviso()])
        try await Task.sleep(for: .milliseconds(200))
        #expect(registro.cuantos(visto) == 2, "once for each reconnection")
        #expect(m.abierto)
    }

    /// Signed out: another view's push does not count as the alerts'.
    @Test func alSalirNoQuedanLosAvisosDeLaCuenta() async throws {
        let (agent, m, r) = try await montar(Registro(), [aviso()]) { _ in nil }
        defer { r.vencer(); _ = agent }
        #expect(await esperar { m.abierto })
        m.link.olvidarCuenta()
        m.link.recibir(.conversation(vista([])))
        #expect(m.alertas.count == 1, "the agent empties them itself")
        m.link.stop()
        #expect(await esperar { !m.disponible })
        #expect(!m.abierto)
    }

    @Test func escapeCallaLaVozYPasaAlSiguiente() async throws {
        let registro = Registro()
        let (agent, m, r) = try await montar(registro, [aviso(hace: 9, voz: .playing), aviso("b")]) { req in
            switch req {
            case .alertShown: [.alertDone]
            case .stopListening: [.listenStopped]
            default: nil
            }
        }
        defer { m.link.stop(); r.vencer(); _ = agent }
        #expect(await esperar { m.flotante?.id == "a" })
        m.enVista(true)
        m.descartar()
        #expect(m.flotante?.id == "b" && m.alertas.count == 2)
        #expect(await esperar { registro.cuantos(.stopListening) == 1 })
    }

    @Test func loQueFallaSeDiceYElAvisoSigue() async throws {
        let (agent, m, r) = try await montar(Registro(), [aviso()]) { req in
            switch req {
            case .alertShown: [.alertDone]
            case .snoozeAlert: [.actionRefused(WireActionRefused(reason: .limitReached))]
            default: nil
            }
        }
        defer { r.vencer(); _ = agent }
        #expect(await esperar { m.abierto })
        m.enVista(true)
        await m.posponer("a")
        #expect(m.abierto && m.fallos["a"] == Textos.rechazoAccion(.limitReached))
        #expect(m.plazo == .seconds(8))
        // Offline: what there was stays, and trying says why it cannot be done.
        m.link.stop()
        #expect(await esperar { m.link.enlace != .viva })
        #expect(m.alertas.count == 1)
        await m.escuchar("a")
        #expect(m.fallos["a"] == Textos.fallo(CommandError.agentNotRunning))
        #expect(m.ocupados.isEmpty)
    }

    /// Answered in Notification Center, also before the app knows its alerts (the click opened it).
    @Test func loContestadoEnElCentroSeHace() async throws {
        let registro = Registro(), c = CentroFalso()
        let (agent, m, r) = try await montar(registro, [aviso("a"), aviso("b", hace: 9)], centro: c) { req in
            switch req {
            case .alertShown, .alertSeen: [.alertDone]
            case .snoozeAlert: [.actionRefused(WireActionRefused(reason: .limitReached))]
            default: nil
            }
        }
        defer { m.link.stop(); r.vencer(); _ = agent }
        c.alResponder("a", .hecho)
        #expect(await esperar { registro.cuantos(.alertSeen(WireAlertId(id: "a"))) == 1 })
        c.alResponder("b", .posponer)
        #expect(await esperar { c.tiene["b"] == .some(Textos.rechazoAccion(.limitReached)) }, "back, with why")
        // The click opens it (`abrir`, by itself or by showing the window): the old error does not bring it back.
        var abiertos = 0
        m.alAbrir = { _ in abiertos += 1 }
        m.alMostrar = { abiertos += 1 }
        c.quitar("b") // macOS lets go of the one clicked.
        c.alResponder("b", .abrir)
        #expect(await esperar { abiertos == 1 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(c.tiene["b"] == nil)
        c.alResponder("ya-no-esta", .hecho)
        try await Task.sleep(for: .milliseconds(100))
        #expect(registro.cuantos(.alertSeen(WireAlertId(id: "ya-no-esta"))) == 0)
    }

    /// Pressed with no agent: back much later, the app does not come forward by itself.
    @Test(arguments: [5.0, 60]) func continuarSinAgenteCaduca(_ tarda: Double) async throws {
        let registro = Registro(), c = CentroFalso()
        let e = [encargo("e", .waiting, fijo: true)]
        let (agent, m, r) = try await montar(registro, e, centro: c) { req in
            if case .continueOrder = req { [.alertDone] } else { nil }
        }
        defer { m.link.stop(); r.vencer(); _ = agent }
        #expect(await esperar { m.alertas.count == 1 })
        llegan(m, nil)
        c.alResponder("e", .continuar)
        try await Task.sleep(for: .milliseconds(100))
        r.ahora = t0.addingTimeInterval(tarda)
        llegan(m, e)
        let pide = WireRequest.continueOrder(WireAlertId(id: "e"))
        if tarda < 30 {
            #expect(await esperar { registro.cuantos(pide) == 1 })
        } else {
            #expect(Set(c.tiene.keys) == ["e"], "it waits there again")
            try await Task.sleep(for: .milliseconds(100))
            #expect(registro.cuantos(pide) == 0)
        }
    }

    /// «Continuar» opens the chat only once the agent goes on: the permission is asked there.
    @Test(arguments: [false, true]) func continuarAbreElChatSoloSiSigue(_ sigue: Bool) async throws {
        let registro = Registro()
        let continuar = WireRequest.continueOrder(WireAlertId(id: "e"))
        let (agent, m, r) = try await montar(registro, [encargo("e", .waiting, ring: true, fijo: true)]) { req in
            switch req {
            case .alertShown: [.alertDone]
            case .continueOrder: [sigue ? .alertDone : .actionRefused(WireActionRefused(reason: .notWaiting))]
            default: nil
            }
        }
        defer { m.link.stop(); r.vencer(); _ = agent }
        var abiertas: [String] = []
        m.alAbrir = { abiertas.append($0) }
        #expect(await esperar { m.abierto })
        m.enVista(true)
        await m.continuar(m.alertas[0])
        #expect(registro.cuantos(continuar) == 1)
        #expect(registro.cuantos(.alertSeen(WireAlertId(id: "e"))) == 0, "seen would give it up")
        #expect(abiertas == (sigue ? ["c1"] : []))
        #expect(m.abierto == !sigue)
        #expect(m.fallos["e"] == (sigue ? nil : Textos.rechazoAccion(.notWaiting)))
    }

    /// One that stays, back on the panel, is not announced again.
    @Test func elQueVuelveNoSeAnunciaDosVeces() async throws {
        let registro = Registro()
        let (agent, m, r) = try await montar(registro, [encargo("e", ring: true, fijo: true)]) { req in
            if case .alertShown = req { [.alertDone] } else { nil }
        }
        defer { m.link.stop(); r.vencer(); _ = agent }
        #expect(await esperar { m.abierto })
        m.enVista(true)
        #expect(await esperar { registro.cuantos(.alertShown(WireAlertId(id: "e"))) == 1 })
        llegan(m, [encargo("e", ring: true, fijo: true), aviso("t", kind: .timer, hasta: 600)])
        #expect(await esperar { !r.plazos.isEmpty })
        r.vencer()
        #expect(await esperar { m.flotante?.id == "t" })
        m.enVista(true)
        m.descartar()
        #expect(m.flotante?.id == "e")
        m.enVista(true)
        #expect(await esperar { registro.cuantos(.alertShown(WireAlertId(id: "t"))) == 1 })
        #expect(registro.cuantos(.alertShown(WireAlertId(id: "e"))) == 1)
    }

    @Test func unAgenteQueNoLosDaNoEnsenaNada() async throws {
        let registro = Registro()
        let (agent, m, _) = try await montar(registro, []) { req in
            if case .watchAlerts = req { [.refused(WireRefused(reason: "unsupported request"))] } else { nil }
        }
        defer { m.link.stop(); _ = agent }
        #expect(await esperar { registro.cuantos(.watchAlerts) == 1 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(!m.disponible && m.link.enlace == .viva)
    }
}

@Suite struct TextosDeAvisos {
    @Test func laCuentaAtrasNuncaEsNegativa() {
        func c(_ s: Double) -> String { Textos.cuentaAtras(t0.addingTimeInterval(s), ahora: t0) }
        #expect(c(3725) == "1:02:05")
        #expect(c(245) == "4:05")
        #expect(c(0.4) == "0:01")
        #expect(c(0) == "Terminando…")
        #expect(c(-30) == "Terminando…")
        #expect(Textos.quedan(t0.addingTimeInterval(3660), ahora: t0) == "quedan 1 hora y 1 minuto")
        #expect(Textos.quedan(t0.addingTimeInterval(60), ahora: t0) == "queda 1 minuto")
    }

    @Test func elQueLlegaTardeDiceSuHora() {
        #expect(Textos.cabecera(aviso(), ahora: t0, zona: utc) == "Recordatorio")
        #expect(Textos.cabecera(aviso(hace: 3600, late: true), ahora: t0, zona: utc) == "Recordatorio · era a las 7:00")
        #expect(Textos.cabecera(aviso(hace: 86_400, late: true, home: true), ahora: t0, zona: utc)
            == "Recordatorio para la casa · era ayer a las 8:00")
        #expect(Textos.texto(aviso("a", nil, kind: .timer)) == "Ha terminado el temporizador")
        #expect(Textos.texto(aviso("a", " \n", kind: .timer)) == "Ha terminado el temporizador")
    }

    @Test func cuandoTocaYQueDias() {
        func m(_ h: Double) -> String { Textos.momento(t0.addingTimeInterval(h * 3600), ahora: t0, zona: utc) }
        #expect(m(5) == "a las 13:00")
        #expect(m(17) == "mañana a la 1:00")
        #expect(m(72) == "el lunes a las 8:00")
        #expect(m(24 * 7) == "el 22 de enero a las 8:00")
        #expect(Textos.repite([]) == nil)
        #expect(Textos.repite([.sun, .sat, .fri, .thu, .wed, .tue, .mon]) == "todos los días")
        #expect(Textos.repite([.mon, .tue, .wed, .thu, .fri]) == "de lunes a viernes")
        #expect(Textos.repite([.fri, .mon, .wed]) == "los lunes, miércoles y viernes")
        #expect(Textos.repite([.sun]) == "los domingos")
    }
}
