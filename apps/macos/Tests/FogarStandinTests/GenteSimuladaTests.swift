import FogarWire
import Foundation
import Testing
@testable import FogarStandinKit

@Suite struct GenteSimuladaTests {
    private func pedir(_ p: inout PasarelaSimulada, _ op: WireGatewayOp, _ id: String? = nil, _ cuerpo: String? = nil, sub: String? = nil) -> (UInt16, Any?) {
        var texto = "", estado: UInt16 = 0
        for case .gatewayPart(let t) in p.contestar(WireGatewayCall(op: op, id: id, sub: sub, body: cuerpo)) { (texto, estado) = (texto + t.text, t.status) }
        return (estado, try? JSONSerialization.jsonObject(with: Data(texto.utf8), options: .fragmentsAllowed))
    }

    @Test func reglasDeLasPersonas() {
        var p = PasarelaSimulada()
        #expect(pedir(&p, .userDelete, "u-1").0 == 409)
        #expect(pedir(&p, .userCreate, nil, #"{"username":"LEO","display_name":"L","password":"12345678","allowed_agents":null}"#).0 == 409)
        #expect(pedir(&p, .userUpdate, "u-3", #"{"display_name":"Leo B"}"#).0 == 200)
        #expect((pedir(&p, .users).1 as? [[String: Any]])?.first { $0["id"] as? String == "u-3" }?["display_name"] as? String == "Leo B")
        #expect(pedir(&p, .roleDelete, "r-1").0 == 409)
        // Nobody sets another's password or key, nor their own password without the current one.
        #expect(pedir(&p, .userPassword, "u-1", #"{"password":"12345678"}"#).0 == 403)
        #expect(pedir(&p, .deviceRotateKey, "d-6").0 == 403 && pedir(&p, .deviceRotateKey, "d-1").0 == 200)
        // «Zona horaria» uses the same operation.
        _ = pedir(&p, .homeUpdate, nil, #"{"timezone":"Atlantic/Canary"}"#)
        _ = pedir(&p, .homeUpdate, nil, #"{"notify_client_id":null}"#)
        #expect((pedir(&p, .home).1 as? [String: Any])?["timezone"] as? String == "Atlantic/Canary")
    }

    @Test func herramientasFamiliasYPerfiles() {
        var p = PasarelaSimulada()
        func tools(_ p: inout PasarelaSimulada) -> [[String: Any]] { ((pedir(&p, .device, "d-2").1 as? [String: Any])?["tools"] as? [String: Any])?["tools"] as? [[String: Any]] ?? [] }
        #expect(pedir(&p, .deviceToolSet, "d-2", #"{"enabled":false}"#, sub: "tv.play").0 == 204)
        #expect(tools(&p).first { $0["name"] as? String == "tv.play" }?["enabled"] as? Bool == false)
        #expect(pedir(&p, .toolFamilySet, "tv", #"{"device_id":"d-4"}"#).0 == 422)
        #expect(pedir(&p, .toolFamilySet, "tv", #"{"device_id":null}"#).0 == 200)
        #expect((pedir(&p, .toolFamilies).1 as? [[String: Any]])?.first?["device_id"] is NSNull)
        #expect(pedir(&p, .deviceProfileSet, "d-2", #"{"user_id":"u-3"}"#, sub: "tv:invitados").0 == 409)
        #expect(pedir(&p, .deviceProfileDelete, "d-2", sub: "tv:invitados").0 == 204)
        #expect(pedir(&p, .meUpdate, nil, #"{"notify_client_id":null}"#).0 == 200)
        #expect((pedir(&p, .me).1 as? [String: Any])?["notify_client_id"] is NSNull)
    }

    @Test func unCodigoSeUsaUnaVez() {
        var p = PasarelaSimulada()
        let c = pedir(&p, .pairingOpen, nil, #"{"scopes":["conversations:write"]}"#).1 as? [String: Any]
        let id = c?["id"] as? String
        #expect((c?["code"] as? String)?.count == 6)
        for _ in 0..<3 { #expect((pedir(&p, .pairing, id).1 as? [String: Any])?["state"] as? String == "open") }
        #expect((pedir(&p, .pairing, id).1 as? [String: Any])?["state"] as? String == "used")
        #expect(pedir(&p, .pairingCancel, id).0 == 404)
    }
}
