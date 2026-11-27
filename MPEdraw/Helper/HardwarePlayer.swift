//
//  HardwarePlayer.swift
//  MPEdraw (helper)
//
//  Renders on a hardware synth (e.g. a Prophet-5): the helper plays the pass to the synth itself over
//  Core MIDI (the MIDI destination Logic's External Instrument uses) and records what comes back on the
//  audio inputs that External Instrument listens to, sharing the interface with Logic (never changing its
//  sample rate). Real time, so it only runs while Logic is stopped.
//
//  Timing: every MIDI event is sent with a host-time stamp and every recorded buffer has one, so the audio is
//  lined up to the sample, minus the interface's reported input latency and External Instrument's own offset.
//
//  Needs the helper to be allowed to record (System Settings ▸ Privacy & Security ▸ Microphone).
//

#if os(macOS)
import AVFoundation
import AudioToolbox
import CoreAudio
import CoreMIDI
import Foundation

nonisolated final class HardwarePlayer {
    let sampleRate: Double
    let deviceName: String
    let destinationName: String
    private let destination: MIDIEndpointRef
    private var client = MIDIClientRef()
    private var port = MIDIPortRef()
    private let deviceID: AudioDeviceID
    private let channels: [Int]                 // 0-based input channels of the device
    private let inputs: [Int]                   // 1-based, as chosen in MPE+ Audio
    private let inputLatency: Double            // seconds (driver + stream + safety offset)
    private let extraOffset: Double             // External Instrument's latency offset (seconds)

    struct Setup: Equatable { var midiDestination: String; var inputs: [Int]; var latencyOffsetMs: Double }

    enum Failure: Error, LocalizedError {
        case noDestination(String), noDevice, noPermission, engine(String)
        var errorDescription: String? {
            switch self {
            case .noDestination(let n): return "no MIDI destination named “\(n)”"
            case .noDevice: return "couldn't find the audio interface Logic is using"
            case .noPermission: return "the helper isn't allowed to record (System Settings ▸ Privacy & Security ▸ Microphone ▸ MPE+ Helper)"
            case .engine(let s): return s
            }
        }
    }

    init(setup: Setup) throws {
        // Core MIDI: the destination External Instrument sends to
        var found: MIDIEndpointRef?
        var foundName = ""
        for i in 0..<MIDIGetNumberOfDestinations() {
            let d = MIDIGetDestination(i)
            let name = Self.name(of: d)
            if name.caseInsensitiveCompare(setup.midiDestination) == .orderedSame
                || name.localizedCaseInsensitiveContains(setup.midiDestination) || setup.midiDestination.localizedCaseInsensitiveContains(name) {
                found = d; foundName = name; break
            }
        }
        guard let found else { throw Failure.noDestination(setup.midiDestination) }
        destination = found
        destinationName = foundName
        MIDIClientCreateWithBlock("MPE Draw Helper" as CFString, &client, nil)
        MIDIOutputPortCreate(client, "MPE Draw renders" as CFString, &port)
        // The interface Logic is using: a running device with inputs (the one with the most of them)
        guard let device = Self.logicInputDevice() else { throw Failure.noDevice }
        deviceID = device.id
        deviceName = device.name
        sampleRate = device.sampleRate
        channels = setup.inputs.map { max(0, $0 - 1) }
        inputs = setup.inputs
        inputLatency = device.inputLatency
        extraOffset = setup.latencyOffsetMs / 1000
    }

    deinit {
        MIDIPortDispose(port)
        MIDIClientDispose(client)
    }

    static func name(of endpoint: MIDIEndpointRef) -> String {
        var cf: Unmanaged<CFString>?
        MIDIObjectGetStringProperty(endpoint, kMIDIPropertyDisplayName, &cf)
        return (cf?.takeRetainedValue() as String?) ?? ""
    }

    // MARK: Playing a pass and recording it

    /// Plays `events` (seconds; the first at `start`) to the synth and records it. Returns interleaved stereo
    /// from `keepFrom`, lined up with the events. Blocks for the length of the pass (real time).
    func play(_ events: [(sec: Double, bytes: [UInt8])], start: Double, keepFrom: Double, lastOff: Double, maxTail: Double,
              cancelled: () -> Bool) -> Result<(samples: [Float], frames: Int, tail: Double), Error> {
        guard AVCaptureDevice.authorizationStatus(for: .audio) != .denied else { return .failure(Failure.noPermission) }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            let sem = DispatchSemaphore(value: 0)
            AVCaptureDevice.requestAccess(for: .audio) { _ in sem.signal() }
            sem.wait()
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return .failure(Failure.noPermission) }
        }
        // The recording: from the helper's live IOProc on Logic's interface (exact channels, exact host times)…
        let rec: LiveInput.Capture
        let rate: Double
        var cleanup: () -> Void = {}
        if let capture = LiveInput.shared.startCapture(inputs: inputs, device: deviceID) {
            rec = capture
            rate = capture.sampleRate
            cleanup = { LiveInput.shared.endCapture(capture) }
        } else {
            // …or its own engine when the live sound is off
            let engine = AVAudioEngine()
            let input = engine.inputNode
            if let au = input.audioUnit {
                var dev = deviceID
                AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, UInt32(MemoryLayout<AudioDeviceID>.size))
            }
            let format = input.inputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0 else { return .failure(Failure.engine("the interface has no inputs")) }
            rate = format.sampleRate
            let own = LiveInput.Capture(left: (0, 0), right: (0, 0), sampleRate: rate, inputLatency: inputLatency)
            rec = own
            let chL = min(channels.first ?? 0, Int(format.channelCount) - 1)
            let chR = min(channels.count > 1 ? channels[1] : chL, Int(format.channelCount) - 1)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, time in
                guard let data = buffer.floatChannelData else { return }
                let n = Int(buffer.frameLength)
                let l = Array(UnsafeBufferPointer(start: data[chL], count: n))
                let r = Array(UnsafeBufferPointer(start: data[chR], count: n))
                own.lock.lock(); own.chunks.append((time.hostTime, l, r)); own.lock.unlock()
            }
            do { try engine.start() } catch { return .failure(Failure.engine("couldn't record: \(error.localizedDescription)")) }
            cleanup = { input.removeTap(onBus: 0); engine.stop() }
        }
        // The pass isn't heard through MPE+ Audio (unmuted by the render engine once the whole session is over)
        LiveInput.shared.muted = true
        defer { cleanup() }

        // MIDI, stamped in host time: the pass starts 0.3 s from now. Sent a little ahead as the pass goes (not all at
        // once): a cancelled pass leaves nothing scheduled behind it (its note-offs and bends would land in the next pass)
        let hostPerSec = Double(AudioGetHostClockFrequency())
        let lead = 0.15                      // the pass starts this long from now
        let t0 = AudioGetCurrentHostTime() + UInt64(lead * hostPerSec)
        func host(_ sec: Double) -> UInt64 { t0 + UInt64(max(0, sec - start) * hostPerSec) }
        let sorted = events.sorted(by: { $0.sec < $1.sec })
        var next = 0
        var sounding = Set<[UInt8]>()            // (status channel, pitch) of this pass's notes still on
        func send(upTo sec: Double) {
            while next < sorted.count, sorted[next].sec <= sec {
                let e = sorted[next]
                if e.bytes.count == 3 {
                    let kind = e.bytes[0] & 0xF0, ch = e.bytes[0] & 0x0F
                    if kind == 0x90, e.bytes[2] > 0 { sounding.insert([ch, e.bytes[1]]) }
                    else if kind == 0x80 || kind == 0x90 { sounding.remove([ch, e.bytes[1]]) }
                }
                var list = MIDIPacketList()
                let packet = MIDIPacketListInit(&list)
                _ = MIDIPacketListAdd(&list, MemoryLayout<MIDIPacketList>.size, packet, host(e.sec), e.bytes.count, e.bytes)
                MIDISend(port, destination, &list)
                next += 1
            }
        }
        let lookahead = 0.25
        send(upTo: start + lookahead)
        // Wait: until the last note-off, then until it's quiet (or maxTail)
        let endOfNotes = lead + (lastOff - start)
        let began = Date()
        var quietSince: Date?
        while true {
            if cancelled() {
                MIDIFlushOutput(destination)        // what's still scheduled never reaches the synth
                sendNow(sounding.map { [0x80 | $0[0], $0[1], 0] })     // only this pass's notes: live ones may be starting
                return .failure(Failure.engine("cancelled"))
            }
            Thread.sleep(forTimeInterval: 0.02)
            let elapsed = Date().timeIntervalSince(began)
            send(upTo: start + (elapsed - lead) + lookahead)
            guard elapsed > endOfNotes + 0.1 else { continue }
            send(upTo: .infinity)
            rec.lock.lock()
            let recent = rec.chunks.suffix(3).flatMap { $0.left.map(abs) + $0.right.map(abs) }.max() ?? 0
            rec.lock.unlock()
            if recent < 0.0008 { quietSince = quietSince ?? Date() } else { quietSince = nil }
            if let q = quietSince, Date().timeIntervalSince(q) > 0.15 { break }
            if elapsed > endOfNotes + maxTail { break }
        }
        MIDIFlushOutput(destination)
        sendNow(sounding.map { [0x80 | $0[0], $0[1], 0] })
        rec.lock.lock(); let recorded = rec.chunks; rec.lock.unlock()

        // Line the recording up: a sample recorded at host time h was played at h - input latency
        let latency = inputLatency + extraOffset
        let keepFromHost = Double(host(keepFrom)) / hostPerSec + latency
        var out: [Float] = []
        for c in recorded {
            let chunkStart = Double(c.host) / hostPerSec
            for i in 0..<c.left.count {
                let t = chunkStart + Double(i) / rate
                guard t >= keepFromHost else { continue }
                out.append(c.left[i]); out.append(c.right[i])
            }
        }
        // Trim the quiet end (keep 50 ms)
        var frames = out.count / 2
        while frames > 0, abs(out[frames * 2 - 1]) < 0.0003, abs(out[frames * 2 - 2]) < 0.0003 { frames -= 1 }
        frames = min(out.count / 2, frames + Int(0.05 * rate))
        out.removeSubrange((frames * 2)...)
        let tail = max(0, keepFrom + Double(frames) / rate - lastOff)
        return .success((out, frames, tail))
    }

    /// Sends right away (bend-range messages, tests).
    func sendNow(_ messages: [[UInt8]]) {
        for bytes in messages {
            var list = MIDIPacketList()
            let packet = MIDIPacketListInit(&list)
            _ = MIDIPacketListAdd(&list, MemoryLayout<MIDIPacketList>.size, packet, 0, bytes.count, bytes)
            MIDISend(port, destination, &list)
        }
    }

    /// All notes off + controllers reset on every channel (after a pass, or when stopped).
    func allNotesOff() {
        for ch in 0..<16 {
            for bytes in [[UInt8(0xB0 | ch), 123, 0], [UInt8(0xE0 | ch), 0, 64]] {
                var list = MIDIPacketList()
                let packet = MIDIPacketListInit(&list)
                _ = MIDIPacketListAdd(&list, MemoryLayout<MIDIPacketList>.size, packet, 0, bytes.count, bytes)
                MIDISend(port, destination, &list)
            }
        }
    }

    // MARK: Finding Logic's interface

    struct Device { var id: AudioDeviceID; var name: String; var sampleRate: Double; var inputLatency: Double }

    static func logicInputDevice() -> Device? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return nil }
        var best: (Device, Int, Bool)?
        for id in ids {
            let inputs = inputChannels(id)
            guard inputs > 0 else { continue }
            let running = uint32(id, kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioObjectPropertyScopeGlobal) == 1
            let d = Device(id: id, name: string(id, kAudioObjectPropertyName), sampleRate: double(id, kAudioDevicePropertyNominalSampleRate),
                           inputLatency: Double(uint32(id, kAudioDevicePropertyLatency, kAudioDevicePropertyScopeInput)
                                                + uint32(id, kAudioDevicePropertySafetyOffset, kAudioDevicePropertyScopeInput)
                                                + streamLatency(id)) / max(1, double(id, kAudioDevicePropertyNominalSampleRate)))
            // Running (Logic has it open) first, then the most inputs
            if best == nil || (running && !best!.2) || (running == best!.2 && inputs > best!.1) { best = (d, inputs, running) }
        }
        return best?.0
    }

    static func inputCount(_ id: AudioDeviceID) -> Int { inputChannels(id) }

    /// Channels in each input buffer the device delivers (an IOProc sees them in this order).
    static func inputBufferLayout(_ id: AudioDeviceID) -> [Int] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioDevicePropertyScopeInput,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return [] }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).map { Int($0.mNumberChannels) }
    }

    /// The device's input and output latency in seconds (driver + safety offset + stream).
    static func latencies(_ id: AudioDeviceID) -> (input: Double, output: Double) {
        let rate = max(1, double(id, kAudioDevicePropertyNominalSampleRate))
        let input = uint32(id, kAudioDevicePropertyLatency, kAudioDevicePropertyScopeInput)
            + uint32(id, kAudioDevicePropertySafetyOffset, kAudioDevicePropertyScopeInput) + streamLatency(id)
        let output = uint32(id, kAudioDevicePropertyLatency, kAudioDevicePropertyScopeOutput)
            + uint32(id, kAudioDevicePropertySafetyOffset, kAudioDevicePropertyScopeOutput)
        return (Double(input) / rate, Double(output) / rate)
    }

    static func bufferFrames(_ id: AudioDeviceID) -> Int {
        Int(uint32(id, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal))
    }

    private static func inputChannels(_ id: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioDevicePropertyScopeInput,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func streamLatency(_ id: AudioDeviceID) -> UInt32 {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeInput,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size >= 4 else { return 0 }
        var streams = [AudioStreamID](repeating: 0, count: Int(size) / 4)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &streams) == noErr, let first = streams.first else { return 0 }
        return uint32(first, kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal)
    }

    private static func uint32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> UInt32 {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var v: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &v) == noErr ? v : 0
    }

    private static func double(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Double {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &v) == noErr ? v : 0
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &v) == noErr ? ((v?.takeRetainedValue() as String?) ?? "?") : "?"
    }
}
#endif
