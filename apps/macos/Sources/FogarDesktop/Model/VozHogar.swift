import FogarWire
import Foundation
import Observation

/// The home's voice as the gateway saved it (`voice`). A key never comes: only whether one is set.
nonisolated struct ConfigVoz: Decodable, Equatable, Sendable {
    nonisolated struct Servicio: Decodable, Equatable, Sendable {
        /// `fogar`, `elevenlabs` or `off`.
        let provider: String
        let url: String?
        let token_set: Bool?
        let partials: Bool?
    }

    nonisolated struct ElevenLabs: Decodable, Equatable, Sendable {
        let api_key_set: Bool?
        let tts_voice: String?
    }

    let stt: Servicio
    let tts: Servicio
    let stt_fallback: String?
    let stt_endpointing_ms: Int?
    let elevenlabs: ElevenLabs?
    let pending_restart: Bool?
    /// Goes back with a save, so nobody writes over somebody else's; `nil`, it cannot be saved from here.
    let etag: String?
}

/// One checked part of the voice; `detail` is the gateway's own sentence, without secrets.
nonisolated struct ParteVoz: Decodable, Equatable, Sendable {
    let part: String
    let ok: Bool
    let reason: String?
    let detail: String?
}

/// What the page edits. A key is only ever typed here: empty means «keep the saved one».
nonisolated struct FormVoz: Equatable, Sendable {
    var stt = "off", sttUrl = "", sttClave = ""
    var tts = "off", ttsUrl = "", ttsClave = ""
    var pausa = "", reserva = false, subtitulos = false
    var elevenClave = "", elevenVoz = ""

    init(_ c: ConfigVoz) {
        stt = c.stt.provider
        sttUrl = c.stt.url ?? ""
        tts = c.tts.provider
        ttsUrl = c.tts.url ?? ""
        pausa = c.stt_endpointing_ms.map(String.init) ?? ""
        reserva = c.stt_fallback == "elevenlabs"
        subtitulos = c.stt.partials ?? false
        elevenVoz = c.elevenlabs?.tts_voice ?? ""
    }

    enum Campo: Hashable { case sttUrl, sttClave, ttsUrl, ttsClave, pausa, elevenVoz }

    /// What is wrong with what was typed, so nothing is sent that cannot work.
    func problemas(_ c: ConfigVoz) -> [Campo: String] {
        var p: [Campo: String] = [:]
        func direccion(_ url: String, _ clave: String, _ s: ConfigVoz.Servicio, _ campo: Campo, _ campoClave: Campo) {
            let u = url.limpio
            if u.isEmpty { p[campo] = "Escribe la dirección y el puerto." }
            else if u.contains("://") { p[campo] = "Solo la dirección y el puerto, sin nada delante." }
            // A saved key only ever goes to the address it was saved for.
            else if u != s.url ?? "", s.token_set == true, clave.limpio.isEmpty {
                p[campoClave] = "Para una dirección nueva, escribe también su clave."
            }
        }
        if stt == "fogar" { direccion(sttUrl, sttClave, c.stt, .sttUrl, .sttClave) }
        if tts == "fogar" { direccion(ttsUrl, ttsClave, c.tts, .ttsUrl, .ttsClave) }
        if stt != "off", !(Int(pausa.limpio).map { $0 == 0 || (200...10_000).contains($0) } ?? false) {
            p[.pausa] = "Tiene que ser 0 o un número de 200 a 10000."
        }
        if elevenVoz.limpio.isEmpty, c.elevenlabs?.tts_voice?.isEmpty == false {
            p[.elevenVoz] = "Escribe el código de la voz."
        }
        return p
    }

    /// Only what changes against what is saved: what is not sent stays as it is, a key included.
    func cambios(_ c: ConfigVoz) -> [String: Any] {
        var d: [String: Any] = [:]
        func servicio(_ proveedor: String, _ url: String, _ clave: String, _ s: ConfigVoz.Servicio) -> [String: Any]? {
            guard proveedor == "fogar" else { return proveedor == s.provider ? nil : ["provider": proveedor] }
            var e: [String: Any] = ["provider": proveedor]
            if url.limpio != s.url ?? "" {
                e["url"] = url.limpio
                // The gateway wants the key with every new address; "" is a service without one.
                e["token"] = clave.limpio
            } else if !clave.limpio.isEmpty { e["token"] = clave.limpio }
            return e.count == 1 && proveedor == s.provider ? nil : e
        }
        d["stt"] = servicio(stt, sttUrl, sttClave, c.stt)
        d["tts"] = servicio(tts, ttsUrl, ttsClave, c.tts)
        if stt == "fogar" { // both only exist with Fogar's own transcriber
            if reserva != (c.stt_fallback == "elevenlabs") { d["stt_fallback"] = reserva ? "elevenlabs" : "off" }
            if subtitulos != (c.stt.partials ?? false) { d["transcriber_partials"] = subtitulos }
        }
        if stt != "off", let ms = Int(pausa.limpio), ms != c.stt_endpointing_ms { d["stt_endpointing_ms"] = ms }
        var eleven: [String: Any] = [:]
        if !elevenClave.limpio.isEmpty { eleven["api_key"] = elevenClave.limpio }
        if !elevenVoz.limpio.isEmpty, elevenVoz.limpio != c.elevenlabs?.tts_voice ?? "" { eleven["tts_voice"] = elevenVoz.limpio }
        if !eleven.isEmpty { d["elevenlabs"] = eleven }
        return d
    }

    /// «Comprobar» asks both services always: the gateway only checks the parts it is sent, and an
    /// empty body would answer that all is well without looking.
    func comprobacion(_ c: ConfigVoz) -> [String: Any] {
        cambios(c).merging(["stt": ["provider": stt], "tts": ["provider": tts]]) { mio, _ in mio }
    }

    /// The services this change turns off for everybody: it asks first.
    func apaga(_ c: ConfigVoz) -> (stt: Bool, tts: Bool) {
        (stt == "off" && c.stt.provider != "off", tts == "off" && c.tts.provider != "off")
    }

    /// This form over a newer reading: what the person touched stays, the rest is the new one's.
    func sobre(_ nueva: ConfigVoz, antes: ConfigVoz) -> FormVoz {
        let vieja = FormVoz(antes)
        var f = FormVoz(nueva)
        func pasa<T: Equatable>(_ k: WritableKeyPath<FormVoz, T>) {
            if self[keyPath: k] != vieja[keyPath: k] { f[keyPath: k] = self[keyPath: k] }
        }
        pasa(\.stt); pasa(\.sttUrl); pasa(\.sttClave)
        pasa(\.tts); pasa(\.ttsUrl); pasa(\.ttsClave)
        pasa(\.pausa); pasa(\.reserva); pasa(\.subtitulos)
        pasa(\.elevenClave); pasa(\.elevenVoz)
        return f
    }

    var llevaClave: Bool { [sttClave, ttsClave, elevenClave].contains { !$0.limpio.isEmpty } }

    mutating func vaciarClaves() { sttClave = ""; ttsClave = ""; elevenClave = "" }
}

private extension String {
    /// A pasted key or address often carries a space or a line end.
    nonisolated var limpio: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Ajustes › Voz: reads, checks, saves and restarts. Lives as long as its page.
@Observable
final class VozHogar {
    enum Tarea { case comprobar, guardar, reiniciar }

    private(set) var guardada: ConfigVoz?
    var form: FormVoz?
    private(set) var falloCarga: String?
    private(set) var tarea: Tarea?
    private(set) var error: String?
    private(set) var partes: [ParteVoz] = []
    /// What happened, in a sentence, when it was not a failure.
    private(set) var aviso: String?
    @ObservationIgnored private let pasarela: Pasarela
    @ObservationIgnored private let pausaReinicio: Duration
    @ObservationIgnored private var cerrada = false

    private static let noSeSabe = "Se ha cortado y no se sabe si se ha guardado. Se mirará al volver la conexión."
    static let vuelto = "Fogar ha vuelto y ya usa lo guardado."

    init(_ pasarela: Pasarela, pausaReinicio: Duration = .seconds(1)) {
        self.pasarela = pasarela
        self.pausaReinicio = pausaReinicio
    }

    var hayCambios: Bool { guardada.map { FormVoz($0) != form } ?? false }
    var soloLectura: Bool { guardada.map { $0.etag == nil } ?? false }
    var problemas: [FormVoz.Campo: String] { guardada.flatMap { form?.problemas($0) } ?? [:] }
    var puedeGuardar: Bool {
        guard let guardada, let form, !soloLectura, tarea == nil, problemas.isEmpty else { return false }
        return !form.cambios(guardada).isEmpty
    }

    func cargar() async {
        cerrada = false
        falloCarga = nil
        do {
            try await leer()
            if error == Self.noSeSabe { error = nil } // now it is: what is still unsaved is on the page
        } catch { falloCarga = Textos.voz(error) }
    }

    /// Reads again under what is being edited.
    private func leer() async throws(FalloPasarela) {
        let nueva = try await pasarela.leer(ConfigVoz.self, .voice)
        form = guardada.flatMap { form?.sobre(nueva, antes: $0) } ?? FormVoz(nueva)
        guardada = nueva
    }

    func descartar() {
        form = guardada.map(FormVoz.init)
        limpiar()
    }

    private func limpiar() { error = nil; partes = []; aviso = nil }

    /// The page goes: no key stays in memory and nothing keeps asking.
    func cerrar() {
        cerrada = true
        form?.vaciarClaves()
    }

    func comprobar() async {
        guard let guardada, let form, tarea == nil, problemas.isEmpty else { return }
        tarea = .comprobar
        defer { tarea = nil }
        limpiar()
        do {
            let r = try await pasarela.leer(Resultados.self, .voiceVerify, cuerpo: form.comprobacion(guardada))
            partes = r.results
            if r.ok { aviso = hayCambios ? "Todo responde. Guarda para aplicarlo." : "Todo responde." }
        } catch { self.error = Textos.voz(error) }
    }

    func guardar() async {
        guard puedeGuardar, let antes = guardada, let etag = antes.etag, let mio = form else { return }
        tarea = .guardar
        defer { tarea = nil }
        limpiar()
        do {
            let (estado, datos) = try await pasarela.responder(.voiceUpdate, id: etag, cuerpo: mio.cambios(antes))
            if estado == 422, let r = try? JSONDecoder().decode(Resultados.self, from: datos) {
                partes = r.results.filter { !$0.ok }
                error = "No se ha guardado nada: algo no ha pasado la comprobación."
                return
            }
            guard (200..<300).contains(estado) else { throw FalloPasarela.rechazado(estado, codigo: Pasarela.codigo(datos)) }
            guard let nueva = try? JSONDecoder().decode(ConfigVoz.self, from: datos) else { throw FalloPasarela.ilegible }
            guardada = nueva
            form = FormVoz(nueva)
            aviso = "Guardado."
        } catch {
            let f = error as? FalloPasarela ?? .sinRespuesta
            self.error = Textos.voz(f)
            switch f {
            case .rechazado(409, _):
                try? await leer() // somebody saved first: theirs, with this person's edits on top
            case _ where f.incierta:
                // It may have been saved: look, never send it again alone.
                guard (try? await leer()) != nil, let guardada else { self.error = Self.noSeSabe; return }
                guard guardada.etag != etag else { self.error = "Fogar no ha contestado y no se ha guardado nada. Prueba otra vez."; return }
                form?.vaciarClaves() // the file changed after sending them
                // Nothing that is read tells whether a key arrived, nor whether that change was this one.
                if mio.llevaClave {
                    self.error = "Se ha cortado y no se sabe si la clave se ha guardado. Pulsa Comprobar y, si la rechaza, ponla otra vez."
                } else if form?.cambios(guardada).isEmpty == true { (self.error, aviso) = (nil, "Guardado.") }
            default: break
            }
        }
    }

    /// Only after the person confirmed: it cuts everybody's conversations for a few seconds.
    func reiniciar() async {
        guard tarea == nil else { return }
        tarea = .reiniciar
        defer { tarea = nil }
        limpiar()
        do { try await pasarela.pedir(.systemRestart) } catch {
            // No answer: it may be restarting already, so it is looked at, not asked again.
            guard error.incierta else {
                self.error = Textos.voz(error, reinicio: true)
                return
            }
        }
        var contesta = false
        for _ in 0..<90 where !cerrada {
            try? await Task.sleep(for: pausaReinicio)
            contesta = (try? await leer()) != nil
            // Back after a cut is not enough: only this says that what is saved is in use.
            if contesta, guardada?.pending_restart != true {
                aviso = Self.vuelto
                return
            }
        }
        if !cerrada {
            error = contesta ? "Fogar contesta, pero todavía no usa lo guardado. Prueba a reiniciarlo otra vez."
                : "Fogar no ha vuelto todavía. Mira el servidor donde está instalado."
        }
    }

    private nonisolated struct Resultados: Decodable {
        let ok: Bool
        let results: [ParteVoz]
    }
}

extension Textos {
    static func voz(_ f: FalloPasarela, reinicio: Bool = false) -> String {
        guard case .rechazado(let estado, let codigo) = f else { return f.texto }
        return switch codigo {
        case "owner_required": "Solo quien tiene el control total puede cambiar el servicio o la dirección."
        case "insecure_transport": "Este Mac habla con Fogar sin cifrar, así que no se pueden mandar claves. Conéctalo por su dirección https o por Tailscale."
        case "config_changed": "Alguien ha guardado otros cambios mientras tanto. Los tuyos siguen aquí: revísalos y guarda otra vez."
        case "config_file_missing": sinArchivoVoz
        case "config_invalid": "La configuración del servidor tiene errores. Hay que corregirla allí."
        case "write_failed": "El servidor no ha podido guardar el cambio."
        case "audit_unavailable": "No se ha podido apuntar en el registro, así que no se ha cambiado nada. Prueba otra vez."
        case "rate_limited": reinicio ? "Acaba de reiniciarse. Espera un momento." : "Demasiado seguido. Espera unos segundos y prueba otra vez."
        case "restart_unsupported": "Este Fogar no sabe reiniciarse solo. Reinícialo en el servidor."
        case "restart_in_progress": "Ya se está reiniciando. Espera a que vuelva."
        default: estado == 422 ? "Algún valor no vale. Revisa los campos." : f.texto
        }
    }

    static let vozSoloDueno = "Solo quien tiene el control total puede cambiar el servicio, la dirección o la reserva: deciden adónde va la voz de la casa. Lo demás lo puedes cambiar tú."
    static let sinArchivoVoz = "En este Fogar la voz se configura en el servidor. Aquí solo se puede ver."

    static func parteVoz(_ p: String) -> String {
        switch p {
        case "stt": "Transcripción"
        case "tts": "Voz de Fogar"
        case "stt_fallback": "Reserva con ElevenLabs"
        case "stt_endpointing_ms": "Pausa para cortar"
        case "transcriber_partials": "Subtítulos en vivo"
        case "elevenlabs": "ElevenLabs"
        default: "Configuración"
        }
    }

    /// The reason in this app's words; the gateway's own sentence only for what has none.
    static func resultadoVoz(_ r: ParteVoz) -> String {
        switch r.reason ?? "" {
        case "ok": "Responde."
        case "pairing_required": "Responde, pero pide emparejar."
        case "rejected": "Ha rechazado la clave."
        case "timeout": "No ha contestado a tiempo."
        case "unreachable": "No responde."
        case "token_required_for_new_url": "Para una dirección nueva, escribe también su clave."
        default: r.detail.flatMap { $0.isEmpty ? nil : $0 } ?? (r.ok ? "Bien." : "No ha pasado la comprobación.")
        }
    }
}
