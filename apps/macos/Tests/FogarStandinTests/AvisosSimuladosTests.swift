import FogarStandinKit
import FogarWire
import Foundation
import Testing

/// The stand-in's alerts follow the agent's rules (IPC v20).
@Suite struct AvisosSimuladosTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func conAviso(_ texto: String? = "Llamar al taller") -> ConversacionSimulada {
        var c = ConversacionSimulada(mic: .granted)
        c.avisos.avisar(texto, ahora: t0)
        return c
    }

    @Test func alVencerDejaSuAviso() {
        var a = AvisosSimulados(ejemplosEn: t0)
        let antes = a.automatizaciones.count
        a.vencer(ahora: t0.addingTimeInterval(29))
        #expect(a.alertas.isEmpty)
        a.vencer(ahora: t0.addingTimeInterval(30))
        #expect(a.alertas.map(\.text) == ["Pasta"] && a.automatizaciones.count == antes - 1)
        a.vencer(ahora: t0.addingTimeInterval(26 * 3600))
        #expect(a.automatizaciones.contains { $0.text == "Sacar la basura" }, "a repeated one goes on")
    }

    @Test func laVozEmpiezaAlVerloUnaVezYCallaSiHayDictado() {
        var c = conAviso()
        let id = c.avisos.alertas[0].id
        #expect(c.avisos.cargando == nil, "nothing sounds before it is on screen")
        _ = c.avisoVisto(id, conexion: 1, ahora: t0)
        #expect(c.avisos.cargando == id)
        c.avisos.sonar()
        _ = c.pararEscucha()
        #expect(c.avisos.sonando == nil)
        _ = c.avisoVisto(id, conexion: 1, ahora: t0)
        #expect(c.avisos.cargando == nil, "only once by itself")

        var d = conAviso()
        _ = d.empezarToma(conexion: 1, suscrita: true)
        _ = d.avisoVisto(d.avisos.alertas[0].id, conexion: 1, ahora: t0)
        _ = d.terminarToma(.discard, conexion: 1)
        #expect(d.avisos.cargando == nil, "not kept for later")
        let r = d.escucharAviso(d.avisos.alertas[0].id, conexion: 1)
        #expect(r == .listenStarted && d.avisos.cargando != nil)
        d.conexionPerdida(1)
        #expect(d.avisos.cargando == nil)
    }

    @Test func posponerCreaAntesDeQuitar() {
        var c = conAviso()
        let id = c.avisos.alertas[0].id
        c.avisos.lleno = true
        let lleno = c.zanjarAviso(.snoozeAlert(WireAlertId(id: id)), ahora: t0)
        #expect(lleno == .actionRefused(WireActionRefused(reason: .limitReached)))
        #expect(c.avisos.hay(id) && c.avisos.automatizaciones.isEmpty)
        c.avisos.lleno = false
        let bien = c.zanjarAviso(.snoozeAlert(WireAlertId(id: id)), ahora: t0)
        #expect(bien == .alertDone && !c.avisos.hay(id))
        let nueva = c.avisos.automatizaciones[0]
        #expect(nueva.next_ms == 1_800_000_600_000 && nueva.text == "Llamar al taller")
        _ = c.zanjarAviso(.cancelAutomation(WireAlertId(id: nueva.id)), ahora: t0)
        #expect(c.avisos.automatizaciones.isEmpty)
    }

    @Test func soloContinuaElEncargoQueEspera() {
        var c = ConversacionSimulada(mic: .granted)
        c.avisos.encargar("Correo", .waiting, fijo: true, ahora: t0)
        c.avisos.encargar("Noticias", .done, fijo: false, ahora: t0)
        let (hecho, espera) = (c.avisos.alertas[0], c.avisos.alertas[1])
        #expect(espera.kind == .order && espera.sticky && !espera.ring)
        let no = c.zanjarAviso(.continueOrder(WireAlertId(id: hecho.id)), ahora: t0)
        #expect(no == .actionRefused(WireActionRefused(reason: .notWaiting)))
        #expect(c.zanjarAviso(.continueOrder(WireAlertId(id: espera.id)), ahora: t0) == .alertDone)
        #expect(c.avisos.alertas.map(\.id) == [hecho.id])
    }

    @Test func unGatewaySinEllosDaNulo() {
        var a = AvisosSimulados(ejemplosEn: t0)
        a.disponible = false
        #expect(a.vistaAlertas.alerts == nil && a.vistaAutomatizaciones.automations == nil)
    }
}
