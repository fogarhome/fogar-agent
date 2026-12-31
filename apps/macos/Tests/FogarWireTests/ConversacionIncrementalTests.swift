import Foundation
import Testing
@testable import FogarWire

/// The vectors `crates/fogar-host/src/ipc_wire.rs` writes (`patch_vectors_are_current`): what the
/// agent's `ResponseEncoder` sends on one connection and the view each frame leaves, plus patches
/// that must be refused. Replayed here exactly as the app reads frames.
@Suite struct ParchesDeConversacion {
    private func vectores() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("conversation-patches.json")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        return try #require(json as? [String: Any])
    }

    /// One JSON value back to bytes, as it came on the wire.
    private func bytes(_ valor: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: valor)
    }

    private func vista(_ valor: Any?) throws -> WireConversation? {
        guard let valor, !(valor is NSNull) else { return nil }
        return try JSONDecoder().decode(WireConversation.self, from: bytes(valor))
    }

    @Test func cadaTramaDejaLaVistaQueElAgenteEnvio() throws {
        let tramas = try #require(try vectores()["frames"] as? [[String: Any]])
        var inc = ConversacionIncremental()
        var parches = 0
        for (n, t) in tramas.enumerated() {
            let esperada = try vista(t["view"])
            let (respuesta, exacta) = try WireCodec.decodeResponseToleranteExacta(bytes(try #require(t["frame"])))
            #expect(exacta, "frame \(n) is read exactly")
            switch respuesta {
            case .conversation(let v):
                inc.entera(v)
            case .conversationPatch(let p):
                parches += 1
                let nueva = inc.aplicar(p)
                #expect(nueva != nil && nueva == inc.vista, "frame \(n) applies")
            case .conversationSubscribed:
                inc.suscrita()
            case let otra:
                Issue.record("frame \(n): unexpected \(otra)")
            }
            #expect(inc.vista == esperada, "frame \(n)")
        }
        #expect(tramas.count > 100 && parches > 100)
    }

    @Test func losParchesQueNoEncajanNoTocanLaVista() throws {
        let casos = try #require(try vectores()["refused"] as? [[String: Any]])
        #expect(casos.count == 7)
        for caso in casos {
            let nombre = caso["case"] as? String ?? "?"
            let base = try #require(try vista(caso["view"]))
            let n = try #require(caso["seq"] as? Int)
            let seq = UInt32(n)
            guard case .conversationPatch(let p) = try WireCodec.decodeResponseTolerante(bytes(try #require(caso["frame"]))) else {
                Issue.record("\(nombre): not a patch")
                continue
            }
            var inc = ConversacionIncremental(vista: base, seq: seq)
            let aplicado = inc.aplicar(p)
            #expect(aplicado == nil, "\(nombre) is refused")
            #expect(inc.vista == base && inc.seq == seq && !inc.aplicable, "\(nombre) leaves the view")
        }
    }

    /// After a refused patch nothing applies, not even the right one, until a whole view comes.
    @Test func trasUnRechazoSoloSirveLaVistaEntera() throws {
        let casos = try #require(try vectores()["refused"] as? [[String: Any]])
        let caso = try #require(casos.first(where: { $0["case"] as? String == "count" }))
        let base = try #require(try vista(caso["view"]))
        guard case .conversationPatch(let malo) = try WireCodec.decodeResponseTolerante(bytes(try #require(caso["frame"]))) else {
            Issue.record("not a patch")
            return
        }
        let bueno = WireConversationPatch(seq: malo.seq, head: malo.head, drop: malo.drop, keep: malo.keep,
                                          append: malo.append, tail: malo.tail, count: malo.count - 1)
        var limpio = ConversacionIncremental(vista: base, seq: 1)
        let bien = limpio.aplicar(bueno)
        #expect(bien != nil)

        var inc = ConversacionIncremental(vista: base, seq: 1)
        let mal = inc.aplicar(malo)
        let tarde = inc.aplicar(bueno)
        #expect(mal == nil && tarde == nil && inc.vista == base)
        inc.entera(base)
        #expect(inc.aplicable && inc.seq == 0)
    }
}

/// A patch read tolerantly (an agent newer than this app): unknown values read as their closest
/// meaning, but an entry of an unknown kind left out of `tail` makes it inexact, and refused.
@Suite struct LecturaToleranteDelParche {
    private func base() -> WireConversation {
        let t = WireTurn(turn_id: "t1", source: .mine, by_name: nil, by_self: true, reply: "ho", progress: .thinking,
                         tool: nil, outcome: nil, error_code: nil, history_id: nil, steps: [])
        return WireConversation(id: "c1", activity: .idle, live: "", draft: nil, entries: [.turn(t)], state: .ready,
                                mic: .granted, transcriber: .up, notice: nil, read_only: false, agents: [],
                                default_agent: nil, notify_device: nil, has_older: false, older_from: nil,
                                listen: nil, learned: nil)
    }

    @Test func valoresDesconocidosEnLaCola() throws {
        let json = #"{"type":"conversation_patch","data":{"seq":1,"head":null,"drop":0,"keep":1,"append":"la","tail":[{"type":"turn","data":{"turn_id":"t2","source":"robot","by_name":null,"by_self":false,"reply":"x","progress":"juggling","tool":null,"outcome":null,"error_code":null,"history_id":null,"steps":[]}}],"count":2}}"#
        let (r, exacta) = try WireCodec.decodeResponseToleranteExacta(Data(json.utf8))
        guard case .conversationPatch(let p) = r else {
            Issue.record("not a patch")
            return
        }
        #expect(exacta)
        var inc = ConversacionIncremental(vista: base(), seq: 0)
        let aplicado = inc.aplicar(p, exacta: exacta)
        let v = try #require(aplicado)
        guard v.entries.count == 2, case .turn(let t1) = v.entries[0], case .turn(let t2) = v.entries[1] else {
            Issue.record("entries")
            return
        }
        #expect(t1.reply == "hola")
        #expect(t2.source == .push && t2.progress == .working)
    }

    /// v28: more text never costs a turn its files; files it cannot read never cost the turn.
    @Test func losArchivosDeUnaRespuesta() throws {
        let archivo = #"{"message_id":"a-7","index":0,"name":"i.pdf","mime":"application/pdf","size":9,"width":null,"height":null,"error":null}"#
        func turno(_ files: String) throws -> WireTurn {
            let json = #"{"turn_id":"t1","source":"robot","by_name":null,"by_self":true,"reply":"ho","progress":null,"tool":null,"outcome":"done","error_code":null,"history_id":null,"steps":[],"files":[\#(files)],"files_left_out":3}"#
            return try JSONDecoder().decode(TurnoTolerante.self, from: Data(json.utf8)).wire
        }
        let t = try turno(archivo)
        #expect(t.files.count == 1 && t.files_left_out == 3)
        let raro = try turno("7")
        #expect(raro.reply == "ho" && raro.files.isEmpty)
        let b = base()
        let v = WireConversation(id: b.id, activity: b.activity, live: b.live, draft: b.draft, entries: [.turn(t)],
                                 state: b.state, mic: b.mic, transcriber: b.transcriber, notice: b.notice,
                                 read_only: b.read_only, agents: b.agents, default_agent: b.default_agent,
                                 notify_device: b.notify_device, has_older: b.has_older, older_from: b.older_from,
                                 listen: b.listen, learned: b.learned)
        var inc = ConversacionIncremental(vista: v, seq: 0)
        let nueva = inc.aplicar(WireConversationPatch(seq: 1, head: nil, drop: 0, keep: 1, append: "la", tail: [], count: 1))
        guard case .turn(let junto)? = nueva?.entries.first else {
            Issue.record("not applied")
            return
        }
        #expect(junto.reply == "hola" && junto.files == t.files && junto.files_left_out == 3)
    }

    /// `seq` wraps like Rust's `wrapping_add`: after frame `UInt32.max` comes frame 0.
    @Test func laNumeracionDaLaVuelta() {
        var inc = ConversacionIncremental(vista: base(), seq: .max)
        let uno = WireConversationPatch(seq: 1, head: nil, drop: 0, keep: 1, append: "la", tail: [], count: 1)
        let malo = inc.aplicar(uno)
        #expect(malo == nil && inc.vista == base())

        inc = ConversacionIncremental(vista: base(), seq: .max)
        let cero = WireConversationPatch(seq: 0, head: nil, drop: 0, keep: 1, append: "la", tail: [], count: 1)
        let v = inc.aplicar(cero)
        guard case .turn(let t)? = v?.entries.first else {
            Issue.record("not applied")
            return
        }
        #expect(t.reply == "hola" && inc.seq == 0 && inc.aplicable)
    }

    @Test func unaEntradaDesconocidaPideLaVistaEntera() throws {
        let json = #"{"type":"conversation_patch","data":{"seq":1,"head":null,"drop":0,"keep":1,"append":"la","tail":[{"type":"photo","data":{"url":"x"}}],"count":2}}"#
        let (r, exacta) = try WireCodec.decodeResponseToleranteExacta(Data(json.utf8))
        guard case .conversationPatch(let p) = r else {
            Issue.record("not a patch")
            return
        }
        #expect(!exacta && p.tail.isEmpty && p.count == 2)
        var inc = ConversacionIncremental(vista: base(), seq: 0)
        let aplicado = inc.aplicar(p, exacta: exacta)
        #expect(aplicado == nil && inc.vista == base())
    }

    /// A whole view read with an entry left out: its indices are not the agent's any more, so no
    /// patch may apply to it (it could join text to the wrong turn).
    @Test func unaVistaConHuecosNoAdmiteParches() throws {
        let json = #"{"type":"conversation","data":{"id":"c1","activity":"idle","live":"","draft":null,"entries":[{"type":"photo","data":{}},{"type":"turn","data":{"turn_id":"t1","source":"mine","by_name":null,"by_self":true,"reply":"ho","progress":"thinking","tool":null,"outcome":null,"error_code":null,"history_id":null,"steps":[]}}],"state":"ready","mic":"granted","transcriber":"up","notice":null,"read_only":false,"agents":[],"default_agent":null,"notify_device":null,"has_older":false,"older_from":null,"listen":null,"learned":null}}"#
        let (r, exacta) = try WireCodec.decodeResponseToleranteExacta(Data(json.utf8))
        guard case .conversation(let v) = r else {
            Issue.record("not a conversation")
            return
        }
        #expect(!exacta && v == base())
        var inc = ConversacionIncremental()
        inc.entera(v, exacta: exacta)
        let parche = WireConversationPatch(seq: 1, head: nil, drop: 1, keep: 1, append: "la", tail: [], count: 1)
        let aplicado = inc.aplicar(parche)
        #expect(aplicado == nil && inc.vista == base())
    }
}
