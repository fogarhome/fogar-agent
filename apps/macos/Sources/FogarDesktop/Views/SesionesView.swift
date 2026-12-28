import FogarWire
import SwiftUI

/// The sessions the gateway remembers, by how they ended; each opens its turns where it is.
struct PaginaSesiones: View {
    /// The home's devices by id, for their names; `nil` when the account may not see them.
    let aparatos: [String: AparatoHogar]?
    let volver: () -> Void
    @Environment(AgentLink.self) private var link
    @Environment(Conversacion.self) private var conv
    @Environment(\.ventanaVisible) private var visible
    @State private var modelo: Sesiones?
    @State private var elegido: FiltroSesiones?
    @State private var abierta: String?

    var body: some View {
        Pagina(titulo: "Sesiones", volver: ("Conexión", volver)) {
            if let modelo, let todas = modelo.lista {
                let filtro = elegido ?? (modelo.cuantas(.active) > 0 ? .active : .todas)
                let filas = todas.filter(filtro.deja)
                VStack(alignment: .leading, spacing: 4) {
                    Text(Textos.resumenSesiones(abiertas: modelo.cuantas(.active), conError: modelo.cuantas(.error), total: todas.count)).font(Tipo.cuerpo).foregroundStyle(Color.hueso)
                    Text("Las 100 últimas. Se borran al reiniciar el gateway.").meta()
                }
                if let f = modelo.fallo { FraseFallo(texto: "\(f) Esto es lo último que se leyó.") }
                filtros(modelo, filtro)
                Grupo {
                    if filas.isEmpty { Text("No hay sesiones aquí.").font(Tipo.cuerpo).foregroundStyle(Color.huesoSuave).modifier(EnFila()) } else {
                        ColumnasGuardada { Text("Dispositivo") } empezo: { Text("Empezó") } turnos: { Text("Turnos") } ultimo: { Text("Último turno") }
                            .font(Tipo.texto(12, peso: 550)).foregroundStyle(Color.huesoSuave)
                            .padding(.horizontal, 16).padding(.vertical, 8).accessibilityHidden(true)
                        LazyVStack(spacing: 0) {
                            ForEach(filas) { s in
                                Separador()
                                FilaGuardada(sesion: s, nombre: nombre(s), conEstado: filtro == .todas, abierta: abierta == s.id) { abierta = abierta == s.id ? nil : s.id }
                            }
                        }
                    }
                }
            } else if let modelo, let f = modelo.fallo {
                Grupo { Reintento(texto: "No se han podido leer las sesiones. \(f)") { await modelo.leer() }.modifier(EnFila()) }
            } else {
                Grupo { Text("Leyendo las sesiones…").meta().modifier(EnFila()) }
            }
        }
        .task(id: visible) {
            let m = modelo ?? Sesiones(link.pasarela)
            modelo = m
            if visible { await m.seguir() }
        }
    }

    private func nombre(_ s: SesionGuardada) -> String {
        guard let id = s.client_id else { return "Sin nombre" }
        return aparatos?[id]?.name ?? conv.link.casa?.sessions?.first { $0.client_id == id }?.nombre ?? (aparatos == nil ? "Sin nombre" : "Dispositivo borrado")
    }

    private func filtros(_ m: Sesiones, _ filtro: FiltroSesiones) -> some View {
        HStack(spacing: 6) {
            ForEach(FiltroSesiones.allCases) { f in
                Button { elegido = f } label: {
                    HStack(spacing: 6) {
                        Text(f.nombre)
                        Text("\(m.cuantas(f))").monospacedDigit().opacity(0.75)
                    }
                    .font(Tipo.texto(13, peso: 550)).foregroundStyle(f == filtro ? Color.sobreAccion : .hueso)
                    .padding(.horizontal, 12).frame(height: 30)
                    .background(Capsule().fill(f == filtro ? Color.accion : .velo))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(f == .revoked ? "Clave o agente retirado" : f.nombre)
                .accessibilityLabel("\(f == .revoked ? "Clave o agente retirado" : f.nombre), \(m.cuantas(f))")
                .accessibilityAddTraits(f == filtro ? .isSelected : [])
            }
        }
        .fixedSize()
    }
}

private struct ColumnasGuardada<A: View, B: View, C: View, D: View>: View {
    @ViewBuilder let aparato: A
    @ViewBuilder let empezo: B
    @ViewBuilder let turnos: C
    @ViewBuilder let ultimo: D

    var body: some View {
        HStack(spacing: 10) {
            aparato.frame(maxWidth: .infinity, alignment: .leading)
            empezo.frame(width: 104, alignment: .leading)
            turnos.frame(width: 46, alignment: .trailing)
            ultimo.frame(width: 78, alignment: .trailing)
            Color.clear.frame(width: 12, height: 1)
        }
        .lineLimit(1)
    }
}

private struct FilaGuardada: View {
    let sesion: SesionGuardada
    let nombre: String
    let conEstado: Bool
    let abierta: Bool
    let abrir: () -> Void
    @State private var hover = false

    var body: some View {
        let modos = Textos.modos(entra: sesion.input_mode, sale: sesion.output_mode)
        let bajo = [conEstado ? Textos.estadoSesion(sesion.status) : nil, modos].compactMap { $0 }.joined(separator: " · ")
        VStack(alignment: .leading, spacing: 0) {
            Button(action: abrir) {
                ColumnasGuardada {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(verbatim: nombre).font(Tipo.texto(15, peso: 550)).foregroundStyle(Color.hueso).truncationMode(.middle)
                            if sesion.status == "error" { EstadoIcono(tono: .bad, tam: 11) }
                        }
                        if !bajo.isEmpty { Text(bajo).meta() }
                    }
                } empezo: { Text(Textos.empezo(sesion.started_at)).foregroundStyle(Color.huesoSuave) } turnos: {
                    Text(sesion.turn_count.map { "\($0)" } ?? "—")
                } ultimo: { Text(Textos.medido(sesion.last_latencies?.turn_e2e_ms)) }
                    .font(Tipo.texto(14)).monospacedDigit().foregroundStyle(Color.hueso)
                    .overlay(alignment: .trailing) { FlechaFila(abierta: abierta) }
                    .padding(.horizontal, 16).padding(.vertical, 9).frame(minHeight: 50)
                    .background(hover ? Color.velo : .clear)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hover = $0 }
            .help(nombre)
            .accessibilityLabel([nombre, Textos.estadoSesion(sesion.status), modos?.replacingOccurrences(of: "→", with: "a"), "empezó el \(Textos.empezo(sesion.started_at))",
                                 sesion.turn_count.map { $0 == 1 ? "1 turno" : "\($0) turnos" }].compactMap { $0 }.joined(separator: ", "))
            .accessibilityValue(abierta ? "Desplegado" : "Plegado")
            if abierta { TurnosSesion(id: sesion.id, version: sesion.turn_count ?? 0, tiempos: sesion.last_latencies).padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 16) }
        }
    }
}

struct FlechaFila: View {
    let abierta: Bool
    var body: some View {
        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.huesoSuave).rotationEffect(.degrees(abierta ? 90 : 0))
    }
}

/// A session's turns, one at a time, each with its stages. Until they come, or if they do not, the
/// three times the list already has.
struct TurnosSesion: View {
    let id: String
    /// Changes when there is something new to read.
    let version: Int
    let tiempos: EstadoSistema.Sesion.Tiempos?
    @Environment(AgentLink.self) private var link
    @State private var detalle: DetalleSesion?
    @State private var fallo: String?
    /// The turn being looked at; `nil`, the last one, whichever it is.
    @State private var turno: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let detalle, let i = detalle.turnos.firstIndex(where: { $0.id == turno }) ?? detalle.turnos.indices.last {
                EtapasTurno(turno: detalle.turnos[i], numero: i + 1, de: detalle.turnos.count, media: Textos.mediaSesion(detalle.summary)) { paso in
                    let j = i + paso
                    guard detalle.turnos.indices.contains(j) else { return }
                    turno = j == detalle.turnos.indices.last ? nil : detalle.turnos[j].id
                }
            } else if detalle != nil {
                Text("Esta sesión aún no tiene turnos.").meta()
            } else {
                TiemposTurno(tiempos: tiempos)
                if let fallo { Text(fallo).meta() }
            }
        }
        .task(id: version) {
            do throws(FalloPasarela) {
                let d = try await link.pasarela.leer(DetalleSesion.self, .session, id: id)
                if d != detalle { detalle = d }
                fallo = nil
            } catch {
                guard !Task.isCancelled else { return }
                fallo = if case .rechazado(404, _) = error { "Esa sesión ya no está en la memoria del gateway." } else { "No se han podido leer sus turnos. \(error.texto)" }
            }
        }
    }
}

struct EtapasTurno: View {
    let turno: TurnoSesion
    let numero, de: Int
    let media: String?
    let mover: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("Turno \(numero) de \(de)").font(Tipo.texto(13, peso: 600)).monospacedDigit().foregroundStyle(Color.hueso)
                Spacer(minLength: 8)
                paso("Turno anterior", "chevron.left", -1).disabled(numero <= 1)
                paso("Turno siguiente", "chevron.right", 1).disabled(numero >= de)
            }
            ForEach(Array(turno.etapas.enumerated()), id: \.offset) { _, e in
                HStack(spacing: 12) {
                    Text(Textos.etapa(e.stage)).font(Tipo.texto(14, peso: e.clave ? 600 : 400)).foregroundStyle(e.clave ? Color.hueso : .huesoSuave).frame(width: 156, alignment: .leading)
                    GeometryReader { g in
                        let total = max(turno.total, 1)
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.veta)
                            Capsule().fill(e.clave ? Color.hueso : .huesoSuave)
                                .frame(width: max(4, g.size.width * (e.hasta - e.desde) / total))
                                .offset(x: min(g.size.width - 4, g.size.width * e.desde / total))
                        }
                    }
                    .frame(height: 8).accessibilityHidden(true)
                    Text(Textos.medido(e.hasta)).font(Tipo.texto(14, peso: e.clave ? 600 : 400)).monospacedDigit().foregroundStyle(e.clave ? Color.hueso : .huesoSuave).frame(width: 60, alignment: .trailing)
                }
                .accessibilityElement(children: .combine)
            }
            Text("Cada barra va desde que acaba el paso anterior; la cifra es el tiempo desde el principio del turno." + (media.map { "\n\($0)" } ?? "")).meta()
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func paso(_ nombre: String, _ icono: String, _ n: Int) -> some View {
        Button { mover(n) } label: { Label(nombre, systemImage: icono) }.buttonStyle(BotonIcono()).help(nombre)
    }
}
