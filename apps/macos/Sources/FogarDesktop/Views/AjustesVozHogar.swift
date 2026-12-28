import FogarWire
import SwiftUI

/// Voz: where the home's transcription and Fogar's voice come from. A change applies when the
/// gateway restarts, which is asked apart.
struct AjustesVozHogar: View {
    @Environment(AgentLink.self) private var link
    @State private var voz: VozHogar?
    @State private var pregunta: Pregunta?

    private enum Pregunta { case apagar, reiniciar }

    private static let servicios = [("fogar", "Fogar, en casa"), ("elevenlabs", "ElevenLabs"), ("off", "Apagado")]

    var body: some View {
        Pagina(titulo: "Voz") {
            if let voz, let guardada = voz.guardada, let form = Binding(Bindable(voz).form) {
                pagina(voz, guardada, form)
            } else if let f = voz?.falloCarga {
                Reintento(texto: f) { await voz?.cargar() }
            } else {
                Text("Leyendo la configuración…").meta()
            }
        }
        .barraGuardar(barra,
                      puede: voz?.puedeGuardar ?? false, guardando: voz?.tarea == .guardar, fallo: fallo) {
            guard let voz, let g = voz.guardada, let a = voz.form?.apaga(g) else { return }
            if a.stt || a.tts { pregunta = .apagar } else { Task { await voz.guardar() } }
        } descartar: { voz?.descartar() }
        .declaraSinGuardar(voz.map { $0.hayCambios && !$0.soloLectura } ?? false)
        .task {
            let v = VozHogar(link.pasarela)
            voz = v
            await v.cargar()
        }
        // Back from an outage; a restart asked here already waits for it by itself.
        .onChange(of: link.state.status?.phase == .ready) { _, si in
            if si, let voz, voz.tarea == nil { Task { await voz.cargar() } }
        }
        .onDisappear { voz?.cerrar() }
        .confirmationDialog(pregunta == .reiniciar ? "¿Reiniciar Fogar?" : "¿Apagar la voz?",
                            isPresented: Binding(get: { pregunta != nil }, set: { if !$0 { pregunta = nil } }), presenting: pregunta) { p in
            switch p {
            case .reiniciar: Button("Reiniciar", role: .destructive) { Task { await voz?.reiniciar() } }
            case .apagar: Button("Apagar y guardar", role: .destructive) { Task { await voz?.guardar() } }
            }
            Button("Cancelar", role: .cancel) {}
        } message: { p in
            switch p {
            case .reiniciar: Text("Afecta a todos: se cortarán las conversaciones y la voz abiertas unos segundos.")
            case .apagar: Text(apagado)
            }
        }
        .onChange(of: voz?.error) { _, e in if let e, !barra { AccessibilityNotification.Announcement(e).post() } } // the bar says its own
        .onChange(of: voz?.aviso) { _, a in if let a { AccessibilityNotification.Announcement(a).post() } }
    }

    private var barra: Bool { voz.map { $0.hayCambios && !$0.soloLectura && $0.tarea != .reiniciar } ?? false }

    private var fallo: String? {
        guard let voz, let e = voz.error else { return nil }
        return ([e] + voz.partes.map { "\(Textos.parteVoz($0.part)): \(Textos.resultadoVoz($0))" }).joined(separator: " ")
    }

    private var apagado: String {
        guard let g = voz?.guardada, let a = voz?.form?.apaga(g) else { return "" }
        return [a.stt ? "Nadie en la casa podrá hablarle a Fogar por voz." : nil,
                a.tts ? "Fogar no hablará a nadie: las respuestas saldrán solo en texto." : nil].compactMap { $0 }.joined(separator: " ")
    }

    @ViewBuilder private func pagina(_ voz: VozHogar, _ g: ConfigVoz, _ form: Binding<FormVoz>) -> some View {
        let f = form.wrappedValue, mal = voz.problemas
        if voz.soloLectura { Text(Textos.sinArchivoVoz).font(Tipo.cuerpo).foregroundStyle(Color.hueso).fixedSize(horizontal: false, vertical: true) }
        else if link.esDueno == false { Text(Textos.vozSoloDueno).font(Tipo.cuerpo).foregroundStyle(Color.hueso).fixedSize(horizontal: false, vertical: true) }
        if voz.tarea == .reiniciar {
            Grupo { FilaAjuste(titulo: "Reiniciando Fogar…", detalle: "Vuelve en unos segundos.", fuerte: true) { Giro().frame(width: 16, height: 16) } }
        } else if g.pending_restart == true {
            Grupo {
                FilaAjuste(titulo: "Cambios guardados: se aplican al reiniciar.", fuerte: true) {
                    Button("Reiniciar ahora…") { pregunta = .reiniciar }
                        .buttonStyle(Pildora(variante: voz.hayCambios ? .discreto : .principal, pequena: true)).disabled(voz.tarea != nil)
                }
            }
        }
        if voz.aviso == VozHogar.vuelto { Text(VozHogar.vuelto).meta() } // where the restart was pressed
        if let e = voz.error, !voz.hayCambios { FraseFallo(texto: e) }
        Group {
            Grupo(titulo: "Transcripción") {
                FilaForma(titulo: "Servicio", pista: f.stt == "elevenlabs" ? "El audio sale de casa y lo factura tu cuenta de ElevenLabs." : nil) {
                    SelectorPildora(titulo: "Servicio de transcripción", opciones: Self.servicios, elegida: f.stt) { form.wrappedValue.stt = $0 }.modifier(soloDueno)
                }
                if f.stt == "fogar" {
                    Separador()
                    direccion("Dirección de la transcripción", form.sttUrl, ejemplo: "127.0.0.1:8003", fallo: mal[.sttUrl])
                    Separador()
                    FilaClave(titulo: "Clave de la transcripción", puesta: g.stt.token_set == true, fallo: mal[.sttClave], clave: form.sttClave)
                }
                if f.stt != "off" {
                    Separador()
                    FilaForma(titulo: "Pausa para cortar (milésimas de segundo)",
                              pista: "Cuánto silencio cierra una frase: 0 lo apaga, o de 200 a 10000.", error: mal[.pausa]) {
                        Caja(titulo: "Pausa para cortar, en milésimas de segundo", texto: form.pausa, error: mal[.pausa]).frame(maxWidth: 300)
                    }
                }
                if f.stt == "fogar" {
                    Separador()
                    FilaInterruptor(titulo: "Si falla, usar ElevenLabs",
                                    detalle: "Con la reserva, el audio sale de casa y lo factura tu cuenta de ElevenLabs.", encendido: form.reserva).modifier(soloDueno)
                    Separador()
                    FilaInterruptor(titulo: "Subtítulos en vivo", detalle: "Muestra el texto mientras hablas.", encendido: form.subtitulos)
                }
            }
            Grupo(titulo: "Voz de Fogar") {
                FilaForma(titulo: "Servicio", pista: f.tts == "elevenlabs" ? "Lo que Fogar dice sale de casa y lo factura tu cuenta de ElevenLabs." : nil) {
                    SelectorPildora(titulo: "Servicio de la voz", opciones: Self.servicios, elegida: f.tts) { form.wrappedValue.tts = $0 }.modifier(soloDueno)
                }
                if f.tts == "fogar" {
                    Separador()
                    direccion("Dirección de la voz", form.ttsUrl, ejemplo: "127.0.0.1:8005", fallo: mal[.ttsUrl])
                    Separador()
                    FilaClave(titulo: "Clave de la voz", puesta: g.tts.token_set == true, fallo: mal[.ttsClave], clave: form.ttsClave)
                }
            }
            Grupo(titulo: "ElevenLabs", pie: "Una sola clave sirve para transcribir, para la voz y para la reserva.") {
                FilaClave(titulo: "Clave de ElevenLabs", puesta: g.elevenlabs?.api_key_set == true, clave: form.elevenClave)
                Separador()
                FilaForma(titulo: "Voz por defecto", pista: "El código de la voz en ElevenLabs con la que habla Fogar.", error: mal[.elevenVoz]) {
                    Caja(titulo: "Voz por defecto de ElevenLabs", texto: form.elevenVoz, error: mal[.elevenVoz]).frame(maxWidth: 300)
                }
            }
        }
        .disabled(voz.tarea != nil || voz.soloLectura)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Button(voz.tarea == .comprobar ? "Comprobando…" : "Comprobar") { Task { await voz.comprobar() } }
                    .buttonStyle(Pildora(pequena: true, ocupado: voz.tarea == .comprobar))
                    .disabled(voz.tarea != nil || !mal.isEmpty)
                if let a = voz.aviso, a != VozHogar.vuelto { Text(a).font(Tipo.texto(14)).foregroundStyle(Color.huesoSuave) }
            }
            if voz.error == nil { resultados(voz) }
        }
    }

    /// Where the home's voice goes. The gateway refuses it to anybody else.
    private var soloDueno: SoloDueno { SoloDueno(puede: link.esDueno != false) }

    private func direccion(_ etiqueta: String, _ texto: Binding<String>, ejemplo: String, fallo: String?) -> some View {
        FilaForma(titulo: "Dirección", pista: "Dirección y puerto, como \(ejemplo)", error: fallo) {
            Caja(titulo: etiqueta, texto: texto, error: fallo).frame(maxWidth: 300).modifier(soloDueno)
        }
    }

    private func resultados(_ voz: VozHogar) -> some View {
        ForEach(voz.partes, id: \.part) { r in
            let t = "\(Textos.parteVoz(r.part)): \(Textos.resultadoVoz(r))"
            if r.ok { Text(verbatim: t).font(Tipo.texto(14)).foregroundStyle(Color.huesoSuave) } else { FraseFallo(texto: t) }
        }
    }
}

private struct SoloDueno: ViewModifier {
    let puede: Bool
    func body(content: Content) -> some View {
        content.disabled(!puede).accessibilityHint(puede ? "" : "Solo lo cambia quien tiene el control total")
    }
}

/// A key: whether one is set, and a place to type another. The saved one is never shown.
private struct FilaClave: View {
    let titulo: String
    let puesta: Bool
    var fallo: String?
    @Binding var clave: String
    @State private var abierta = false

    var body: some View {
        // A problem with it opens it: there is nowhere else to solve it.
        if abierta || fallo != nil || !clave.isEmpty {
            FilaForma(titulo: titulo, pista: puesta ? "Sustituye a la que hay al guardar." : "Se pone al guardar.", error: fallo) {
                HStack(spacing: 6) {
                    Caja(titulo: titulo, texto: $clave, error: fallo, secreto: true, enfocada: abierta).frame(maxWidth: 300)
                    BotonQuitar(etiqueta: "No cambiar la clave") { clave = ""; abierta = false }
                }
            }
        } else {
            FilaAjuste(titulo: titulo, detalle: puesta ? "Puesta" : "Sin poner") {
                Button(puesta ? "Cambiar" : "Poner") { abierta = true }
                    .buttonStyle(Pildora(pequena: true))
                    .accessibilityLabel("\(puesta ? "Cambiar" : "Poner") \(titulo)")
            }
        }
    }
}

/// A page, or part of one, that could not be read.
struct Reintento: View {
    let texto: String
    let otraVez: () async -> Void
    @State private var va = false

    var body: some View {
        HStack(spacing: 14) {
            FraseFallo(texto: texto)
            Button("Reintentar") { va = true; Task { await otraVez(); va = false } }
                .buttonStyle(Pildora(pequena: true, ocupado: va)).disabled(va)
        }
    }
}
