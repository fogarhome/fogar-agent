import FogarWire
import SwiftUI

/// Agente: the agent inside this app as launchd runs it, with the one action that fits each state,
/// and the technical facts nobody needs every day.
struct AjustesAgente: View {
    @Environment(AgentLink.self) private var link
    @Environment(ServicioAgente.self) private var servicio

    var body: some View {
        Grupo(pie: "El agente es la parte de Fogar que sigue en marcha aunque cierres esta ventana.") {
            if let estado = servicio.estado {
                FilaAjuste(titulo: Textos.agenteTitulo(estado, enlace: link.state), detalle: Textos.servicioAgente(estado),
                     fallo: estado == .activo ? nil : servicio.error, fuerte: true) { accion(estado) }
                if estado == .activo {
                    Separador()
                    FilaAjuste(titulo: "Quitar el agente del arranque",
                         detalle: "Se para, y la app no podrá hablar con Fogar hasta que lo registres otra vez.",
                         fallo: servicio.error) {
                        Button("Quitar el registro") { Task { await servicio.quitar() } }
                            .buttonStyle(Pildora(pequena: true, ocupado: servicio.trabajando))
                            .disabled(servicio.trabajando)
                    }
                }
            } else {
                FilaAjuste(titulo: "Mirando si el agente está registrado…") {}
            }
        }
        Grupo(titulo: "Datos técnicos") {
            FilaDato(titulo: "Protocolo", valor: "v\(ipcVersion)")
            Separador()
            FilaDato(titulo: "Socket", valor: link.socketPath.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
        }
    }

    @ViewBuilder private func accion(_ estado: EstadoServicio) -> some View {
        switch estado {
        case .pendienteAprobacion:
            Button("Abrir Ítems de inicio…") { servicio.abrirItemsDeInicio() }
                .buttonStyle(Pildora(variante: .principal, pequena: true))
        case .desactivado, .noEncontrado:
            Button("Registrar el agente") { Task { await servicio.registrar() } }
                .buttonStyle(Pildora(variante: .principal, pequena: true, ocupado: servicio.trabajando))
                .disabled(servicio.trabajando)
        case .activo, .noIncluido:
            EmptyView()
        }
    }
}

extension Textos {
    /// The state in a few words. launchd having it registered does not mean it answers.
    static func agenteTitulo(_ e: EstadoServicio, enlace: AgentState) -> String {
        switch e {
        case .activo: if case .live = enlace { "En marcha" } else { titular(enlace).titulo }
        case .pendienteAprobacion: "Falta tu permiso"
        case .desactivado: "Sin registrar"
        case .noEncontrado: "macOS no lo encuentra"
        case .noIncluido: "Se arranca aparte"
        }
    }

    /// For the other parts of Ajustes; `nil` when there is nothing to say.
    static func agenteNoArranca(_ e: EstadoServicio) -> String? {
        switch e {
        case .pendienteAprobacion: "El agente necesita tu permiso para arrancar"
        case .desactivado, .noEncontrado: "El agente no arranca solo en este Mac"
        case .activo, .noIncluido: nil
        }
    }
}
