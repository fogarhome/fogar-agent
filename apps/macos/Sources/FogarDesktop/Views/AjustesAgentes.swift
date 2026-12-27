import SwiftUI

/// Agentes: the ones this account may talk to, and the one that answers when none is chosen.
struct AjustesAgentes: View {
    @Environment(AgentLink.self) private var link
    var body: some View { PaginaAgentes(link.pasarela).id(link.cuentaActual) }
}

private struct PaginaAgentes: View {
    @Environment(AgentLink.self) private var link
    @State private var modelo: ModeloHogar

    init(_ p: Pasarela) { _modelo = State(initialValue: ModeloHogar(p, esencial: [.agentes])) }

    var body: some View {
        Pagina(titulo: "Agentes") {
            SegunCarga(modelo: modelo) {
                let a = modelo.agentes?.agents ?? []
                Grupo(pie: a.count > 1 ? "Con cuál hablas se elige al empezar un chat." : nil) {
                    if a.isEmpty { Text("Todavía no puedes hablar con ninguno. Quien lleva las personas de este Fogar te los puede dar.").meta().modifier(EnFila()) }
                    ForEach(a, id: \.self) { nombre in
                        if nombre != a.first { Separador() }
                        FilaAjuste(titulo: nombre, detalle: nombre == modelo.agentes?.default ? "El de siempre: contesta si no eliges otro." : nil) {}
                    }
                }
            }
        }
        .carga(modelo, link)
    }
}
