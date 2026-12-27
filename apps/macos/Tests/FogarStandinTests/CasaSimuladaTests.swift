import FogarWire
import Foundation
import Testing
@testable import FogarStandinKit

@Suite struct CasaSimuladaTests {
    @Test func abreConLaCasaEntera() {
        #expect(CasaSimulada(.rica).apertura().contains("\"type\":\"snapshot\""))
        #expect(CasaSimulada(.rica).cosas.count >= 40)
        #expect(CasaSimulada(.enorme).cosas.count >= 800)
        #expect(!CasaSimulada(.sinha).apertura().contains("snapshot"))
    }

    @Test func unaOrdenCambiaLaCasaYLoCuentaElFlujo() {
        var c = CasaSimulada(.rica)
        #expect(c.responder(.houseAction, id: "light.guirnalda", cuerpo: ["action": "turn_on"])?.estado == 200)
        let t = c.latido() ?? ""
        #expect(t.contains("light.guirnalda") && t.contains("\"state\":\"on\""))
    }

    @Test func loDelicadoPideConfirmarYLoVetadoSeNiega() {
        var c = CasaSimulada(.rica)
        #expect(c.responder(.houseAction, id: "lock.puerta", cuerpo: ["action": "unlock"])?.estado == 409)
        #expect(c.responder(.houseAction, id: "lock.puerta", cuerpo: ["action": "unlock", "confirm": true])?.estado == 200)
        #expect(c.responder(.houseAction, id: "light.leo", cuerpo: ["action": "turn_off"])?.estado == 403)
        #expect(c.responder(.houseAction, id: "light.foco_del_cuadro", cuerpo: ["action": "turn_on"])?.estado == 502)
        #expect(c.responder(.houseAction, id: "light.techo_salon", cuerpo: ["action": "turn_on", "otra": 1])?.estado == 422)
    }

    @Test func laPersianaSeMuevePocoAPoco() {
        var c = CasaSimulada(.rica)
        _ = c.responder(.houseAction, id: "cover.salon", cuerpo: ["action": "open_cover"])
        #expect(c.latido()?.contains("opening") == true)
        for _ in 0..<6 { _ = c.latido() }
        #expect(c.cosas.first { $0.id == "cover.salon" }?.atr["current_position"] as? Int == 100)
    }
}
