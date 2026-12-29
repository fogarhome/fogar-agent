import FogarWire
import SwiftUI

// Conexión, the gateway while it runs: what fails, who is connected and what it has done.

/// Only while something fails: what it costs, how the retries go, and the button that helps.
struct QueFalla: View {
    let averias: [Textos.Averia]
    @Environment(AgentLink.self) private var link
    @Environment(Conversacion.self) private var conv
    @Environment(Navegacion.self) private var nav
    @Environment(\.ventanaVisible) private var visible
    @State private var orq: Orquestador?

    private struct Clave: Equatable { let openclaw, visible: Bool }

    var body: some View {
        let _ = cuerpo("QueFalla")
        let cae = averias.contains { $0.id == "orchestrator" }
        Grupo(titulo: "Qué falla") {
            ForEach(averias) { a in
                if a.id != averias.first?.id { Separador() }
                let openclaw = a.id == "orchestrator"
                FilaAjuste(titulo: a.titulo, detalle: "\(a.efecto) \(Textos.reintentos(openclaw ? orq?.openclaw.valor?.reconnect_attempts : nil))",
                           fallo: a.error, fuerte: true) {
                    if openclaw, link.puede("settings") {
                        // Without asking first: there is no connection left to cut.
                        Button("Reconectar OpenClaw") { Task { await orq?.reconectar() } }
                            .buttonStyle(Pildora(variante: .principal, pequena: true, ocupado: orq?.tarea == .reconectar)).disabled(orq?.tarea != nil)
                            .fixedSize()
                    }
                }
                if openclaw {
                    if let f = orq?.falloConexion { FraseFallo(texto: f).modifier(EnFila()) } else if let t = orq?.avisoConexion { Text(t).meta().modifier(EnFila()) }
                    if link.puede("settings"), ["pending", "identity_required"].contains(conv.link.casa?.services?.acceso?.pairing) {
                        Separador()
                        FilaAjuste(titulo: "OpenClaw espera que apruebes este gateway") {
                            Button("Ver cómo") { nav.abrirAjustes(.orquestador) }.buttonStyle(Pildora(pequena: true))
                        }
                    }
                }
            }
        }
        // The retries are not in the live state: read apart, and only while it is down and in sight.
        .task(id: Clave(openclaw: cae, visible: visible)) {
            let o = orq ?? Orquestador(link.pasarela)
            orq = o
            while cae, visible, !Task.isCancelled {
                await o.leerOpenClaw()
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .onChange(of: orq?.falloConexion ?? orq?.avisoConexion) { _, t in if let t { AccessibilityNotification.Announcement(t).post() } }
    }
}

/// Every device with a session, standing on one line and lit while Fogar works for it; below, the
/// same with its numbers. Any of them opens its session.
struct ConectadosAhora: View {
    let rechazo: WireActionRefusal?
    /// What each device is: the state does not tell.
    let aparatos: [String: AparatoHogar]?
    let verTodas: () -> Void
    @Environment(Conversacion.self) private var conv
    /// The session open.
    @State private var abierta: String?

    private static let enLinea = 5

    var body: some View {
        let _ = cuerpo("ConectadosAhora")
        let casa = conv.link.casa
        let sesiones = casa?.sessions ?? []
        VStack(alignment: .leading, spacing: 8) {
            Cabecera(titulo: "Conectados ahora", cuenta: casa?.sesionesActivas.map { "\($0)" })
            if let aviso = rechazo.map(Textos.rechazoCasa) ?? conv.link.casaError.map(Textos.falloCasa) {
                // The last read (if any) stays below it.
                FraseFallo(texto: aviso).padding(.horizontal, 16)
            }
            if !sesiones.isEmpty {
                linea(sesiones)
                Grupo(pie: "Se actualiza cada pocos segundos.") {
                    titulos
                    ForEach(sesiones) { s in
                        Separador()
                        FilaSesion(sesion: s, abierta: abierta == s.id) { alternar(s) }
                    }
                }
            } else if casa != nil {
                Grupo {
                    Text(Textos.sinConectados(casa?.sesionesActivas))
                        .font(Tipo.cuerpo).foregroundStyle(Color.huesoSuave).fixedSize(horizontal: false, vertical: true).modifier(EnFila())
                }
            } else if rechazo == nil, conv.link.casaError == nil {
                Grupo { Text("Mirando quién está conectado…").meta().modifier(EnFila()) }
            }
            Button("Ver todas las sesiones", action: verTodas).buttonStyle(Pildora(pequena: true)).padding(.top, 4)
        }
    }

    private func alternar(_ s: EstadoSistema.Sesion) { abierta = abierta == s.id ? nil : s.id }

    private func linea(_ sesiones: [EstadoSistema.Sesion]) -> some View {
        Renglon {
            ForEach(sesiones.prefix(Self.enLinea)) { s in
                CeldaConectado(sesion: s, tipo: s.client_id.flatMap { aparatos?[$0]?.client_type }, elegida: abierta == s.id) { alternar(s) }
            }
            if sesiones.count > Self.enLinea {
                Text("y \(sesiones.count - Self.enLinea) más").font(Tipo.texto(13, peso: 550)).foregroundStyle(Color.huesoSuave)
                    .fixedSize().padding(.horizontal, 14).frame(maxHeight: .infinity)
            }
        }
        // The rows below say the same, in words and in order.
        .accessibilityHidden(true)
    }

    private var titulos: some View {
        ColumnasSesion {
            Text("Dispositivo")
        } ahora: { Text("Ahora") } turnos: { Text("Turnos") } ultimo: { Text("Último turno") } conectado: { Text("Conectado") }
            .font(Tipo.texto(12, peso: 550)).foregroundStyle(Color.huesoSuave)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .accessibilityHidden(true)
    }
}

private struct CeldaConectado: View {
    let sesion: EstadoSistema.Sesion
    let tipo: String?
    let elegida: Bool
    let abrir: () -> Void
    @State private var hover = false

    var body: some View {
        let _ = cuerpo("CeldaConectado")
        let tinta: Color = sesion.trabaja ? .llama : .hueso
        Button(action: abrir) {
            VStack(spacing: 6) {
                DibujoDispositivo(tipo: tipo ?? "otro")
                    .stroke(tinta, style: StrokeStyle(lineWidth: sesion.trabaja ? 2.8 : 2, lineCap: .round, lineJoin: .round))
                    .frame(height: 60).clipped()
                Text(verbatim: sesion.nombre).font(Tipo.texto(13, peso: 600)).foregroundStyle(Color.hueso).lineLimit(2).truncationMode(.middle)
                    .multilineTextAlignment(.center).padding(.horizontal, 5)
                Spacer(minLength: 0)
                Text(Textos.ahora(sesion)).font(Tipo.texto(12)).foregroundStyle(sesion.trabaja ? Color.hueso : .huesoSuave).lineLimit(1)
            }
            .padding(.top, 14).padding(.bottom, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(elegida ? Color.veloAlto : hover ? .velo : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(sesion.nombre)
    }
}

/// The table's columns, the same in its titles and in every row.
private struct ColumnasSesion<A: View, B: View, C: View, D: View, E: View>: View {
    @ViewBuilder let aparato: A
    @ViewBuilder let ahora: B
    @ViewBuilder let turnos: C
    @ViewBuilder let ultimo: D
    @ViewBuilder let conectado: E

    var body: some View {
        let _ = cuerpo("ColumnasSesion")
        HStack(spacing: 10) {
            aparato.frame(maxWidth: .infinity, alignment: .leading)
            ahora.frame(width: 122, alignment: .leading)
            turnos.frame(width: 46, alignment: .trailing)
            ultimo.frame(width: 78, alignment: .trailing)
            conectado.frame(width: 80, alignment: .trailing)
            Color.clear.frame(width: 12, height: 1)
        }
        .lineLimit(1)
    }
}

private struct FilaSesion: View {
    let sesion: EstadoSistema.Sesion
    let abierta: Bool
    let abrir: () -> Void
    @State private var hover = false

    @ViewBuilder private var detalle: some View {
        if let id = sesion.session_id {
            TurnosSesion(id: id, viva: true, tiempos: sesion.last_latencies)
        } else { TiemposTurno(tiempos: sesion.last_latencies) }
    }

    var body: some View {
        let _ = cuerpo("FilaSesion")
        VStack(alignment: .leading, spacing: 0) {
            Button(action: abrir) {
                ColumnasSesion {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: sesion.nombre).font(Tipo.texto(15, peso: 550)).foregroundStyle(Color.hueso).truncationMode(.middle)
                        if let m = Textos.modos(sesion) { Text(m).meta() }
                    }
                } ahora: {
                    HStack(spacing: 7) {
                        if sesion.trabaja { Circle().fill(Color.llama).frame(width: 8, height: 8) }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(Textos.ahora(sesion)).foregroundStyle(sesion.trabaja ? Color.hueso : .huesoSuave)
                            if let t = Textos.lleva(sesion) { Text(t).meta() }
                        }
                    }
                } turnos: { Text(sesion.turn_count.map { "\($0)" } ?? "—") } ultimo: { Text(Textos.medido(sesion.last_latencies?.turn_e2e_ms)) } conectado: {
                    Text(sesion.age_s.map(Textos.tiempo) ?? "—").foregroundStyle(Color.huesoSuave)
                }
                .font(Tipo.texto(14)).monospacedDigit().foregroundStyle(Color.hueso)
                .overlay(alignment: .trailing) {
                    FlechaFila(abierta: abierta)
                }
                .padding(.horizontal, 16).padding(.vertical, 9).frame(minHeight: 50)
                .background(hover ? Color.velo : .clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hover = $0 }
            .help(sesion.nombre)
            .accessibilityLabel(Textos.sesionHablada(sesion))
            .accessibilityValue(abierta ? "Desplegado" : "Plegado")
            if abierta { detalle.padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 16) }
        }
    }
}

/// The last turn, as bars on one scale.
struct TiemposTurno: View {
    let tiempos: EstadoSistema.Sesion.Tiempos?

    var body: some View {
        let _ = cuerpo("TiemposTurno")
        let tramos = Textos.tramos(tiempos)
        let largo = max(tramos.map(\.ms).max() ?? 1, 1)
        VStack(alignment: .leading, spacing: 10) {
            Text("Último turno").font(Tipo.texto(13, peso: 600)).foregroundStyle(Color.hueso)
            if tramos.isEmpty { Text("Todavía no hay tiempos: salen cuando Fogar contesta.").meta() }
            ForEach(tramos) { t in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(t.id).font(Tipo.texto(14)).foregroundStyle(Color.hueso)
                        Text(t.desde).font(Tipo.texto(12)).foregroundStyle(Color.huesoSuave)
                    }
                    .frame(width: 236, alignment: .leading)
                    GeometryReader { g in
                        Capsule().fill(Color.hueso).frame(width: max(4, g.size.width * t.ms / largo), height: 6).frame(maxHeight: .infinity)
                    }
                    .frame(height: 20).accessibilityHidden(true)
                    Text(Textos.medido(t.ms)).font(Tipo.texto(14)).monospacedDigit().foregroundStyle(Color.hueso).frame(width: 60, alignment: .trailing)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The gateway's four totals; they go back to zero when it restarts.
struct DesdeQueSeEncendio: View {
    @Environment(Conversacion.self) private var conv

    var body: some View {
        let _ = cuerpo("DesdeQueSeEncendio")
        let casa = conv.link.casa
        let cifras = Textos.cifras(casa?.totals)
        if !cifras.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Cabecera(titulo: "Desde que se encendió", cuenta: casa?.gateway?.uptime_s.map { "hace \(Textos.tiempo($0))" })
                Renglon {
                    ForEach(cifras) { c in
                        if c.id != cifras.first?.id { EntreCeldas() }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.valor.formatted(.number.locale(Locale(identifier: "es_ES")))).font(Tipo.texto(26, peso: 350)).foregroundStyle(Color.hueso)
                            Text(c.id).font(Tipo.texto(14, peso: 550)).foregroundStyle(Color.hueso)
                            if let d = c.detalle { Text(d).meta().padding(.top, 2) }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 14).padding(.vertical, 12)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }
}

/// A group's title with what it counts at its right.
struct Cabecera: View {
    let titulo: String
    let cuenta: String?

    var body: some View {
        let _ = cuerpo("Cabecera")
        HStack(alignment: .firstTextBaseline) {
            Text(titulo).font(Tipo.texto(14, peso: 600)).foregroundStyle(Color.hueso).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            if let cuenta { Text(cuenta).font(Tipo.texto(14)).monospacedDigit().foregroundStyle(Color.huesoSuave) }
        }
        .padding(.horizontal, 16)
    }
}
