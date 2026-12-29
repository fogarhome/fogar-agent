import Foundation
import SwiftUI
import Testing
@testable import FogarDesktop

@Suite struct LectorSSETests {
    @Test func cortadoEnCualquierByte() {
        let t = "retry: 1500\r\n\r\n: ping\n\ndata: {\"a\":\"ñ€\"}\r\n\r\ndata: uno\ndata: dos\n\ndata: sin acabar"
        let b = Array(t.unicodeScalars).map(String.init)
        for corte in 0...b.count {
            var l = LectorSSE()
            let s = l.leer(b[..<corte].joined()) + l.leer(b[corte...].joined())
            #expect(s.map { String(decoding: $0, as: UTF8.self) } == ["{\"a\":\"ñ€\"}", "uno\ndos"], "corte \(corte)")
            #expect(l.reintento == 1500)
        }
        var l = LectorSSE() // and one by one
        #expect(b.flatMap { l.leer($0) }.count == 2)
    }

    @Test func descodificaTolerante() {
        let foto = #"{"type":"snapshot","as_of":"x","areas":[{"area_id":"s","name":"Salón"},{"mal":1}],"entities":[{"entity_id":"light.a","state":"on","attributes":{"brightness":"raro","supported_color_modes":["color_temp"]}},{"sin":"id"}]}"#
        guard case .foto(let f)? = SucesoCasa.leer(Data(foto.utf8)) else { Issue.record("no es una foto"); return }
        #expect(f.areas.count == 1 && f.entidades.count == 1)
        #expect(f.entidades[0].nombre == "light.a" && f.entidades[0].atr.brillo == nil && f.entidades[0].regulable)
        #expect(SucesoCasa.leer(Data(#"{"type":"state","entity_id":"light.a","removed":true}"#.utf8)) == .quitada("light.a"))
        #expect(SucesoCasa.leer(Data(#"{"type":"futuro"}"#.utf8)) == nil)
    }
}

/// The gateway for the tests: what it streams, and how it answers each order.
private nonisolated final class PuertaFalsa: PuertaCasa, @unchecked Sendable {
    private let cerrojo = NSLock()
    private var _flujos: [[String]]
    private var _ordenes: [(String, String)] = []
    private var _abiertas = 0
    var respuesta: FalloPasarela?
    /// One for each order, in turn; then `respuesta`.
    var respuestas: [FalloPasarela?] = []
    var controles: String
    var tarda: Duration = .zero

    // Running the house: what is kept, what it was asked to keep, and each page of what was done.
    var politicas = #"{"policies":[]}"#
    var alClasificar: FalloPasarela?
    /// What it keeps after being asked, whatever it answered.
    var politicasLuego: String?
    var clasificadas: [String] = []
    var hojas: [Int: String] = [:]
    var aparatos = "[]"
    var dichos: [String] = []
    var alDecir: FalloPasarela?
    var yo = "", roles = ""
    func yoCasa() async throws(FalloPasarela) -> Yo { try lee(yo) }
    func rolesCasa() async throws(FalloPasarela) -> Roles { try lee(roles) }
    private func lee<T: Decodable>(_ t: String) throws(FalloPasarela) -> T { do { return try JSONDecoder().decode(T.self, from: Data(t.utf8)) } catch { throw .ilegible } }
    func politicasCasa() async throws(FalloPasarela) -> PoliticasCasa { try lee(politicas) }
    func clasificarCasa(_ id: String, _ m: ModoCasa) async throws(FalloPasarela) {
        clasificadas.append("\(id)=\(m.rawValue)")
        politicas = politicasLuego ?? politicas
        if let alClasificar { throw alClasificar }
    }
    func hechosCasa(antes: Int?) async throws(FalloPasarela) -> HojaHechos {
        guard let h = hojas[antes ?? 0] else { throw .sinConexion }
        return try lee(h)
    }
    func aparatosHogar() async throws(FalloPasarela) -> [AparatoHogar] { try lee(aparatos) }
    func decirCasa(_ id: String, _ texto: String) async throws(FalloPasarela) {
        dichos.append("\(id): \(texto)")
        if let alDecir { throw alDecir }
    }

    init(flujos: [[String]] = [["data: {\"type\":\"status\",\"status\":\"ready\"}\n\n"]], controles: String = "{}") {
        _flujos = flujos
        self.controles = controles
    }

    var ordenes: [(String, String)] { cerrojo.withLock { _ordenes } }
    var abiertas: Int { cerrojo.withLock { _abiertas } }

    func flujoCasa() -> AsyncThrowingStream<String, Error> {
        let trozos = cerrojo.withLock { _abiertas += 1; return _flujos.isEmpty ? nil : _flujos.removeFirst() }
        return AsyncThrowingStream { c in
            guard let trozos else { return c.finish(throwing: FalloPasarela.sinConexion) }
            trozos.forEach { c.yield($0) }
            c.finish()
        }
    }

    func controlesCasa() async throws(FalloPasarela) -> ControlesCasa {
        do { return try JSONDecoder().decode(ControlesCasa.self, from: Data(#"{"entities":\#(controles)}"#.utf8)) } catch { throw .ilegible }
    }

    func ordenCasa(_ id: String, _ cuerpo: sending [String: Any]) async throws(FalloPasarela) {
        let t = (try? JSONSerialization.data(withJSONObject: cuerpo, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let fallo = cerrojo.withLock { _ordenes.append((id, t)); return respuestas.isEmpty ? respuesta : respuestas.removeFirst() }
        if tarda > .zero { try? await Task.sleep(for: tarda) }
        if let fallo { throw fallo }
    }
}

@Suite struct CasaTests {
    private static let luz = Entidad(id: "light.a", nombre: "Lámpara", area: "s", estado: "on", atr: atr { $0.modosColor = ["color_temp"]; $0.brillo = 128; $0.kelvin = 3000 })
    private static func atr(_ f: (inout Atributos) -> Void) -> Atributos { var a = Atributos(); f(&a); return a }
    private static func foto(_ e: [Entidad]) -> FotoCasa { FotoCasa(areas: [Area(area_id: "s", name: "Salón", floor_id: nil)], entidades: e) }
    private static let permite = #"{"light.a":[{"action":"turn_on","decision":"allow"},{"action":"turn_off","decision":"allow"}],"lock.p":[{"action":"unlock","decision":"confirm"},{"action":"lock","decision":"deny","reason":"entity_blocked"}]}"#

    private func casa(_ e: [Entidad], _ p: PuertaFalsa) async -> Casa {
        let c = Casa()
        c.manda = true
        await c.seguirUnaVez(p)
        c.recibir(.foto(Self.foto(e)))
        await hasta { c.aparato(e[0].id)?.controles != nil } // the photo asks for them
        return c
    }

    private func hasta(_ si: () -> Bool) async { for _ in 0..<400 where !si() { try? await Task.sleep(for: .milliseconds(5)) } }

    @Test func unaFotoIgualNoAvisa() {
        let c = Casa()
        c.recibir(.foto(Self.foto([Self.luz])))
        let a = c.aparato("light.a")!
        nonisolated(unsafe) var avisos = 0
        withObservationTracking { _ = (c.estancias, c.resumen, c.hayFoto, c.ha, a.real, a.pedido, a.aviso, a.dibujo) } onChange: { avisos += 1 }
        c.recibir(.foto(Self.foto([Self.luz])))
        #expect(avisos == 0)
        #expect(c.aparato("light.a") === a)
        c.recibir(.cambio(id: "light.a", estado: "off", cuando: nil, atr: Atributos()))
        #expect(avisos == 1 && c.resumen.luces == 0)
    }

    @Test func cambiosYEntidadesQuitadas() {
        let c = Casa()
        c.recibir(.foto(Self.foto([Self.luz, Entidad(id: "sensor.t", nombre: "Temperatura", clase: "temperature", area: "s", estado: "21.4", atr: Self.atr { $0.unidad = "°C" })])))
        #expect(c.estancias.map(\.nombre) == ["Salón"] && c.resumen.temperatura?.0 == 21.4 && c.resumen.luces == 1)
        // Attributes come whole: what is missing is gone.
        c.recibir(.cambio(id: "light.a", estado: "on", cuando: nil, atr: Self.atr { $0.brillo = 255 }))
        #expect(c.aparato("light.a")?.real.atr.kelvin == nil && c.aparato("light.a")?.real.brilloPct == 100)
        c.recibir(.quitada("light.a"))
        #expect(c.aparato("light.a") == nil && c.estancias[0].todos == ["sensor.t"])
        c.recibir(.cambio(id: "light.nueva", estado: "on", cuando: nil, atr: Atributos()))
        #expect(c.aparato("light.nueva") == nil)
    }

    @Test func reabreAlCerrarseYEsperaSiFalla() async {
        let abre = ["data: {\"type\":\"status\",\"status\":\"ready\"}\n\n", "data: {\"type\":\"snapshot\",\"entities\":[{\"entity_id\":\"light.a\",\"state\":\"on\"}]}\n\n"]
        let p = PuertaFalsa(flujos: [abre, abre])
        let c = Casa()
        c.esperaBase = 0.01
        let t = Task { await c.seguir(p, cuenta: "ana") }
        await hasta { p.abiertas >= 5 && c.conexion == .caida }
        #expect(c.conexion == .caida && c.hayFoto && c.vieja, "lo último se queda, y se dice que es viejo")
        t.cancel()
        await t.value
        let n = p.abiertas
        try? await Task.sleep(for: .milliseconds(60))
        #expect(p.abiertas == n, "al irse se corta")
        // Another account sees nothing of the first one.
        let otra = Task { await c.seguir(PuertaFalsa(flujos: []), cuenta: "luis") }
        await hasta { c.cuenta == "luis" }
        #expect(!c.hayFoto && c.aparato("light.a") == nil)
        otra.cancel()
        #expect((1...8).map { Casa.espera($0) } == [1, 2, 4, 8, 16, 30, 30, 30])
    }

    @Test func seVeAlMomentoYSiFallaVuelveALoReal() async {
        let p = PuertaFalsa(controles: Self.permite)
        let c = await casa([Self.luz], p), a = c.aparato("light.a")!
        p.respuesta = .rechazado(502, codigo: "ha_action_failed")
        c.mandar(a, Orden(accion: "turn_off"))
        #expect(!a.e.encendida && a.real.encendida)
        await hasta { a.aviso != nil }
        #expect(a.e.encendida && a.aviso == .fallo("Home Assistant ha rechazado la orden."))
        p.respuesta = .sinRespuesta
        c.repetir(a)
        await hasta { a.aviso == .duda }
        #expect(a.aviso == .duda && p.ordenes.count == 2, "sin respuesta no se repite sola")
    }

    @Test func loQueArrastraLaPersonaNoSalta() async {
        let p = PuertaFalsa(controles: Self.permite)
        let c = await casa([Self.luz], p), a = c.aparato("light.a")!
        a.tantea(.brillo(80))
        c.recibir(.cambio(id: "light.a", estado: "on", cuando: nil, atr: Self.atr { $0.modosColor = ["color_temp"]; $0.brillo = 20 }))
        #expect(a.e.brilloPct == 80 && p.ordenes.isEmpty)
        c.mandar(a, .brillo(80))
        await hasta { !p.ordenes.isEmpty }
        #expect(p.ordenes.first?.1 == #"{"action":"turn_on","params":{"brightness_pct":80}}"#)
        #expect(a.e.brilloPct == 80, "se mantiene hasta que la casa lo confirma")
        try? await Task.sleep(for: .milliseconds(30))
        c.recibir(.cambio(id: "light.a", estado: "on", cuando: nil, atr: Self.atr { $0.modosColor = ["color_temp"]; $0.brillo = 204 }))
        #expect(a.pedido == nil && a.e.brilloPct == 80)
        a.tantea(.brillo(10))
        a.suelta()
        #expect(a.e.brilloPct == 80)
    }

    @Test func alArrastrarSeVeYSoloSaleLoSoltado() async {
        let p = PuertaFalsa(controles: Self.permite)
        let c = await casa([Self.luz], p), a = c.aparato("light.a")!
        for dx in [10.0, 40, 100] { a.tantea(.brillo(FichaLuz.arrastre(20, dx, 228))) }
        #expect(a.e.brilloPct == 70 && p.ordenes.isEmpty, "se ve al momento y aún no se manda")
        c.mandar(a, .brillo(a.e.brilloPct ?? 1))
        await hasta { !p.ordenes.isEmpty }
        #expect(p.ordenes.map(\.1) == [#"{"action":"turn_on","params":{"brightness_pct":70}}"#])
        #expect(FichaLuz.arrastre(20, -900, 228) == 1 && FichaLuz.arrastre(20, 900, 228) == 100)
    }

    @Test func enFilaSoloQuedaLaUltima() async {
        let p = PuertaFalsa(controles: Self.permite)
        p.tarda = .milliseconds(40)
        let c = await casa([Self.luz], p), a = c.aparato("light.a")!
        c.mandar(a, .brillo(20))
        await hasta { p.ordenes.count == 1 }
        for b in [40.0, 60, 90] { c.mandar(a, .brillo(b)) }
        await hasta { p.ordenes.count == 2 }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(p.ordenes.map(\.1) == [20, 90].map { "{\"action\":\"turn_on\",\"params\":{\"brightness_pct\":\($0)}}" })
    }

    @Test func loQueSePuedeSaleDelCatalogo() async {
        let p = PuertaFalsa(controles: Self.permite)
        let c = await casa([Entidad(id: "lock.p", nombre: "Puerta", area: "s", estado: "locked")], p), a = c.aparato("lock.p")!
        c.mandar(a, Orden(accion: "lock"))
        #expect(a.pregunta == nil && !a.puede("lock") && a.puede("unlock") && !a.puede("open"))
        c.mandar(a, Orden(accion: "unlock"))
        #expect(a.pregunta == Orden(accion: "unlock") && p.ordenes.isEmpty, "pregunta antes")
        c.mandar(a, Orden(accion: "unlock"), confirmada: true)
        await hasta { !p.ordenes.isEmpty }
        #expect(p.ordenes.first?.1 == #"{"action":"unlock","confirm":true}"#)
    }

    @Test func sinPermisoSeVeYNoSeToca() async {
        let p = PuertaFalsa(controles: Self.permite)
        let c = await casa([Self.luz], p), a = c.aparato("light.a")!
        c.manda = false
        c.mandar(a, Orden(accion: "turn_off"))
        #expect(a.pedido == nil && !c.puede(a, "turn_off") && a.e.encendida)
        try? await Task.sleep(for: .milliseconds(20))
        #expect(p.ordenes.isEmpty)
    }

    @Test func sinAgenteLaCasaEsViejaHastaQueElGatewayContesta() async {
        let p = PuertaFalsa(controles: Self.permite)
        let c = await casa([Self.luz], p)
        #expect(!c.vieja)
        c.sinAgente()
        #expect(c.vieja && c.hayFoto && !c.puede(c.aparato("light.a")!, "turn_off"))
        let sigue = Task { await c.seguir(PuertaFalsa(flujos: []), cuenta: c.cuenta ?? "") }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(c.vieja, "volver a intentarlo no la da por buena")
        sigue.cancel()
        await c.seguirUnaVez(p)
        let vacia = Casa()
        vacia.sinAgente()
        #expect(vacia.conexion == .conectando, "sin nada en pantalla no hay nada viejo")
    }

    @Test func un409SeTrataComoPregunta() async {
        let p = PuertaFalsa(controles: Self.permite)
        let c = await casa([Self.luz], p), a = c.aparato("light.a")!
        p.respuesta = .rechazado(409, codigo: "confirmation_required")
        c.mandar(a, Orden(accion: "turn_off"))
        await hasta { a.pregunta != nil }
        #expect(a.pregunta == Orden(accion: "turn_off") && a.aviso == nil && a.e.encendida)
    }

    // MARK: Orders that cross

    @Test func brilloYColorSalenLosDosYEntreColoresGanaElUltimo() async {
        let p = PuertaFalsa(controles: Self.permite)
        p.tarda = .milliseconds(40)
        let c = await casa([Self.luz], p), a = c.aparato("light.a")!
        c.mandar(a, .brillo(20))
        await hasta { p.ordenes.count == 1 }
        c.mandar(a, .brillo(30))
        c.mandar(a, .blanco(4000, a.real))
        c.mandar(a, .color(tono: 0, viveza: 1))
        await hasta { p.ordenes.count == 3 }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(p.ordenes.count == 3 && p.ordenes.dropFirst().first?.1.contains(#""brightness_pct":30"#) == true)
        #expect(p.ordenes.last?.1.contains("rgb_color") == true)
        #expect(a.e.brilloPct == 30 && a.e.enColor)
    }

    @Test func elFalloDeUnaViejaNoTiraLaNueva() async {
        let p = PuertaFalsa(controles: Self.permite)
        p.tarda = .milliseconds(40)
        p.respuestas = [.rechazado(502, codigo: "ha_action_failed")]
        let c = await casa([Self.luz], p), a = c.aparato("light.a")!
        c.mandar(a, .brillo(20))
        await hasta { p.ordenes.count == 1 }
        c.mandar(a, Orden(accion: "turn_off"))
        await hasta { p.ordenes.count == 2 }
        #expect(p.ordenes.last?.1 == #"{"action":"turn_off"}"# && a.aviso == nil && !a.e.encendida)
        try? await Task.sleep(for: .milliseconds(80))
        #expect(a.aviso == nil && !a.e.encendida)
        p.respuestas = [nil, .rechazado(502, codigo: "ha_action_failed")]
        c.mandar(a, .brillo(20))
        await hasta { p.ordenes.count == 3 }
        c.mandar(a, Orden(accion: "turn_off"))
        await hasta { a.aviso != nil }
        #expect(a.aviso == .fallo("Home Assistant ha rechazado la orden.") && a.e.encendida, "la última sí avisa")
    }

    @Test func cancelarUnArrastreVuelveALoPedidoAntes() async {
        let p = PuertaFalsa(controles: Self.permite)
        p.tarda = .milliseconds(60)
        let c = await casa([Self.luz], p), a = c.aparato("light.a")!
        c.mandar(a, .brillo(20))
        await hasta { p.ordenes.count == 1 }
        a.tantea(.brillo(70))
        a.tantea(.brillo(90))
        a.suelta()
        #expect(a.e.brilloPct == 20, "con la otra orden en vuelo")
        a.suelta()
        #expect(a.e.brilloPct == 20, "sin arrastre no hace nada")
        // The house gets there while the hand is on it.
        a.tantea(.brillo(90))
        try? await Task.sleep(for: .milliseconds(90))
        c.recibir(.cambio(id: "light.a", estado: "on", cuando: nil, atr: Self.atr { $0.modosColor = ["color_temp"]; $0.brillo = 51; $0.kelvin = 3000 }))
        #expect(a.e.brilloPct == 90)
        a.suelta()
        #expect(a.pedido == nil && a.e.brilloPct == 20 && p.ordenes.count == 1)
    }

    @Test func losPermisosSeVuelvenALeer() async {
        let p = PuertaFalsa(controles: Self.permite)
        let c = await casa([Self.luz], p), a = c.aparato("light.a")!
        p.controles = #"{"light.a":[{"action":"turn_off","decision":"deny"}]}"#
        await c.seguirUnaVez(p)
        await hasta { !a.puede("turn_off") }
        #expect(!a.puede("turn_off"), "al volver a Casa")
        p.controles = Self.permite
        c.manda = false
        c.manda = true
        await hasta { a.puede("turn_off") }
        #expect(a.puede("turn_off"), "al cambiar lo que puede la cuenta")
    }

    @Test func alVolverTrasUnRatoNoSeOfreceNadaHastaLaFoto() async {
        let p = PuertaFalsa(controles: Self.permite)
        let c = await casa([Self.luz], p), a = c.aparato("light.a")!
        let poco = Task { await c.seguir(PuertaFalsa(flujos: [], controles: Self.permite), cuenta: "ana") }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(c.puede(a, "turn_off"), "un momento fuera no apaga nada")
        poco.cancel()
        await poco.value
        c.caducaFoto = .milliseconds(20)
        let rato = Task { await c.seguir(PuertaFalsa(flujos: [], controles: Self.permite), cuenta: "ana") }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(c.vieja && c.hayFoto && !c.puede(a, "turn_off") && c.conexion != .caida)
        rato.cancel()
        await rato.value
        let foto = "data: {\"type\":\"status\",\"status\":\"ready\"}\n\n" + #"data: {"type":"snapshot","entities":[{"entity_id":"light.a","state":"off"}]}"# + "\n\n"
        let bien = Task { await c.seguir(PuertaFalsa(flujos: [[foto]], controles: Self.permite), cuenta: "ana") }
        await hasta { !c.vieja && c.puede(a, "turn_on") }
        #expect(!c.vieja && !a.e.encendida && c.puede(a, "turn_on"))
        bien.cancel()
    }

    @Test func unaEscenaQueContesta409Pregunta() async {
        let p = PuertaFalsa(controles: #"{"scene.cine":[{"action":"turn_on","decision":"allow"}]}"#)
        p.respuestas = [.rechazado(409, codigo: "confirmation_required")]
        let c = await casa([Entidad(id: "scene.cine", nombre: "Cine", estado: "x")], p), a = c.aparato("scene.cine")!
        c.lanzar(a)
        await hasta { c.aviso != nil }
        #expect(c.aviso?.texto == "¿Poner «Cine»?" && c.aviso?.boton == "Sí, ponerla" && a.pregunta == nil)
        c.aviso?.accion?()
        await hasta { p.ordenes.count == 2 }
        #expect(p.ordenes.last?.1 == #"{"action":"turn_on","confirm":true}"#)
    }

    @Test func elAvisoCaducaAunqueNadieLoMire() async {
        let c = await casa([Self.luz], PuertaFalsa(controles: Self.permite))
        c.avisoDura = .milliseconds(100)
        c.apagar(["light.a"])
        await hasta { c.aviso != nil }
        #expect(c.aviso?.boton == "Deshacer")
        await hasta { c.aviso == nil }
        #expect(c.aviso == nil)
    }

    @Test func elGrupoNoAfirmaLoQueNoSabe() async {
        let si = #"[{"action":"turn_on","decision":"allow"},{"action":"turn_off","decision":"allow"}]"#
        let p = PuertaFalsa(controles: #"{"light.a":\#(si),"light.b":\#(si)}"#)
        var otra = Entidad(id: "light.b", nombre: "Techo", area: "s", estado: "on", atr: Self.luz.atr)
        otra.atr.brillo = 255
        let c = await casa([Self.luz, otra], p), a = c.aparato("light.a")!, b = c.aparato("light.b")!
        p.respuestas = [nil, .rechazado(504, codigo: "x")]
        c.apagar(["light.a", "light.b"])
        await hasta { c.aviso != nil }
        #expect(c.aviso?.texto == "Apagada 1 luz.")
        let dudosa = a.aviso == .duda ? a : b
        #expect(c.aviso?.fallo == "\(dudosa.real.nombre): no sabemos si ha cambiado.")
        c.aviso?.accion?()
        await hasta { p.ordenes.count == 4 }
        #expect(Set(p.ordenes.dropFirst(2).map(\.0)) == ["light.a", "light.b"], "lo dudoso también se deshace")
        await hasta { a.pedido == nil && b.pedido == nil }

        c.aviso = nil
        p.respuesta = .rechazado(504, codigo: "x")
        c.brillo([a, b], 30)
        await hasta { c.aviso != nil }
        #expect(c.aviso?.texto == "La casa no ha contestado." && c.aviso?.boton == "Deshacer")

        // A newer one takes the place of the one that waits: neither done nor failed.
        c.aviso = nil
        p.respuesta = nil
        p.tarda = .milliseconds(40)
        let n = p.ordenes.count
        c.mandar(a, .brillo(10))
        await hasta { p.ordenes.count == n + 1 }
        c.brillo([a, b], 40)
        c.mandar(a, .brillo(60))
        await hasta { c.aviso != nil }
        #expect(c.aviso?.texto == "1 luz al 40 %." && c.aviso?.fallo == nil)
        await hasta { p.ordenes.count == n + 3 }
        try? await Task.sleep(for: .milliseconds(80))
        c.aviso = nil
        c.mandar(a, .brillo(10))
        await hasta { p.ordenes.count == n + 4 }
        c.brillo([a], 40)
        c.mandar(a, .brillo(60))
        #expect(c.aviso == nil, "sustituida entera, no hay nada que decir")
    }

    @Test func laSirenaPreguntaSiempre() async {
        let p = PuertaFalsa(controles: #"{"siren.s":[{"action":"turn_on","decision":"allow"},{"action":"turn_off","decision":"allow"}]}"#)
        let c = await casa([Entidad(id: "siren.s", nombre: "Sirena", area: "s", estado: "off")], p), a = c.aparato("siren.s")!
        c.mandar(a, Orden(accion: "turn_on"))
        try? await Task.sleep(for: .milliseconds(20))
        #expect(a.pregunta != nil && p.ordenes.isEmpty && EstadoFicha.si(a) == "Hacer sonar")
        c.mandar(a, Orden(accion: "turn_on"), confirmada: true)
        await hasta { !p.ordenes.isEmpty }
        #expect(p.ordenes.count == 1)
    }

    @Test func loDeUnaCuentaNoSaleConLaSiguiente() async {
        let p = PuertaFalsa(controles: Self.permite)
        p.tarda = .milliseconds(40)
        let c = await casa([Self.luz], p), a = c.aparato("light.a")!
        c.apagar(["light.a"])
        await hasta { p.ordenes.count == 1 }
        c.vaciar()
        c.mandar(a, .brillo(20))
        c.brillo([a], 20)
        try? await Task.sleep(for: .milliseconds(80))
        #expect(p.ordenes.count == 1 && c.aviso == nil)
    }

    @Test func porFamiliasYLoIgualJunto() {
        let c = Casa()
        let luces = (0..<21).map { i in Entidad(id: "light.\(i)", nombre: i == 0 ? "Techo" : "Luz \(i)", area: i < 10 ? "s" : "b", estado: "on") }
        let resto = [
            Entidad(id: "cover.s", nombre: "Persiana", area: "s", estado: "open"), Entidad(id: "climate.s", nombre: "Clima", area: "s", estado: "off"),
            Entidad(id: "cover.b", nombre: "Persiana", area: "b", estado: "open"), Entidad(id: "climate.b", nombre: "Clima", area: "b", estado: "off"),
            Entidad(id: "sensor.d", nombre: "Señal", area: "b", estado: "9", categoria: "diagnostic"),
        ]
        c.recibir(.foto(FotoCasa(areas: [Area(area_id: "s", name: "Salón", floor_id: nil), Area(area_id: "b", name: "Baño", floor_id: nil)], entidades: resto + luces)))
        let p = TodosCasa.piezas(c, q: "", ancho: 700)
        var familias: [Dibujo.Familia] = [], paredes: [Int] = [], filas: [String] = []
        for x in p {
            switch x {
            case .familia(let f): familias.append(f)
            case .luces(let l, let grande): paredes.append(grande ? -1 : l.count)
            case .fila(let l): filas += l
            default: break
            }
        }
        #expect(familias == [.luces, .clima, .ajustes])
        // Never a last lamp alone from edge to edge, nor one larger than the rest.
        #expect(paredes == [10, 11])
        #expect(filas == ["climate.s", "climate.b", "cover.s", "cover.b"])
        #expect(p.last == .linea("sensor.d"))
    }

    private static let politicas = #"{"policies":[{"entity_id":"lock.p","mode":"everyday","known":true},{"entity_id":"light.a","mode":"futuro","known":false},{"entity_id":"switch.x","mode":"all_delicate","known":true},{"mal":1},{"entity_id":"light.ida_1","mode":"blocked","known":true}],"classifiable":["light.b","switch.x","scene.c"],"unclassified":["light.b","scene.c","switch.no_esta"]}"#

    @Test func loQueSeGuardaYLoQueCuenta() throws {
        let p = try JSONDecoder().decode(PoliticasCasa.self, from: Data(Self.politicas.utf8))
        #expect(p.modo("lock.p") == .catalogo && p.guardadas["lock.p"] == .cotidiano) // it no longer holds
        #expect(p.modo("light.a") == .intocable && p.explica("light.a").contains("no reconoce"))
        #expect(p.modo("switch.x") == .delicado && p.modo("light.b") == .catalogo && p.explica("light.b").hasPrefix("Sin clasificar"))
        #expect(!p.opciones("light.a").contains(.cotidiano) && p.opciones("light.b").contains(.cotidiano))
    }

    private func gestionada(_ p: PuertaFalsa) async -> Casa {
        let c = Casa()
        c.gestiona = true
        await c.seguirUnaVez(p)
        c.recibir(.foto(Self.foto([Self.luz, Entidad(id: "light.b", nombre: "Relé", area: "s", estado: "on"), Entidad(id: "scene.c", nombre: "Cine", estado: "x"), Entidad(id: "lock.p", nombre: "Puerta", area: "s", estado: "locked")])))
        await hasta { c.politicas != nil }
        return c
    }

    @Test func loSinClasificarSeEncuentraTambienLasEscenas() async {
        let p = PuertaFalsa()
        p.politicas = Self.politicas
        let c = await gestionada(p)
        #expect(c.sinClasificar.map(\.id) == ["scene.c", "light.b"])
        #expect(c.politicasSueltas.map(\.nombre) == ["Ida 1", "Puerta", "X"])
        c.gestiona = false // the leave is gone: so is what it let one see
        #expect(c.politicas == nil && c.sinClasificar.isEmpty)
        c.gestiona = true
        await hasta { c.politicas != nil }
        c.vaciar()
        #expect(c.politicas == nil && c.guardados.isEmpty)
    }

    @Test func clasificarEnsenaLoGuardado() async {
        let p = PuertaFalsa()
        p.politicas = Self.politicas
        let c = await gestionada(p)
        p.alClasificar = .rechazado(422, codigo: "not_classifiable")
        await c.clasificar("light.b", .cotidiano)
        #expect(c.guardados["light.b"] == .fallo("Este aparato no puede ser «Cotidiano».") && c.politicas?.modo("light.b") == .catalogo)
        // The answer was lost, but it was kept.
        p.alClasificar = .sinRespuesta
        p.politicasLuego = #"{"policies":[{"entity_id":"light.b","mode":"everyday","known":true}],"classifiable":["light.b"],"unclassified":[]}"#
        await c.clasificar("light.b", .cotidiano)
        #expect(c.guardados["light.b"] == .hecho && c.politicas?.modo("light.b") == .cotidiano && c.sinClasificar.isEmpty)
        // Taken, and reading it back fails: what shows is what was taken.
        p.alClasificar = nil
        p.politicasLuego = "roto"
        await c.clasificar("light.b", .intocable)
        #expect(c.guardados["light.b"] == .hecho && c.politicas?.modo("light.b") == .intocable)
        await c.clasificar("light.b", .catalogo)
        #expect(c.politicas?.guardadas["light.b"] == nil)
    }

    @Test func aUnaSesionDeAntesLeFaltaLaVoz() async throws {
        func yo(_ rol: String, _ permisos: String = "", scopes: String = #","scopes":["home:admin"]"#) -> String {
            #"{"user":{"id":"u","role":"\#(rol)","role_id":null},"permissions":[\#(permisos)]\#(scopes)}"#
        }
        func admin(_ permisos: String) -> String { #"{"permissions":[],"roles":[{"id":"admin","name":"Administrador","builtin":true,"adjusted":true,"permissions":[\#(permisos)]}]}"# }
        let voz = #""house.announce""#
        for (y, r, falta) in [
            (yo("owner"), "", true),
            (yo("admin"), admin(voz), true),
            (yo("member").replacingOccurrences(of: #""role_id":null"#, with: #""role_id":"voz""#), admin(voz).replacingOccurrences(of: #""id":"admin""#, with: #""id":"voz""#), true), // one of the home's own
            (yo("admin"), admin(""), false), // adjusted: the role does not give it
            (yo("admin"), "", false), // its role cannot be read
            (yo("owner", scopes: ""), "", false), // a gateway that does not say
            (yo("owner", voz, scopes: #","scopes":["home:announce"]"#), "", false),
        ] {
            let p = PuertaFalsa()
            (p.yo, p.roles) = (y, r)
            let c = await gestionada(p)
            await c.mirarSesion()
            #expect(c.sesionSinVoz == falta, "\(y) \(r)")
            c.vaciar()
            #expect(!c.sesionSinVoz)
        }
    }

    @Test func loNuevoSaleSoloEnLaActividad() async {
        let p = PuertaFalsa(controles: Self.permite), c = await gestionada(p), a = ActividadCasa(p)
        p.hojas = [0: Self.hoja([2, 1])]
        let sigue = Task { await a.seguir(c.movimientos(), espera: .zero) }
        #expect(await esperar { a.filas?.count == 2 && c.aparato("light.a")?.controles?.isEmpty == false })
        p.hojas[0] = Self.hoja([3, 2, 1])
        c.recibir(.cambio(id: "light.a", estado: "off", cuando: nil, atr: Atributos()))
        #expect(await esperar { a.filas?.map(\.id) == [3, 2, 1] })
        // One that fails says nothing over what is there.
        p.hojas = [:]
        c.recibir(.cambio(id: "light.a", estado: "on", cuando: nil, atr: Atributos()))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(a.fallo == nil && a.filas?.count == 3)
        sigue.cancel()
        await sigue.value
    }

    private static func hoja(_ ids: [Int]) -> String {
        #"{"actions":[\#(ids.map { #"{"id":\#($0),"at":"2026-12-20T10:00:00Z","entity_id":"lock.p","action":"unlock","outcome":"ok","actor":"device","device":null,"user":{"id":"u","name":"Ana"}}"# }.joined(separator: ","))]}"#
    }

    @Test func laActividadVaPorHojasYNoRepite() async {
        let p = PuertaFalsa(), a = ActividadCasa(p)
        await a.leer()
        #expect(a.filas == nil && a.fallo != nil)
        // The last of the page cannot be read: there is more all the same, and from there.
        p.hojas = [0: Self.hoja(Array((42...70).reversed())).replacingOccurrences(of: "]}", with: #",{"id":41}]}"#), 41: Self.hoja([41, 40, 39])]
        await a.reintentar()
        #expect(a.filas?.count == 29 && a.hayMas && a.fallo == nil)
        p.hojas[0] = Self.hoja(Array((43...72).reversed()))
        await a.leer()
        #expect(a.filas?.map(\.id) == Array((42...72).reversed()))
        await a.leerMas()
        #expect(a.filas?.suffix(3).map(\.id) == [42, 40, 39] && !a.hayMas)
        p.hojas[0] = Self.hoja(Array((170...199).reversed())) // a whole page of news: no gap is hidden
        await a.leer()
        #expect(a.filas?.count == 30 && a.hayMas)
        #expect(a.filas?[0].verbo == "Abrir" && a.filas?[0].quien == "Ana, desde un dispositivo que ya no está")
    }

    @Test func soloHablanLosAltavocesDeLaCasa() async {
        func a(_ id: String, _ mas: String) -> String { #"{"id":"\#(id)","name":"\#(id)","key_fp":"x","is_active":true,\#(mas)}"# }
        let p = PuertaFalsa()
        p.aparatos = "[" + [a("apagado", #""client_type":"esp32","connected":false"#), a("cocina", #""client_type":"esp32","connected":true"#), a("web", #""client_type":"web""#),
                            a("texto", #""client_type":"screen","output_mode":["text"]"#), a("mudo", #""client_type":"esp32","push_enabled":false"#),
                            a("ha", #""client_type":"ha""#), a("ana", #""client_type":"app","user_id":"u""#)].joined(separator: ",") + "]"
        let v = VozCasa(p)
        await v.cargar()
        #expect(v.altavoces?.map(\.id) == ["apagado", "cocina"] && v.destino == "cocina" && !v.puede)
        v.texto = " La cena está lista "
        p.alDecir = .rechazado(409, codigo: "device_no_audio")
        await v.decir()
        #expect(v.paso == .fallo("Está conectado, pero ahora no puede sonar.") && v.texto == " La cena está lista ")
        p.alDecir = nil
        await v.decir()
        #expect(p.dichos.last == "cocina: La cena está lista" && v.paso == .enviado("En cola en cocina.") && v.texto.isEmpty)
        // Gone after a failure: none is chosen for them, and nothing is said elsewhere.
        v.texto = "Otra vez"
        p.aparatos = "[" + a("apagado", #""client_type":"esp32","connected":true"#) + "]"
        p.alDecir = .rechazado(404, codigo: "device_not_found")
        await v.decir()
        #expect(v.destino == nil && !v.puede && v.texto == "Otra vez")
        await v.decir()
        #expect(p.dichos.count == 3)
        v.destino = "apagado"
        #expect(v.puede)
        v.texto = String(repeating: "a", count: 1001)
        #expect(!v.puede && v.largo != nil)
    }

    @Test func unSensorNoRehaceLaPagina() {
        let c = Casa()
        c.recibir(.foto(Self.foto([Self.luz, Entidad(id: "sensor.t", nombre: "Temperatura", clase: "temperature", area: "s", estado: "21")])))
        nonisolated(unsafe) var avisos = 0
        withObservationTracking { _ = TodosCasa.piezas(c, q: "temp", ancho: 700) } onChange: { avisos += 1 }
        c.recibir(.cambio(id: "sensor.t", estado: "22", cuando: nil, atr: Atributos()))
        c.recibir(.cambio(id: "light.a", estado: "off", cuando: nil, atr: Atributos()))
        #expect(avisos == 0)
        c.recibir(.foto(Self.foto([Self.luz, Entidad(id: "sensor.t", nombre: "Otro nombre", clase: "temperature", area: "s", estado: "22")])))
        #expect(avisos == 1)
    }

    @Test func buscarEncuentraLasEscenas() async {
        let c = await casa([Entidad(id: "scene.cine", nombre: "Cine", estado: "x")], PuertaFalsa(controles: #"{"scene.cine":[{"action":"turn_on","decision":"allow"}]}"#))
        #expect(["", "cin", "escena", "cena"].map { Escenas.lista(c, $0).count } == [1, 1, 1, 0])
    }

    @Test func enGrupoCuentaLoQueNoCambioYSeDeshace() async {
        let p = PuertaFalsa(controles: Self.permite)
        let c = await casa([Self.luz], p)
        c.apagar(["light.a"], todaLaCasa: true)
        await hasta { c.aviso != nil }
        #expect(c.aviso?.texto == "Apagada 1 luz de toda la casa." && c.aviso?.boton == "Deshacer")
        c.aviso?.accion?()
        await hasta { p.ordenes.count == 2 }
        #expect(p.ordenes.last?.1 == #"{"action":"turn_on","params":{"brightness_pct":50}}"#)
    }
}

private extension Casa {
    /// Leaves the door set without a stream running.
    func seguirUnaVez(_ p: PuertaFalsa) async {
        let t = Task { await seguir(p, cuenta: "ana") }
        for _ in 0..<200 where conexion != .viva { try? await Task.sleep(for: .milliseconds(2)) }
        t.cancel()
        await t.value
    }
}

@Suite struct OrdenCasaTests {
    @Test func parametrosPorTipo() {
        #expect(Orden.brillo(0) == Orden(accion: "turn_off"))
        #expect(Orden.brillo(42.4).params == ["brightness_pct": .entero(42)])
        var e = Entidad(id: "climate.a", estado: "heat")
        e.atr.temperaturaMin = 16
        e.atr.temperaturaMax = 28
        e.atr.paso = 0.1
        #expect(Orden.temperatura(21.72, e).params == ["temperature": .numero(21.7)])
        #expect(Orden.temperatura(99, e).params == ["temperature": .numero(28)])
        var l = Entidad(id: "light.a", estado: "on")
        #expect(Orden.blanco(9000, l).params == ["color_temp_kelvin": .entero(6535)])
        l.atr.kelvinMin = 2200
        l.atr.kelvinMax = 4000
        #expect(Orden.blanco(9000, l).params == ["color_temp_kelvin": .entero(4000)])
        #expect(Orden.color(tono: 240, viveza: 1).params == ["rgb_color": .rgb([0, 0, 255])])
        #expect(Orden.volumen(38).params == ["volume_level": .numero(0.38)])
        #expect(Orden.velocidad(0) == Orden(accion: "turn_off"))
        #expect(Orden.posicion(45).cuerpo(confirmado: true)["confirm"] as? Bool == true)
        #expect(Orden(accion: "stop").cuerpo(confirmado: false).keys.sorted() == ["action"])
    }

    @Test func infiereElDibujo() {
        func d(_ id: String, _ n: String, _ clase: String? = nil) -> Dibujo { Dibujo.de(Entidad(id: id, nombre: n, clase: clase)) }
        #expect(d("light.a", "Lámpara de pie") == .luz(.pie) && d("light.a", "Luz del techo") == .luz(.colgante))
        #expect(d("light.a", "Tira LED") == .luz(.tira) && d("light.a", "Mesilla de Ana") == .luz(.mesa) && d("light.a", "Baño") == .luz(.bombilla))
        #expect(d("media_player.a", "Salón", "tv") == .tele && d("media_player.a", "Tele") == .tele && d("media_player.a", "Cocina") == .altavoz)
        #expect(d("sensor.a", "Nevera", "temperature") == .nevera && d("sensor.a", "Salón", "temperature") == .termometro)
        #expect(d("binary_sensor.a", "Baño", "window") == .puerta && d("water_heater.a", "Termo") == .caja(.otro) && d("raro", "x") == .caja(.otro))
    }
}

@Suite struct DibujosTests {
    @Test func leeLosTrazados() {
        #expect(Trazo.leer("M10 20h5v-5H0Z").boundingRect == CGRect(x: 0, y: 15, width: 15, height: 5))
        #expect(Trazo.leer("M4 8l1.7-1.7.3-.7").currentPoint!.y.rounded(.toNearestOrEven) == 6)
        // A circle made of two arcs, and one with its flags stuck together.
        let c = Trazo.leer("M0 10A10 10 0 0 1 20 10A10 10 0 0 1 0 10").boundingRect
        #expect(abs(c.width - 20) < 0.1 && abs(c.height - 20) < 0.1)
        #expect(abs(Trazo.leer("M78 166A38 38 0 1 0 42 166").boundingRect.height - Trazo.leer("M78 166A38 38 0 1042 166").boundingRect.height) < 0.01)
    }

    /// Every colour and brightness a lamp may have: the ink reads on every pixel under the cable.
    @Test func laTintaSeLeeSiempre() {
        var peor = 99.0, peorArriba = 99.0
        var casos: [Entidad] = []
        for b in [3.0, 40, 90, 140, 200, 255] {
            for k in stride(from: 2000.0, through: 6500, by: 750) {
                var e = Entidad(id: "light.a", estado: "on")
                e.atr.modosColor = ["color_temp", "rgb"]; e.atr.brillo = b; e.atr.modoColor = "color_temp"; e.atr.kelvin = k
                casos.append(e)
            }
            for h in stride(from: 0.0, to: 360, by: 30) {
                var e = Entidad(id: "light.a", estado: "on")
                e.atr.modosColor = ["rgb"]; e.atr.brillo = b; e.atr.modoColor = "rgb"
                e.atr.rgb = ColorLuz.rgb(tono: h, viveza: 0.9).map { $0 * 255 }
                casos.append(e)
            }
        }
        for e in casos {
            let p = PanoLuz(e), (w, h, px) = p.pixeles(ancho: 180, alto: 150, foco: CGPoint(x: 64, y: 48))
            let tinta = p.tintaOscura ? ColorLuz.luminancia(.init(ColorLuz.lin(5 / 255), ColorLuz.lin(7 / 255), ColorLuz.lin(8 / 255))) : 1
            for y in 0..<h {
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    let l = ColorLuz.luminancia(.init(ColorLuz.lin(Double(px[i]) / 255), ColorLuz.lin(Double(px[i + 1]) / 255), ColorLuz.lin(Double(px[i + 2]) / 255)))
                    let c = (max(l, tinta) + 0.05) / (min(l, tinta) + 0.05)
                    if y * 3 >= 150 - 66 { peor = min(peor, c) } else { peorArriba = min(peorArriba, c) }
                }
            }
        }
        #expect(peor >= 4.5 && peorArriba >= 3, "peor bajo el cable \(peor), encima \(peorArriba)")
    }
}

@Suite struct RepartoTests {
    @Test func lasLucesLlenanSuPanelSinHuecos() {
        for n in 1...30 {
            for grande in [false, true] {
                for estrecho in [false, true] {
                    let h = Reparto.luces(n, grande: grande, estrecho: estrecho)
                    let filas = h.map { $0.fila + $0.filas }.max() ?? 0
                    var celdas = [Int](repeating: 0, count: filas * 60)
                    for c in h { for f in c.fila..<c.fila + c.filas { for x in c.x..<c.x + c.ancho { celdas[f * 60 + x] += 1 } } }
                    #expect(h.count == n && celdas.allSatisfy { $0 == 1 }, "\(n) luces, grande \(grande), estrecho \(estrecho)")
                }
            }
        }
    }

    @Test func lasFilasSonPocasYParejas() {
        #expect(Reparto.aparatos([1.2, 1.2, 1.2, 1.2, 1.2, 1.2], tope: 6.25) { $0 }.map(\.count) == [3, 3])
        #expect(Reparto.aparatos([9.0, 1], tope: 6.25) { $0 }.map(\.count) == [1, 1])
        #expect(Reparto.aparatos([Double](), tope: 6.25) { $0 }.isEmpty)
        let b = Reparto.bordes([1.5, 1.3, 2.08], ancho: 501, escala: 2)
        #expect(b.first == 0 && b.last == 501 && b.allSatisfy { ($0 * 2).rounded() == $0 * 2 })
    }

    @Test func buscaPorNombreEstanciaYFamilia() {
        let c = Casa()
        c.recibir(.foto(FotoCasa(areas: [Area(area_id: "s", name: "Salón", floor_id: nil), Area(area_id: "b", name: "Baño", floor_id: nil)], entidades: [
            Entidad(id: "light.t", nombre: "Lámpara", area: "s", estado: "on"), Entidad(id: "cover.p", nombre: "Persiana", area: "s", estado: "open"),
            Entidad(id: "cover.v", nombre: "Velux", area: "b", estado: "open"),
        ])))
        func sale(_ q: String) -> [String] {
            let p = TodosCasa.piezas(c, q: Dibujo.plano(q), ancho: 700)
            return ["light.t", "cover.p", "cover.v"].filter { i in p.contains { $0.tiene(i) } }
        }
        #expect(sale("") == ["light.t", "cover.p", "cover.v"])
        #expect(sale("LAMPARA") == ["light.t"])
        #expect(sale("salon") == ["light.t", "cover.p"])
        #expect(sale("clima y pers") == ["cover.p", "cover.v"])
        #expect(sale("ban") == ["cover.v"])
        #expect(TodosCasa.piezas(c, q: "zzz", ancho: 700).isEmpty)
    }

    @Test func loElegidoSaleUnaVezAunqueElMandoSeVaya() async {
        let t = Tanteo()
        var sale: [Double] = []
        t.mueve(20) { sale.append($0) }
        t.mueve(40) { sale.append($0) }
        t.suelta() // the hand, and then the view that goes away
        t.suelta()
        #expect(sale == [40] && t.valor == nil)
        t.tecla(45) { sale.append($0) }
        t.tecla(50) { sale.append($0) }
        t.suelta() // before the arrows' pause ends
        try? await Task.sleep(for: .milliseconds(450))
        #expect(sale == [40, 50])
        t.tecla(55) { sale.append($0) }
        // A loaded Mac runs the pause late: wait for it, not for a fixed time.
        for _ in 0..<100 where sale.count < 3 { try? await Task.sleep(for: .milliseconds(50)) }
        #expect(sale == [40, 50, 55], "sola, al parar")
        t.mueve(90) { sale.append($0) }
        t.olvida()
        t.suelta()
        #expect(sale.count == 3)
    }

    /// The line of one card goes on in the next: on the pixels, at every joint and at both ends.
    @Test(.sinCompetir) func laLineaNoSeCortaEntreFichas() throws {
        let c = Casa()
        func e(_ id: String, _ clase: String? = nil) -> Entidad { Entidad(id: id, nombre: "A", clase: clase, area: "s", estado: "on") }
        let l = [e("climate.a"), e("cover.a"), e("switch.a"), e("binary_sensor.a", "door"), e("vacuum.a")]
        c.recibir(.foto(FotoCasa(areas: [Area(area_id: "s", name: "S", floor_id: nil)], entidades: l)))
        let ids = l.map(\.id), ancho = 700.0
        let r = ImageRenderer(content: FilaAparatos(ids: ids, ancho: ancho).environment(c).environment(\.colorScheme, .dark).environment(\.displayScale, 2).background(.black))
        r.scale = 2
        let mapa = NSBitmapImageRep(cgImage: try #require(r.cgImage))
        let suelo = Int((208 * 0.88 + 10 - 12 * 0.88) * 2)
        let bordes = Reparto.bordes(ids.compactMap { c.aparato($0) }.map { Reparto.peso($0.dibujo) }, ancho: ancho, escala: 2)
        for b in bordes {
            for x in max(2, Int(b * 2) - 8)..<min(mapa.pixelsWide - 2, Int(b * 2) + 8) {
                let luz = (suelo - 3...suelo + 3).compactMap { mapa.colorAt(x: x, y: $0)?.usingColorSpace(.sRGB)?.brightnessComponent }.max() ?? 0
                #expect(luz > 0.6, "cortada en x \(x)")
            }
        }
    }
}
