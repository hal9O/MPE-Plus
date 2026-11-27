//
//  Perf.swift
//  MPEdraw (helper)
//
//  Where the helper's time goes: each part adds up its time, logged every 10 s into perf.txt.
//

#if os(macOS)
import Foundation

enum Perf {
    private static var totals: [String: Double] = [:]      // ms since the last report

    @discardableResult
    static func measure<T>(_ part: String, _ work: () -> T) -> T {
        let t0 = CFAbsoluteTimeGetCurrent()
        let result = work()
        totals[part, default: 0] += (CFAbsoluteTimeGetCurrent() - t0) * 1000
        return result
    }

    static func add(_ part: String, ms: Double) { totals[part, default: 0] += ms }

    /// "session 820 ms, mirror 210 ms, …" (biggest first), then starts again.
    static func report() -> String {
        let line = totals.sorted { $0.value > $1.value }.map { "\($0.key) \(Int($0.value)) ms" }.joined(separator: ", ")
        totals = [:]
        return line
    }
}
#endif
