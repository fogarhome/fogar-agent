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

    init(_ p: Pasarela) { _modelo = State(initialValue: ModeloHogar(p, esencial: [.mios, .yo])) }

    var body: some View {
        Pagina(titulo: "Dispositivos") {
            SegunCarga(modelo: modelo) {
                Text("Donde has entrado con tu cuenta. Lo que hablas desde ellos es tuyo: no aparece en la tele ni en los aparatos del hogar.").meta()
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 16).padding(.bottom, -14)
                if !modelo.mios.isEmpty {
                    // The gateway does not say here which are connected: none is drawn as away.
                    LineaAparatos(aparatos: modelo.mios.prefix(7).map { .init(id: $0.id, nombre: $0.name, tipo: $0.client_type, conectado: true) })
                }
                Grupo {
                    if modelo.mios.isEmpty { Text("No hay ninguno.").meta().modifier(EnFila()) }
                    Filas(datos: modelo.mios) { a in
                        FilaAjuste(titulo: a.name, detalle: a.current == true ? "Este Mac"
                            : "Última vez: \(Textos.ultimaVez(a.last_seen_at))\(a.is_active == false ? " · Desactivado" : "")") {
                            // This Mac's session is the agent's: it is closed where the agent forgets it too.
                            Button("Retirar…") { if a.current == true { nav.abrirAjustes(.cuenta); nav.pedirCierre = true } else { retira = a } }
                                .buttonStyle(Pildora(pequena: true)).accessibilityLabel("Retirar \(a.name)")
                        }
                    }
                }
                let suena = modelo.mios.first { $0.id == modelo.yo?.notify_client_id }
                Grupo(titulo: "Avisos") {
                    FilaAjuste(titulo: "Avisos en…", detalle: suena == nil ? "Sin uno elegido, tus recordatorios no suenan en ningún sitio: solo se leen." : "Ahí suenan tus recordatorios.") {
                        Text(suena?.name ?? "Ninguno").font(Tipo.cuerpo).foregroundStyle(Color.huesoSuave).lineLimit(1).truncationMode(.middle)
                    }
                }
            }
        }
        .carga(modelo, link)
        .sheet(item: $retira) { a in
            HojaTexto(titulo: "¿Retirar «\(a.name)»?", texto: "Dejas de tener acceso desde ahí y se desconecta ya.", etiqueta: "Tu contraseña actual",
                      secreto: true, boton: "Retirar", vale: { !$0.isEmpty }) { clave in
                await modelo.quitar(.myDeviceDelete, id: a.id, cuerpo: ["current_password": clave], releer: [.mios]) { modelo.mios.contains { $0.id == a.id } }
            }
        }
    }
}
