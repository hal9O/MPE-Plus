//
//  EventLog.swift
//  MPEdrawExtension (same file as in the helper)
//
//  One shared, human-readable event log for the helper AND the plugin(s):
//  /private/tmp/MPEdrawDrops/events.log  (so what happens during a test can be read live)
//

import Foundation

enum EventLog {
    static let file = URL(fileURLWithPath: "/private/tmp/MPEdrawDrops/events.log")
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static func log(_ message: String, source: String = "helper") {
        let line = "\(formatter.string(from: Date())) [\(source)] \(message)\n"
        if let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int, size > 2_000_000 {
            try? FileManager.default.removeItem(at: file)
        }
        if let h = try? FileHandle(forWritingTo: file) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
        } else {
            try? line.write(to: file, atomically: true, encoding: .utf8)
        }
    }
}
