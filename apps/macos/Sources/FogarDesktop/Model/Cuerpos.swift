import Foundation

/// Counts a view's `body` runs, by view. Debug builds only: in release it is an empty call the
/// compiler drops (CI checks it). The tests read `CuentaCuerpos`; the debug app started with
/// `FOGAR_CUERPOS=1` prints every 10 s what ran, on stderr.
@inline(__always) func cuerpo(_ vista: StaticString) {
    #if DEBUG
    CuentaCuerpos.anotar("\(vista)")
    #endif
}

#if DEBUG
enum CuentaCuerpos {
    private(set) static var n: [String: Int] = [:]
    private static var escribe: Task<Void, Never>?

    static func vaciar() { n = [:] }

    fileprivate static func anotar(_ vista: String) {
        n[vista, default: 0] += 1
        guard escribe == nil, ProcessInfo.processInfo.environment["FOGAR_CUERPOS"] == "1" else { return }
        escribe = Task {
            var antes: [String: Int] = [:]
            while (try? await Task.sleep(for: .seconds(10))) != nil {
                for (v, total) in n.sorted(by: { $0.key < $1.key }) where total != antes[v, default: 0] {
                    FileHandle.standardError.write(Data("CUERPOS view=\(v) n=\(total - antes[v, default: 0])\n".utf8))
                }
                antes = n
                FileHandle.standardError.write(Data("CUERPOS --\n".utf8))
            }
        }
    }
}
#endif
