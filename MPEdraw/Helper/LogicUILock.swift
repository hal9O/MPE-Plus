//
//  LogicUILock.swift
//  MPEdraw (helper)
//
//  One Logic job at a time. Opening a Piano Roll window (clicks, menus) and reading a synth (opens its
//  window, switches views) both drive Logic's interface: run together, they click into each other.
//  Order is first come, first served; the synth check after a window request waits for it.
//

#if os(macOS)
import Foundation

final class LogicUILock {
    static let shared = LogicUILock()
    private(set) var holder: String?

    var isBusy: Bool { holder != nil }
    /// Jobs waiting for the interface. A synth read (background work) stops early when one is waiting:
    /// opening a Piano Roll window comes first.
    private(set) var waiting = 0
    var someoneWaiting: Bool { waiting > 0 }

    /// Waits until Logic's interface is free (up to `timeout` s), then holds it.
    @discardableResult
    func acquire(_ who: String, timeout: Double = 25) async -> Bool {
        let start = Date()
        waiting += 1
        defer { waiting -= 1 }
        while let current = holder {
            if Date().timeIntervalSince(start) > timeout {
                EventLog.log("\(who): waited \(Int(timeout)) s for \(current) — going ahead")
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        holder = who
        return true
    }

    func release() { holder = nil }
}
#endif
