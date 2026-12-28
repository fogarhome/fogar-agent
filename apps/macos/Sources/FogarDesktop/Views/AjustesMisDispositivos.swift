import SwiftUI

/// Dispositivos: where this account is signed in, and leaving one of them.
struct AjustesMisDispositivos: View {
    @Environment(AgentLink.self) private var link
    var body: some View { PorCuenta { PaginaMios(link.pasarela) } }
}

private struct PaginaMios: View {
    @Environment(AgentLink.self) private var link
    @Environment(Navegacion.self) private var nav
    @State private var modelo: ModeloHogar
    @State private var retira: MiAparato?
    @State private var guardando = false
    @State private var fallo: String?

    init(_ p: Pasarela) { _modelo = State(initialValue: ModeloHogar(p, esencial: [.mios, .yo])) }

    var body: some View {
        Pagina(titulo: "Dispositivos") {
            SegunCarga(modelo: modelo) {
                Text("Donde has entrado con tu cuenta. Lo que hablas desde ellos es tuyo: no aparece en la tele ni en los dispositivos del hogar.").entrada()
                if !modelo.mios.isEmpty {
                    // The gateway does not say here which are connected: dashed is only the one that may not enter.
                    LineaAparatos(aparatos: modelo.mios.prefix(7).map { .init(id: $0.id, nombre: $0.name, tipo: $0.client_type, conectado: $0.is_active != false) })
                }
                Grupo {
                    if modelo.mios.isEmpty { Text("No hay ninguno.").meta().modifier(EnFila()) }
                    Filas(datos: modelo.mios) { a in
                        FilaAjuste(titulo: a.name, detalle: a.current == true ? "Este Mac"
                            : "Última vez: \(Textos.ultimaVez(a.last_seen_at))\(a.is_active == false ? " · Desactivado" : "")") {
                            // This Mac's session is the agent's: it is closed where the agent forgets it too.
                            Button("Quitar…") { if a.current == true { nav.abrirAjustes(.cuenta) { nav.pedirCierre = true } } else { retira = a } }
                                .buttonStyle(Pildora(pequena: true)).accessibilityLabel("Quitar \(a.name)")
                        }
                    }
                }
                let suena = modelo.mios.first { $0.id == modelo.yo?.notify_client_id }
                Grupo(titulo: "Avisos") {
                    FilaAjuste(titulo: "Suenan en", detalle: suena == nil ? "Sin uno elegido, tus recordatorios no suenan en ningún sitio: solo se leen." : "Ahí suenan tus recordatorios.", fallo: fallo) {
                        SelectorPildora(titulo: "Tus avisos suenan en", opciones: [("", "Ninguno")] + modelo.mios.filter { $0.is_active != false || $0.id == suena?.id }.map { ($0.id, $0.name) },
                                        vacio: "Uno que ya no está", elegida: modelo.yo?.notify_client_id ?? "", elegir: avisarEn)
                            .disabled(guardando)
                    }
                }
            }
        }
        .carga(modelo, link)
        .sheet(item: $retira) { a in
            HojaTexto(titulo: "¿Quitar «\(a.name)»?", texto: Textos.quitarDispositivo, etiqueta: "Tu contraseña actual",
                      secreto: true, boton: "Quitar", vale: { !$0.isEmpty }) { clave in
                await modelo.quitar(.myDeviceDelete, id: a.id, cuerpo: ["current_password": clave], releer: [.mios]) { modelo.mios.contains { $0.id == a.id } }
            }
        }
    }

    private func avisarEn(_ id: String) {
        guard id != modelo.yo?.notify_client_id ?? "" else { return }
        (guardando, fallo) = (true, nil)
        Task {
            let f = await modelo.escribir(.meUpdate, cuerpo: ["notify_client_id": id.isEmpty ? NSNull() : id as Any], releer: [.yo, .mios])
            // Without an answer, what was read again tells whether it was done.
            fallo = f.flatMap { modelo.yo?.notify_client_id ?? "" == id ? nil : modelo.motivo($0) }
            guardando = false
        }
    }
}
