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
    @State private var trabajando = false
    @State private var cierre: AvisoCierre?
    @State private var confirmar = false

    var body: some View {
        Pagina(titulo: "Cuenta") {
            switch link.state {
            case .live(let s) where s.phase != .notPaired: sesion(s)
            case .live:
                Grupo {
                    FilaAjuste(titulo: "No hay ninguna sesión iniciada en este Mac") {
                        Button("Iniciar sesión…") { nav.ir(.iniciarSesion) }.buttonStyle(Pildora(pequena: true))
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
        // «Cerrar sesión…» from the strip's account menu: the same confirmation as the button.
        .onChange(of: nav.pedirCierre, initial: true) { _, pedido in
            guard pedido else { return }
            nav.pedirCierre = false
            if link.state.status.map({ $0.phase != .notPaired }) == true { confirmar = true }
        }
    }

    @ViewBuilder private func sesion(_ s: WireStatus) -> some View {
        let nombre = Textos.nombreCuenta(s)
        let usuario = [s.account?.username, s.gateway?.user].compactMap { $0 }.first { !$0.isEmpty }
        HStack(spacing: 18) {
            Text(nombre.prefix(1).uppercased()).font(Tipo.texto(34, peso: 350)).foregroundStyle(Color.hueso)
                .frame(width: 76, height: 76).padding(.leading, 30).padding(.bottom, 37)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(nombre).font(Tipo.texto(26, peso: 350)).foregroundStyle(Color.hueso).lineLimit(2).help(nombre)
                if let usuario, usuario != nombre { Text("Usuario: \(usuario)").font(Tipo.texto(14)).foregroundStyle(Color.huesoSuave).lineLimit(1).textSelection(.enabled) }
                if s.account != nil { Text(Textos.detalleCuenta(s)).font(Tipo.texto(14)).foregroundStyle(Color.huesoSuave).lineLimit(1).help(Textos.detalleCuenta(s)) }
            }
            // Off the line they stand over.
            .padding(.trailing, 16).padding(.bottom, 26)
            Spacer(minLength: 0)
            PorCuenta { MiContrasena(link.pasarela) { bien in
                cierre = bien ? AvisoCierre(texto: "Contraseña cambiada. Donde ya habías entrado sigues dentro.") : nil
                if let cierre { AccessibilityNotification.Announcement(cierre.texto).post() }
            } }
                .padding(.trailing, 16).padding(.bottom, 26)
        }
        .frame(height: 128)
        .background { SiluetaCuenta().stroke(Color.hueso, style: StrokeStyle(lineWidth: 2.5, lineCap: .round)).accessibilityHidden(true) }
        .background(Color.vidrioFino)
        .clipShape(RoundedRectangle(cornerRadius: Medida.radioBloque))
        .overlay(RoundedRectangle(cornerRadius: Medida.radioBloque).strokeBorder(Color.veta, lineWidth: 1))
        Grupo(titulo: "Tus lugares", pie: "Aquí puedes hacer lo que permita tu rol.") {
            FilaAjuste(titulo: s.gateway?.name ?? "Este Fogar", detalle: s.gateway.map { sinEsquema($0.address) }) {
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

private struct MiContrasena: View {
    @Environment(AgentLink.self) private var link
    @State private var modelo: ModeloHogar
    @State private var abierta = false
    let cambiada: (Bool) -> Void

    init(_ p: Pasarela, cambiada: @escaping (Bool) -> Void) {
        _modelo = State(initialValue: ModeloHogar(p, esencial: [.yo]))
        self.cambiada = cambiada
    }

    var body: some View {
        // The group is always there: it is what loads.
        ZStack {
            if let yo = modelo.alcance, let via = modelo.viaContrasena {
                Button("Cambiar contraseña…") { abierta = true }.buttonStyle(Pildora(pequena: true)).fixedSize()
                    .sheet(isPresented: $abierta) {
                        switch via {
                        case .propia: HojaMiContrasena(modelo: modelo, alAcabar: cambiada)
                        case .comoPersona: HojaContrasena(modelo: modelo, id: yo.yo, titulo: "Tu contraseña nueva", texto: "Donde ya has entrado sigues dentro.", alAcabar: cambiada)
                        }
                    }
            }
        }
        .carga(modelo, link)
    }
}

/// The current password and the new one, twice: who mistypes it cannot set it again alone. They go
/// when the sheet does.
private struct HojaMiContrasena: View {
    let modelo: ModeloHogar
    let alAcabar: (Bool) -> Void
    @State private var actual = ""
    @State private var nueva = ""
    @State private var repetida = ""
    @State private var fallo: String?
    @State private var trabajando = false
    @Environment(\.dismiss) private var cerrar

    private var vale: Bool { !actual.isEmpty && BorradorPersona.claveVale(nueva) && repetida == nueva }

    var body: some View {
        Hoja(titulo: "Cambiar tu contraseña", texto: "Donde ya has entrado sigues dentro. Si alguien no debería estarlo, quita su dispositivo en Ajustes, Dispositivos.", fallo: fallo) {
            Group {
                campo("Contraseña actual", $actual, enfocada: true)
                campo("Contraseña nueva", $nueva, pista: "8 caracteres o más.")
                campo("Repite la nueva", $repetida, error: nueva.hasPrefix(repetida) ? nil : "No es igual que la nueva.")
            }
            .disabled(trabajando)
        } botones: {
            Button("Cancelar", role: .cancel) { cerrar() }.buttonStyle(Pildora(pequena: true)).keyboardShortcut(.cancelAction).disabled(trabajando)
            Button("Cambiarla", action: aceptar).buttonStyle(Pildora(variante: .principal, pequena: true, ocupado: trabajando))
                .disabled(trabajando || !vale)
        }
        .interactiveDismissDisabled(trabajando)
        .onDisappear { (actual, nueva, repetida) = ("", "", "") }
    }

    private func campo(_ titulo: String, _ texto: Binding<String>, pista: String? = nil, error: String? = nil, enfocada: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(titulo).font(Tipo.etiqueta).foregroundStyle(Color.hueso).accessibilityHidden(true)
            Caja(titulo: titulo, texto: texto, error: error, secreto: true, alAceptar: aceptar, enfocada: enfocada)
            if let error { FraseFallo(texto: error) }
            if let pista { Text(pista).meta() }
        }
    }

    private func aceptar() {
        guard vale, !trabajando else { return }
        let (vieja, elegida) = (actual, nueva)
        actual = ""
        (trabajando, fallo) = (true, nil)
        Task {
            fallo = await modelo.cambiarMiContrasena(actual: vieja, nueva: elegida)
            trabajando = false
            alAcabar(fallo == nil)
            if fallo == nil { cerrar() }
        }
    }
}

/// A head drawn with the line of the floor, around the initial (the prototype's path).
private struct SiluetaCuenta: Shape {
    nonisolated func path(in r: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: r.minX, y: 104))
            p.addLine(to: CGPoint(x: 22, y: 104))
            p.addCurve(to: CGPoint(x: 45, y: 76), control1: CGPoint(x: 50, y: 104), control2: CGPoint(x: 61, y: 88.2))
            p.addArc(center: CGPoint(x: 68, y: 45.75), radius: 38, startAngle: .degrees(127.2), endAngle: .degrees(412.8), clockwise: false)
            p.addCurve(to: CGPoint(x: 114, y: 104), control1: CGPoint(x: 75, y: 88.2), control2: CGPoint(x: 86, y: 104))
            p.addLine(to: CGPoint(x: r.maxX, y: 104))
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
