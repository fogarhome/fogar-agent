import Foundation

/// How a room's cards share the width, as the prototype does: lights on 60 columns with rows of 150,
/// the rest in rows whose cards weigh what their drawing needs. No holes and no lonely card if it can
/// be helped, so the line goes from edge to edge.
nonisolated enum Reparto {
    struct Hueco: Equatable { let x: Int, ancho: Int, fila: Int, filas: Int }

    private static func filas(_ n: Int, _ m: Int) -> [Int] {
        let f = (n + m - 1) / m
        return (0..<f).flatMap { (i: Int) -> [Int] in
            let q = (n + i) / f
            return Array(repeating: 60 / q, count: q)
        }
    }
    private static let bloque: [Int: [Int]] = [3: [30, 30, 30], 4: [30, 30, 15, 15], 5: [24, 18, 18, 18, 18], 6: [24, 24, 12, 12, 12, 12],
                                               7: [24, 12, 12, 12, 12, 12, 12]]

    /// `grande`: the first light takes two rows.
    static func luces(_ n: Int, grande: Bool, estrecho: Bool) -> [Hueco] {
        let grande = grande && n >= 3
        let anchos: [Int]
        if !grande {
            anchos = filas(n, estrecho ? 3 : 5)
        } else if estrecho {
            let k = 3 + n % 3
            let cabeza: [Int] = k == 3 ? [40, 20, 20] : bloque[k] ?? []
            anchos = cabeza + filas(n - k, 3)
        } else {
            // The rows under the block never hold fewer than three.
            func cabe(_ k: Int) -> Bool {
                let q = n - k
                return q == 0 || (q > 0 && q / ((q + 4) / 5) > 2)
            }
            let k = [7, 6, 5, 4, 3].first(where: cabe) ?? 3
            anchos = (bloque[k] ?? []) + filas(n - k, 5)
        }
        var salida: [Hueco] = [], x = 0, y = 0
        for (i, a) in anchos.enumerated() {
            let alto = grande && i == 0 ? 2 : 1
            // The second row starts where the big one ends.
            if x + a > 60 { y += 1; x = grande && y == 1 ? anchos[0] : 0 }
            salida.append(Hueco(x: x, ancho: a, fila: y, filas: alto))
            x += a
        }
        return salida
    }

    static func peso(_ d: Dibujo) -> Double {
        switch d {
        case .clima, .cerradura: 1.5
        case .persiana: 1.3
        case .tele: 2.08
        case .robot: 1.22
        case .alarma: 1.55
        case .ventilador: 1.1
        case .caja: 1.4
        case .altavoz, .camara, .nevera: 1
        default: 1.2
        }
    }

    /// The fewest rows, and among those the most even.
    static func aparatos<T>(_ l: [T], tope: Double, peso: (T) -> Double) -> [[T]] {
        let n = l.count
        guard n > 0 else { return [] }
        var mejor: [(filas: Int, coste: Double, fin: Int)] = Array(repeating: (Int.max, 0, n), count: n + 1)
        mejor[n] = (0, 0, n)
        for i in stride(from: n - 1, through: 0, by: -1) {
            var w = 0.0
            for j in i..<n {
                w += peso(l[j])
                if w > tope, j > i { break }
                let r = mejor[j + 1], c = (filas: r.filas + 1, coste: r.coste + w * w, fin: j + 1)
                if (c.filas, c.coste) < (mejor[i].filas, mejor[i].coste) { mejor[i] = c }
            }
        }
        var salida: [[T]] = [], i = 0
        while i < n { salida.append(Array(l[i..<mejor[i].fin])); i = mejor[i].fin }
        return salida
    }

    /// The row's widths in whole pixels, so one card's line ends exactly where the next one's starts.
    static func bordes(_ pesos: [Double], ancho: Double, escala: Double) -> [Double] {
        let suma = pesos.reduce(0, +)
        var acumulado = 0.0
        return [0] + pesos.map { p in
            acumulado += p
            return (acumulado / suma * ancho * escala).rounded() / escala
        }
    }
}
