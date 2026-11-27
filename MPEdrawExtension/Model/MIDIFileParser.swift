//
//  MIDIFileParser.swift
//  MPEdrawExtension
//
//  Minimal Standard MIDI File reader: returns notes with positions in beats.
//

import Foundation

struct ParsedMIDIFile {
    struct Note {
        var pitch: Int
        var velocity: Int
        var start: Double   // beats from the start of the file
        var length: Double
    }
    var notes: [Note]
    /// SMPTE offset meta event, if present (hours, minutes, seconds, frames, subframes).
    var smpteOffset: [Int]?
    var trackName: String?
}

enum MIDIFileError: Error, LocalizedError {
    case notAMIDIFile
    case unsupportedTiming
    case truncated

    var errorDescription: String? {
        switch self {
        case .notAMIDIFile: return "That isn't a MIDI file."
        case .unsupportedTiming: return "This MIDI file uses SMPTE timing, which isn't supported yet."
        case .truncated: return "The MIDI file looks damaged."
        }
    }
}

enum MIDIFileParser {
    static func parse(_ data: Data) throws -> ParsedMIDIFile {
        let bytes = [UInt8](data)
        var pos = 0

        func u32(_ p: Int) -> Int {
            Int(bytes[p]) << 24 | Int(bytes[p + 1]) << 16 | Int(bytes[p + 2]) << 8 | Int(bytes[p + 3])
        }
        func u16(_ p: Int) -> Int { Int(bytes[p]) << 8 | Int(bytes[p + 1]) }

        guard bytes.count >= 14, bytes[0...3] == [0x4D, 0x54, 0x68, 0x64] else { throw MIDIFileError.notAMIDIFile } // "MThd"
        let headerLength = u32(4)
        let trackCount = u16(10)
        let division = u16(12)
        guard division & 0x8000 == 0 else { throw MIDIFileError.unsupportedTiming }
        let ppq = Double(max(1, division))
        pos = 8 + headerLength

        var result = ParsedMIDIFile(notes: [], smpteOffset: nil, trackName: nil)

        for _ in 0..<trackCount {
            guard pos + 8 <= bytes.count else { break }
            let isTrack = bytes[pos...pos + 3] == [0x4D, 0x54, 0x72, 0x6B] // "MTrk"
            let length = u32(pos + 4)
            pos += 8
            let end = min(bytes.count, pos + length)
            if !isTrack { pos = end; continue }

            var tick = 0
            var running: UInt8 = 0
            var open: [Int: [(tick: Int, velocity: Int)]] = [:]   // key = channel*128 + pitch

            func readVarLen() throws -> Int {
                var value = 0
                for _ in 0..<4 {
                    guard pos < end else { throw MIDIFileError.truncated }
                    let b = bytes[pos]; pos += 1
                    value = (value << 7) | Int(b & 0x7F)
                    if b & 0x80 == 0 { return value }
                }
                return value
            }

            while pos < end {
                tick += try readVarLen()
                guard pos < end else { break }
                var status = bytes[pos]
                if status & 0x80 != 0 {
                    pos += 1
                    if status < 0xF0 { running = status }
                } else {
                    status = running   // running status: data byte follows
                }

                switch status {
                case 0xFF: // meta
                    guard pos < end else { throw MIDIFileError.truncated }
                    let type = bytes[pos]; pos += 1
                    let len = try readVarLen()
                    guard pos + len <= end else { throw MIDIFileError.truncated }
                    if type == 0x54, len >= 5 {
                        result.smpteOffset = (0..<5).map { Int(bytes[pos + $0]) }
                    } else if type == 0x03, result.trackName == nil {
                        result.trackName = String(decoding: bytes[pos..<pos + len], as: UTF8.self)
                    }
                    pos += len
                case 0xF0, 0xF7: // sysex
                    let len = try readVarLen()
                    pos += len
                default:
                    let kind = status & 0xF0
                    let channel = Int(status & 0x0F)
                    let dataCount = (kind == 0xC0 || kind == 0xD0) ? 1 : 2
                    guard pos + dataCount <= end else { throw MIDIFileError.truncated }
                    let d1 = Int(bytes[pos])
                    let d2 = dataCount == 2 ? Int(bytes[pos + 1]) : 0
                    pos += dataCount
                    let key = channel * 128 + d1
                    if kind == 0x90 && d2 > 0 {
                        open[key, default: []].append((tick, d2))
                    } else if kind == 0x80 || (kind == 0x90 && d2 == 0) {
                        if var stack = open[key], !stack.isEmpty {
                            let on = stack.removeFirst()
                            open[key] = stack
                            let startBeat = Double(on.tick) / ppq
                            let lengthBeat = Double(tick - on.tick) / ppq
                            if lengthBeat > 0 {
                                result.notes.append(.init(pitch: d1, velocity: on.velocity, start: startBeat, length: lengthBeat))
                            }
                        }
                    }
                }
            }
            pos = end
        }
        result.notes.sort { ($0.start, $0.pitch) < ($1.start, $1.pitch) }
        return result
    }
}
