import FogarWire
import SwiftUI

/// How a «Cerrar sesión» went.
struct AvisoCierre {
    let texto: String
    var fallo = false
}

/// Cuenta: who is signed in, where, and signing out (the agent forgets the account).
struct AjustesCuenta: View {
    @Environment(AgentLink.self) private var link
    @Environment(Navegacion.self) private var nav
    @Binding var trabajando: Bool
    @Binding var cierre: AvisoCierre?
    @State private var confirmar = false

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            switch link.state {
            case .live(let s) where s.phase != .notPaired: sesion(s)
            case .live:
                Grupo {
                    FilaAjuste(titulo: "No hay ninguna sesión iniciada en este Mac") {
                        Button("Iniciar sesión…") { nav.seccion = .iniciarSesion }.buttonStyle(Pildora(pequena: true))
                    }
                }
            default:
                Grupo { FilaAjuste(titulo: "Sin el agente no se sabe si este Mac tiene una sesión iniciada") {} }
            }
            if let cierre {
                Group {
                    if cierre.fallo { FraseFallo(texto: cierre.texto) } else {
                        Text(cierre.texto).font(Tipo.cuerpo).foregroundStyle(Color.hueso).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
        // «Cerrar sesión…» from the sidebar's account block: the same confirmation as the button.
        .onChange(of: nav.pedirCierre, initial: true) { _, pedido in
            guard pedido else { return }
            nav.pedirCierre = false
            if link.state.status.map({ $0.phase != .notPaired }) == true { confirmar = true }
        }
    }

    @ViewBuilder private func sesion(_ s: WireStatus) -> some View {
        let nombre = Textos.nombreCuenta(s)
        Grupo {
            HStack(spacing: 14) {
                Text(nombre.prefix(1).uppercased()).font(Tipo.titular(20)).foregroundStyle(Color.sobreAccion)
                    .frame(width: 48, height: 48).background(Circle().fill(Color.accion))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(nombre).font(Tipo.h2).foregroundStyle(Color.hueso)
                    let detalle = Textos.detalleCuenta(s)
                    Text(detalle.isEmpty ? "Sesión iniciada en este Mac" : detalle).meta()
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 5)
            .modifier(EnFila())
            .accessibilityElement(children: .combine)
            if let usuario = [s.account?.username, s.gateway?.user].compactMap({ $0 }).first(where: { !$0.isEmpty }), usuario != nombre {
                Separador()
                FilaDato(titulo: "Usuario", valor: usuario)
            }
            if let g = s.gateway {
                Separador()
                FilaDato(titulo: "Conectado a", valor: g.name)
                Separador()
                FilaDato(titulo: "Dirección", valor: sinEsquema(g.address))
            }
        }
        Grupo {
            FilaAjuste(titulo: "Cerrar sesión en este Mac", detalle: "Para volver necesitarás tu usuario y tu contraseña.") {
                Button("Cerrar sesión…") { confirmar = true }
                    .buttonStyle(Pildora(pequena: true, ocupado: trabajando))
                    .disabled(trabajando)
                    .confirmationDialog(
                        s.gateway.map { "¿Cerrar sesión en \($0.name)?" } ?? "¿Cerrar sesión?",
                        isPresented: $confirmar
                    ) {
                        Button("Cerrar sesión", role: .destructive, action: cerrarSesion)
                        Button("Cancelar", role: .cancel) {}
                    } message: {
                        Text("El agente borra la sesión de este Mac y se desconecta. Para volver, necesitarás tu usuario y tu contraseña.")
                    }
            }
        }
    }

    private func cerrarSesion() {
        trabajando = true
        cierre = nil
        Task {
            defer { trabajando = false }
            do {
                cierre = AvisoCierre(texto: Textos.sesionCerrada(gatewayAlcanzado: try await link.logout()))
            } catch {
                cierre = AvisoCierre(texto: Textos.fallo(error), fallo: true)
            }
            if let cierre { AccessibilityNotification.Announcement(cierre.texto).post() }
        }
    }
}

/// A fact to read (and copy), not to change. A long one is cut in the middle and whole in its tooltip.
struct FilaDato: View {
    let titulo: String
    let valor: String

    var body: some View {
        FilaAjuste(titulo: titulo) {
            Text(valor).font(Tipo.cuerpo).foregroundStyle(Color.huesoSuave)
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(valor)
        }
    }
}
