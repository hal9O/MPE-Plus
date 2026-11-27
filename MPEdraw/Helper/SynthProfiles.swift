//
//  SynthProfiles.swift
//  MPEdraw (helper)
//
//  Hardware synths, the way MPE+ knows them: a profile per synth says how to read its current sound
//  (SysEx edit-buffer dump), whether it reports knob moves, and how to set its pitch-bend range.
//  Built in: Sequential Prophet-5 / Prophet-10 (rev4). Any other synth: "Learn synth" in MPE+ Audio.
//
//  - Its sound: the helper asks for the edit buffer when Logic stops, after knob moves and every few seconds; a
//    different dump = a different sound = the notes recorded with the old one are recorded again.
//  - Its bend range: set as wide as it goes while MPE+ uses the synth, and set back to what it was when the last
//    MPE plug-in on it closes (also after a crash: bend-restore.json is replayed when the helper starts). The
//    Prophet's wheel range is a control parameter, never saved in its programs.
//
//  Learned profiles and pending restores: ~/Library/Application Support/MPE Draw/
//

#if os(macOS)
import CoreMIDI
import CryptoKit
import Foundation

nonisolated struct SynthProfile: Codable, Equatable {
    struct BendControl: Codable, Equatable {
        var kind: String            // "nrpn", "cc", "rpn0"
        var number: Int
        var minValue: Int
        var maxValue: Int
        var semisAtMin: Double?     // measured by ear once (calibration)
        var semisAtMax: Double?
    }
    var name: String
    var builtIn: Bool
    var portMatch: [String]                 // MIDI port names it applies to (contains, any case)
    var editBufferRequests: [[UInt8]]       // SysEx requests for the current sound (the first that answers is kept)
    var workingRequest: Int?
    var dumpReply: [UInt8]?                 // first bytes of the reply
    var bendControls: [BendControl]         // ways to set the bend range (the first that works is kept)
    var workingBend: Int?
    var transmitsParams: Bool?              // knob moves come out of its MIDI out
    var learnedAt: Double?
    /// Real bend / measured bend, found from its own recordings (a measurement can be off; the recordings can't)
    var bendScale: Double? = nil

    var readsSound: Bool { !editBufferRequests.isEmpty && workingRequest != nil }
    var setsBend: Bool { workingBend != nil }

    /// Sequential Prophet-5 / Prophet-10 rev4 (Sequential's MIDI implementation: edit buffer request F0 01 31 06 F7,
    /// wheel range NRPN 86 / CC 70, 0-11, a control parameter not saved in programs).
    static let prophet = SynthProfile(
        name: "Sequential Prophet-5/10", builtIn: true,
        portMatch: ["prophet 5", "prophet-5", "prophet 10", "prophet-10", "prophet5", "prophet10"],
        editBufferRequests: [[0xF0, 0x01, 0x31, 0x06, 0xF7], [0xF0, 0x01, 0x32, 0x06, 0xF7]],
        workingRequest: nil, dumpReply: [0xF0, 0x01],
        bendControls: [BendControl(kind: "nrpn", number: 86, minValue: 0, maxValue: 11),
                       BendControl(kind: "cc", number: 70, minValue: 0, maxValue: 11)],
        workingBend: nil, transmitsParams: nil, learnedAt: nil)

    /// A synth MPE+ doesn't know: what Learn tries (standard bend-range message: RPN 0).
    static func generic(name: String, port: String) -> SynthProfile {
        SynthProfile(name: name, builtIn: false, portMatch: [port.lowercased()], editBufferRequests: [], workingRequest: nil,
                     dumpReply: nil, bendControls: [BendControl(kind: "rpn0", number: 0, minValue: 0, maxValue: 24)],
                     workingBend: nil, transmitsParams: nil, learnedAt: nil)
    }

    func matches(_ port: String) -> Bool {
        let p = port.lowercased()
        return portMatch.contains { p.contains($0) }
    }

    /// The MIDI messages that set `control` to `value` on `channel` (0-based).
    static func messages(_ c: BendControl, value: Int, channel: UInt8) -> [[UInt8]] {
        let s = 0xB0 | channel
        let v = max(c.minValue, min(c.maxValue, value))
        switch c.kind {
        case "nrpn":
            return [[s, 99, UInt8((c.number >> 7) & 0x7F)], [s, 98, UInt8(c.number & 0x7F)],
                    [s, 6, UInt8((v >> 7) & 0x7F)], [s, 38, UInt8(v & 0x7F)], [s, 99, 127], [s, 98, 127], [s, 101, 127], [s, 100, 127]]
        case "cc":
            return [[s, UInt8(c.number & 0x7F), UInt8(v & 0x7F)]]
        default:    // rpn0: semitones in the data MSB, cents 0
            return [[s, 101, 0], [s, 100, 0], [s, 6, UInt8(v & 0x7F)], [s, 38, 0], [s, 101, 127], [s, 100, 127], [s, 99, 127], [s, 98, 127]]
        }
    }
}

nonisolated final class SynthProfiles: @unchecked Sendable {
    static let shared = SynthProfiles()

    private let dir: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MPE Draw", isDirectory: true)
    private var profilesFile: URL { dir.appendingPathComponent("synth-profiles.json") }
    private var restoreFile: URL { dir.appendingPathComponent("bend-restore.json") }

    private let lock = NSLock()
    private var learned: [String: SynthProfile] = [:]        // by MIDI port name
    private var client = MIDIClientRef()
    private var outPort = MIDIPortRef()
    private var inPort = MIDIPortRef()
    private var connected: Set<MIDIEndpointRef> = []

    // Incoming (MIDI thread, under lock)
    private var sysex: [MIDIEndpointRef: [UInt8]] = [:]
    private var replies: [(port: String, bytes: [UInt8], at: Date)] = []
    private var activity: [String: Date] = [:]               // port -> last knob move / program change seen

    private init() {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let d = try? Data(contentsOf: profilesFile), let p = try? JSONDecoder().decode([String: SynthProfile].self, from: d) { learned = p }
        MIDIClientCreateWithBlock("MPE Draw synth profiles" as CFString, &client, nil)
        MIDIOutputPortCreate(client, "MPE Draw profiles out" as CFString, &outPort)
        MIDIInputPortCreateWithBlock(client, "MPE Draw profiles in" as CFString, &inPort) { [weak self] list, refCon in
            // The connection's refCon is the source endpoint (see listen)
            let src = MIDIEndpointRef(UInt32(truncatingIfNeeded: Int(bitPattern: refCon)))
            self?.received(list, source: src)
        }
    }

    // MARK: Profiles

    /// The profile for the synth on `port`: learned (or calibrated) first, then built in. nil: unknown synth.
    func profile(forPort port: String) -> SynthProfile? {
        lock.lock(); defer { lock.unlock() }
        if let p = learned[port] { return p }
        return [SynthProfile.prophet].first { $0.matches(port) }
    }

    func save(_ profile: SynthProfile, port: String) {
        lock.lock()
        learned[port] = profile
        let all = learned
        lock.unlock()
        if let d = try? JSONEncoder().encode(all) { try? d.write(to: profilesFile, options: .atomic) }
    }

    // MARK: MIDI out / in

    private func destination(_ port: String) -> MIDIEndpointRef? {
        for i in 0..<MIDIGetNumberOfDestinations() {
            let d = MIDIGetDestination(i)
            let n = HardwarePlayer.name(of: d)
            if n.caseInsensitiveCompare(port) == .orderedSame || n.localizedCaseInsensitiveContains(port) || port.localizedCaseInsensitiveContains(n) { return d }
        }
        return nil
    }

    /// Listens to the synth's MIDI out (same name as its MIDI in).
    private func listen(_ port: String) {
        for i in 0..<MIDIGetNumberOfSources() {
            let s = MIDIGetSource(i)
            let n = HardwarePlayer.name(of: s)
            guard n.caseInsensitiveCompare(port) == .orderedSame || n.localizedCaseInsensitiveContains(port) || port.localizedCaseInsensitiveContains(n) else { continue }
            lock.lock()
            let new = !connected.contains(s)
            if new { connected.insert(s) }
            lock.unlock()
            if new { MIDIPortConnectSource(inPort, s, UnsafeMutableRawPointer(bitPattern: Int(s))) }
        }
    }

    func send(_ messages: [[UInt8]], to port: String) {
        guard let d = destination(port) else { return }
        for bytes in messages {
            var list = MIDIPacketList()
            let packet = MIDIPacketListInit(&list)
            _ = MIDIPacketListAdd(&list, MemoryLayout<MIDIPacketList>.size, packet, 0, bytes.count, bytes)
            MIDISend(outPort, d, &list)
        }
    }

    /// A long SysEx message (a whole sound) in one packet: MIDIPacketList's own buffer only holds 256 bytes.
    func sendSysex(_ bytes: [UInt8], to port: String) {
        guard let d = destination(port), !bytes.isEmpty else { return }
        let size = bytes.count + 1024
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { raw.deallocate() }
        let list = raw.bindMemory(to: MIDIPacketList.self, capacity: 1)
        let packet = MIDIPacketListInit(list)
        guard MIDIPacketListAdd(list, size, packet, 0, bytes.count, bytes) != nil else {
            EventLog.log("profiles: couldn't send \(bytes.count) bytes of SysEx to \(port)")
            return
        }
        MIDISend(outPort, d, list)
    }

    // MARK: Sounds: each track's own sound, put back into the synth when that track needs it

    private var soundsDir: URL { dir.appendingPathComponent("sounds", isDirectory: true) }
    private var dumpsByHash: [String: [UInt8]] = [:]          // under lock
    private var ownerByPort: [String: String] = [:]           // port -> track whose sound the synth holds (under lock)

    /// Keeps a sound (its edit buffer dump), in memory and on disk, to send it back later.
    private func keep(_ dump: [UInt8], hash: String) {
        dumpsByHash[hash] = dump
        let file = soundsDir.appendingPathComponent("\(hash).syx")
        if !FileManager.default.fileExists(atPath: file.path) {
            try? FileManager.default.createDirectory(at: soundsDir, withIntermediateDirectories: true)
            try? Data(dump).write(to: file, options: .atomic)
        }
    }

    private func dump(forHash hash: String) -> [UInt8]? {
        if let d = dumpsByHash[hash] { return d }
        guard let data = try? Data(contentsOf: soundsDir.appendingPathComponent("\(hash).syx")) else { return nil }
        dumpsByHash[hash] = [UInt8](data)
        return dumpsByHash[hash]
    }

    /// A kept sound's dump (to save it with the project).
    func dumpBytes(_ hash: String) -> [UInt8]? {
        lock.lock(); defer { lock.unlock() }
        return dump(forHash: hash)
    }

    /// A sound saved with the project (its track's own patch), known again.
    func remember(_ bytes: [UInt8], hash: String) {
        lock.lock(); defer { lock.unlock() }
        if dumpsByHash[hash] == nil { keep(bytes, hash: hash) }
    }

    /// The sound the synth holds now (its identity hash), if read.
    func currentSound(port: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return referenceHash[port]
    }

    /// The track whose sound the synth holds (patch changes belong to it).
    func owner(port: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return ownerByPort[port]
    }

    /// The track whose MPE+ is in use on this synth (nil: none open): it has the synth; other tracks' recordings
    /// wait (their first samples excepted).
    private var activeByPort: [String: String] = [:]
    func active(port: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return activeByPort[port]
    }
    /// True when it changed.
    @discardableResult
    func setActive(port: String, track: String?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard activeByPort[port] != track else { return false }
        activeByPort[port] = track
        return true
    }

    func setOwner(port: String, track: String) {
        lock.lock(); ownerByPort[port] = track; lock.unlock()
    }

    /// Puts a track's own sound back into the synth's edit buffer (several MPE+ tracks on one synth, each with its
    /// own sound). False: that sound was never read (nothing to send). Not a patch change: same identity afterwards.
    @discardableResult
    func loadSound(_ hash: String, port: String, track: String) -> Bool {
        lock.lock()
        if referenceHash[port] == hash { ownerByPort[port] = track; lock.unlock(); return true }
        guard let dump = dump(forHash: hash) else { lock.unlock(); return false }
        referenceDump[port] = dump
        referenceHash[port] = hash
        referenceAt[port] = Date()
        candidate[port] = nil
        rebase[port] = Date().addingTimeInterval(1.5)     // the next reads settle on what the synth made of it
        ownerByPort[port] = track
        lock.unlock()
        sendSysex(dump, to: port)
        EventLog.log("profiles: \(port) <- \(track)'s own sound (\(hash), \(dump.count) bytes)")
        Thread.sleep(forTimeInterval: 0.3)                 // the synth loads it
        return true
    }

    private func received(_ list: UnsafePointer<MIDIPacketList>, source: MIDIEndpointRef) {
        let name = HardwarePlayer.name(of: source)
        let dataOffset = MemoryLayout<MIDIPacket>.offset(of: \MIDIPacket.data) ?? 10
        for packetPointer in list.unsafeSequence() {
            let length = Int(packetPointer.pointee.length)
            let raw = UnsafeRawPointer(packetPointer) + dataOffset
            let bytes = Array(UnsafeBufferPointer(start: raw.assumingMemoryBound(to: UInt8.self), count: length))
            lock.lock()
            var buf = sysex[source] ?? []
            var i = 0
            while i < bytes.count {
                let b = bytes[i]
                if b == 0xF0 { buf = [b] }
                else if !buf.isEmpty {
                    if b >= 0x80 && b != 0xF7 && b < 0xF8 { buf = [] }      // interrupted
                    else if b < 0xF8 { buf.append(b) }
                    if b == 0xF7, !buf.isEmpty { replies.append((name, buf, Date())); buf = [] }
                } else if b >= 0xB0 && b <= 0xCF {
                    activity[name] = Date()                                    // a knob moved / another program
                }
                i += 1
            }
            sysex[source] = buf
            if replies.count > 20 { replies.removeFirst(replies.count - 20) }
            lock.unlock()
        }
    }

    /// Sends `request` and waits (blocking, not on the main thread) for a SysEx reply starting with `prefix`.
    private func ask(_ request: [UInt8], port: String, prefix: [UInt8], timeout: Double) -> [UInt8]? {
        listen(port)
        let since = Date()
        send([request], to: port)
        while Date().timeIntervalSince(since) < timeout {
            Thread.sleep(forTimeInterval: 0.02)
            lock.lock()
            let hit = replies.last { r in
                r.at >= since && (port.localizedCaseInsensitiveContains(r.port) || r.port.localizedCaseInsensitiveContains(port))
            }
            let reply = hit.flatMap { r in r.bytes.starts(with: prefix) && r.bytes.count > prefix.count + 2 ? r.bytes : nil }
            lock.unlock()
            if let reply { return reply }
        }
        return nil
    }

    /// Universal Device Inquiry: the synth's manufacturer and family (nil: it doesn't answer).
    func inquiry(port: String) -> (name: String, reply: [UInt8])? {
        guard let r = ask([0xF0, 0x7E, 0x7F, 0x06, 0x01, 0xF7], port: port, prefix: [0xF0, 0x7E], timeout: 0.8), r.count > 6, r[3] == 0x06, r[4] == 0x02 else { return nil }
        let id = r[5] == 0 && r.count > 8 ? Array(r[5...7]) : [r[5]]
        let makers: [[UInt8]: String] = [[0x01]: "Sequential", [0x41]: "Roland", [0x42]: "Korg", [0x43]: "Yamaha", [0x40]: "Kawai",
                                         [0x47]: "Akai", [0x3E]: "Waldorf", [0x04]: "Moog", [0x00, 0x20, 0x32]: "Behringer",
                                         [0x00, 0x20, 0x29]: "Novation", [0x00, 0x20, 0x6B]: "Arturia", [0x00, 0x21, 0x1D]: "Elektron"]
        return (makers[id] ?? "Unknown maker", r)
    }

    /// The synth's current sound (edit buffer dump), hashed. nil: no answer.
    /// `pending`: the dump differs from the sound but the knob is still being touched (a knob may be brought back).
    /// Decided as soon as the hand is off: 0.6 s after the synth's last knob message (synths that send them), or once
    /// the dump has stopped moving for 1 s (synths that don't). Back near where it was by then: the same sound.
    func soundHash(port: String) -> (hash: String, request: Int, pending: Bool)? {
        guard var p = profile(forPort: port), !p.editBufferRequests.isEmpty else { return nil }
        let all = Array(p.editBufferRequests.indices)
        let order = p.workingRequest.map { w in [w] + all.filter { $0 != w } } ?? all
        for i in order {
            guard let reply = ask(p.editBufferRequests[i], port: port, prefix: p.dumpReply ?? [0xF0], timeout: 1.0) else { continue }
            if p.workingRequest != i { p.workingRequest = i; save(p, port: port) }
            // Every change counts (a switch is a single step: an LFO destination, a waveform…). Only bytes seen
            // jittering on their own (an analog knob nobody touches wobbling by a step or two) are allowed a small
            // wobble, and only while nothing was touched on the synth.
            lock.lock()
            // MPE+ itself just changed a setting (bend range): the next dump is the new reference, same sound
            if let until = rebase[port], Date() > until { rebase[port] = nil }
            if rebase[port] != nil, referenceDump[port] != nil {
                referenceDump[port] = reply
                referenceAt[port] = Date()
                candidate[port] = nil
                let h = referenceHash[port] ?? Self.hash(reply)
                lock.unlock()
                return (h, i, false)
            }
            let reference = referenceDump[port]
            let since = referenceAt[port] ?? .distantPast
            let soundID = referenceHash[port]
            let jitter = noisy[port] ?? []
            // How far each byte has gone from the sound during this change (a knob turned away and back near)
            if let reference, var c = candidate[port], reference.count == reply.count {
                for k in reply.indices where reply[k] != reference[k] { c.peak[k] = max(c.peak[k] ?? 0, abs(Int(reply[k]) - Int(reference[k]))) }
                candidate[port] = c
            }
            let peak = candidate[port]?.peak ?? [:]
            lock.unlock()
            let now = Date()
            let knob = lastActivity(port: port)
            let touched = knob.map { $0 > since } ?? false
            func same(_ a: [UInt8], _ b: [UInt8]) -> Bool {
                guard a.count == b.count else { return false }
                for k in a.indices where a[k] != b[k] {
                    let step = abs(Int(a[k]) - Int(b[k]))
                    if step <= 2, (peak[k] ?? 0) > 2 { continue }                 // a knob brought back near where it was
                    if !touched, jitter.contains(k), step <= 3 { continue }        // a byte that wobbles by itself
                    return false                                                   // anything else: a real change
                }
                return true
            }
            if let reference {
                if same(reference, reply) {
                    lock.lock()
                    if let c = candidate[port] {
                        // Back to where it was with nothing touched: those bytes wobble by themselves
                        let d = Self.difference(reference, c.dump)
                        if !touched, d.largest <= 3 { noisy[port, default: []].formUnion(d.positions) }
                        EventLog.log("profiles: \(port)'s sound came back to where it was -> unchanged"
                                     + (!touched && d.largest <= 3 ? " (bytes \(d.positions.prefix(8).map(String.init).joined(separator: ",")) wobble on their own)" : ""))
                    }
                    candidate[port] = nil
                    lock.unlock()
                    return (soundID ?? Self.hash(reference), i, false)
                }
                lock.lock()
                var c = candidate[port] ?? Candidate(dump: reply, since: now, moved: now, peak: [:])
                if c.peak.isEmpty, reference.count == reply.count {
                    for k in reply.indices where reply[k] != reference[k] { c.peak[k] = abs(Int(reply[k]) - Int(reference[k])) }
                }
                if c.dump != reply { c.dump = reply; c.moved = now }
                candidate[port] = c
                lock.unlock()
                // Decided once the hand is off: 0.6 s after the last knob/button message, the dump still for 0.5 s;
                // nothing reported by the synth: still for 1 s, or 3 s for a tiny change (a wobble shows itself by then)
                let d = Self.difference(reference, reply)
                let touching = knob.map { now.timeIntervalSince($0) < 0.6 } ?? false
                let wait = touched ? 0.5 : (d.largest <= 3 ? 3.0 : 1.0)
                guard !touching, now.timeIntervalSince(c.moved) >= wait else { return (soundID ?? Self.hash(reference), i, true) }
                EventLog.log("profiles: \(port)'s dump differs in \(d.bytes) byte(s) (largest step \(d.largest)\(d.positions.isEmpty ? "" : ", at " + d.positions.prefix(8).map(String.init).joined(separator: ","))) for \(String(format: "%.1f", now.timeIntervalSince(c.since))) s\(touched ? ", touched" : "")")
            }
            lock.lock()
            referenceDump[port] = reply
            referenceAt[port] = Date()
            referenceHash[port] = Self.hash(reply)
            candidate[port] = nil
            keep(reply, hash: Self.hash(reply))
            lock.unlock()
            return (Self.hash(reply), i, false)
        }
        return nil
    }

    private var referenceDump: [String: [UInt8]] = [:]
    private var referenceHash: [String: String] = [:]         // the sound's identity (kept when MPE+ changes a setting)
    private var rebase: [String: Date] = [:]                  // ports MPE+ just sent a setting to -> until when (under lock)
    private var referenceAt: [String: Date] = [:]             // when the reference was read (knob messages after it = touched)
    private var noisy: [String: Set<Int>] = [:]               // dump bytes seen wobbling by themselves (under lock)
    private struct Candidate { var dump: [UInt8]; var since: Date; var moved: Date; var peak: [Int: Int] }
    private var candidate: [String: Candidate] = [:]          // a change not confirmed yet (under lock)

    private static func hash(_ bytes: [UInt8]) -> String {
        SHA256.hash(data: Data(bytes)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    private static func difference(_ a: [UInt8], _ b: [UInt8]) -> (bytes: Int, largest: Int, positions: [Int]) {
        guard a.count == b.count else { return (max(a.count, b.count), 127, []) }
        var n = 0, largest = 0
        var positions: [Int] = []
        for i in a.indices where a[i] != b[i] {
            n += 1
            largest = max(largest, abs(Int(a[i]) - Int(b[i])))
            positions.append(i)
        }
        return (n, largest, positions)
    }

    /// When the synth last reported a knob move or program change.
    func lastActivity(port: String) -> Date? {
        listen(port)
        lock.lock(); defer { lock.unlock() }
        return activity.first { port.localizedCaseInsensitiveContains($0.key) || $0.key.localizedCaseInsensitiveContains(port) }?.value
    }

    // MARK: Bend range: widened while MPE+ uses the synth, set back afterwards

    nonisolated struct Restore: Codable { var port: String; var channel: UInt8; var control: SynthProfile.BendControl; var value: Int }

    private func pendingRestores() -> [String: Restore] {
        guard let d = try? Data(contentsOf: restoreFile) else { return [:] }
        return (try? JSONDecoder().decode([String: Restore].self, from: d)) ?? [:]
    }

    private func writeRestores(_ r: [String: Restore]) {
        if r.isEmpty { try? FileManager.default.removeItem(at: restoreFile); return }
        if let d = try? JSONEncoder().encode(r) { try? d.write(to: restoreFile, options: .atomic) }
    }

    /// Render queue, hardware twin loading: the bend range as wide as the synth's profile allows. `measure` plays test
    /// notes and returns the range heard. Returns the range renders and live bends get (nil: couldn't measure).
    func widenBend(port: String, channel: UInt8, measure: () -> (up: Double, down: Double)?) -> (up: Double, down: Double)? {
        guard var profile = self.profile(forPort: port) else { return measure() }
        guard let original = measure(), original.up >= 0.4, original.down >= 0.4 else {
            EventLog.log("profiles: \(port)'s bend range couldn't be heard (wrong inputs, or no clear pitch): left as it is")
            return nil
        }
        var order = Array(profile.bendControls.indices)
        if let w = profile.workingBend { order = [w] + order.filter { $0 != w } }
        for i in order {
            var c = profile.bendControls[i]
            send(SynthProfile.messages(c, value: c.maxValue, channel: channel), to: port)
            markOwnChange(port)
            Thread.sleep(forTimeInterval: 0.05)
            guard let wide = measure(), wide.up >= original.up - 0.3 else { continue }
            if c.semisAtMax == nil && abs(wide.up - original.up) < 0.4 { continue }      // no effect: not this way
            // A known calibration that this measurement contradicts: a bad reading, not a new synth
            if let known = c.semisAtMax, abs(known - wide.up) > 1.5 { continue }
            if c.semisAtMin == nil {
                send(SynthProfile.messages(c, value: c.minValue, channel: channel), to: port)
                markOwnChange(port)
                Thread.sleep(forTimeInterval: 0.05)
                c.semisAtMin = min(original.up, measure()?.up ?? 0)
                send(SynthProfile.messages(c, value: c.maxValue, channel: channel), to: port)
                markOwnChange(port)
                Thread.sleep(forTimeInterval: 0.05)
            }
            c.semisAtMax = wide.up
            let lo = c.semisAtMin ?? 0, hi = wide.up
            let value = hi - lo > 0.01
                ? Int((Double(c.minValue) + (original.up - lo) / (hi - lo) * Double(c.maxValue - c.minValue)).rounded())
                : c.maxValue
            // Remember how to set it back (kept on disk: a crash is set back at the next start)
            lock.lock()
            var r = pendingRestores()
            if r[port] == nil { r[port] = Restore(port: port, channel: channel, control: c, value: max(c.minValue, min(c.maxValue, value))) }
            writeRestores(r)
            lock.unlock()
            profile.bendControls[i] = c
            profile.workingBend = i
            save(profile, port: port)
            EventLog.log(String(format: "profiles: %@ bend range +%.0f -> +%.0f (%@ %d, value %d will be set back)", port, original.up, wide.up,
                                c.kind, c.number, value))
            return wide
        }
        return original
    }

    /// Sets every widened synth back, except those in `inUse` (ports MPE+ still uses). Returns the ports set back.
    @discardableResult
    func restoreBend(except inUse: Set<String> = [], only: String? = nil) -> [String] {
        lock.lock()
        var r = pendingRestores()
        let due = r.values.filter { !inUse.contains($0.port) && (only == nil || $0.port == only) }
        for x in due { r[x.port] = nil }
        writeRestores(r)
        lock.unlock()
        for x in due {
            send(SynthProfile.messages(x.control, value: x.value, channel: x.channel), to: x.port)
            markOwnChange(x.port)
            EventLog.log("profiles: \(x.port) bend range set back (\(x.control.kind) \(x.control.number) = \(x.value))")
        }
        return due.map(\.port)
    }

    /// MPE+'s control lines (Cutoff…) moved the synth's panel: its sound as it was goes back in (the reference
    /// dump, sent again even though its identity didn't change). Not a patch change.
    func restoreSound(port: String) {
        lock.lock()
        guard let dump = referenceDump[port] else { lock.unlock(); return }
        candidate[port] = nil
        rebase[port] = Date().addingTimeInterval(1.5)
        lock.unlock()
        sendSysex(dump, to: port)
        EventLog.log("profiles: \(port) <- its own sound again (MPE Draw's control lines had moved its panel)")
        Thread.sleep(forTimeInterval: 0.3)
    }

    /// MPE+ sent the synth a setting of its own (bend range): not a new sound.
    func markOwnChange(_ port: String) {
        lock.lock(); rebase[port] = Date().addingTimeInterval(1.5); lock.unlock()
    }

    func hasPendingRestore(_ port: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return pendingRestores()[port] != nil
    }
}
#endif
