//
//  LiveInput.swift
//  MPEdraw (helper)
//
//  The hardware synth's live sound, brought into Logic by MPE+ Audio (External Instrument then only sends MIDI).
//  The helper reads the interface Logic uses with its own low-latency IOProc (same device = same clock as Logic) and
//  writes the chosen inputs into one shared ring per MPE+ Audio: helper-v2/live/<audio id>.ring (memory-mapped).
//
//  Ring file layout (little-endian):
//     0  UInt32  magic 'MPEL'          4  UInt32  version (1)
//     8  UInt32  channels (2)         12  UInt32  capacity in frames (power of two)
//    16  Float64 sample rate          24  UInt64  frames written so far (published after the samples)
//    32  UInt32  device buffer frames 36  UInt32  -
//    40  Float64 last write (CFAbsoluteTime)
//    48  Float64 device input latency (s)   56  Float64 device output latency (s)
//    64  Float32 samples, interleaved stereo, capacity frames
//

#if os(macOS)
import AVFoundation
import AudioToolbox
import CoreAudio
import Darwin
import Foundation

nonisolated final class LiveInput: @unchecked Sendable {
    static let shared = LiveInput()

    static let dir = URL(fileURLWithPath: "/private/tmp/MPEdrawDrops/helper-v2/live", isDirectory: true)
    static let capacity = 32768
    static let headerBytes = 64

    nonisolated struct Route: Equatable { var id: String; var inputs: [Int] }

    /// One MPE+ Audio's ring (written on the IO thread only while the IOProc runs).
    nonisolated final class Ring: @unchecked Sendable {
        let id: String
        let base: UnsafeMutableRawPointer
        let bytes: Int
        let samples: UnsafeMutablePointer<Float>
        var written: UInt64 = 0
        // Where its two channels are in the device's input buffers: (buffer, channel in buffer)
        let left: (buffer: Int, channel: Int)
        let right: (buffer: Int, channel: Int)

        init?(id: String, inputs: [Int], layout: [Int], sampleRate: Double, bufferFrames: Int, latency: (input: Double, output: Double)) {
            func locate(_ input: Int) -> (Int, Int)? {
                var n = max(0, input - 1)
                for (b, channels) in layout.enumerated() {
                    if n < channels { return (b, n) }
                    n -= channels
                }
                return nil
            }
            guard let l = locate(inputs.first ?? 1) else { return nil }
            let r = inputs.count > 1 ? (locate(inputs[1]) ?? l) : l
            self.id = id
            left = l; right = r
            bytes = LiveInput.headerBytes + LiveInput.capacity * 2 * MemoryLayout<Float>.size
            let url = LiveInput.dir.appendingPathComponent("\(id).ring")
            let fd = open(url.path, O_RDWR | O_CREAT, 0o644)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            guard ftruncate(fd, off_t(bytes)) == 0 else { return nil }
            guard let p = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0), p != MAP_FAILED else { return nil }
            base = p
            samples = (p + LiveInput.headerBytes).assumingMemoryBound(to: Float.self)
            // Header (frames written restart from 0: readers resync)
            p.storeBytes(of: UInt32(0x4C45_504D), toByteOffset: 0, as: UInt32.self)
            p.storeBytes(of: UInt32(1), toByteOffset: 4, as: UInt32.self)
            p.storeBytes(of: UInt32(2), toByteOffset: 8, as: UInt32.self)
            p.storeBytes(of: UInt32(LiveInput.capacity), toByteOffset: 12, as: UInt32.self)
            p.storeBytes(of: sampleRate, toByteOffset: 16, as: Double.self)
            p.storeBytes(of: UInt64(0), toByteOffset: 24, as: UInt64.self)
            p.storeBytes(of: UInt32(bufferFrames), toByteOffset: 32, as: UInt32.self)
            p.storeBytes(of: 0.0, toByteOffset: 40, as: Double.self)
            p.storeBytes(of: latency.input, toByteOffset: 48, as: Double.self)
            p.storeBytes(of: latency.output, toByteOffset: 56, as: Double.self)
        }

        deinit { munmap(base, bytes) }

        /// IO thread. `silent`: a render pass is being recorded (it isn't heard through MPE+ Audio).
        func write(_ list: UnsafeMutableAudioBufferListPointer, frames: Int, silent: Bool) {
            guard left.buffer < list.count, right.buffer < list.count,
                  let lData = list[left.buffer].mData?.assumingMemoryBound(to: Float.self),
                  let rData = list[right.buffer].mData?.assumingMemoryBound(to: Float.self) else { return }
            let lStride = Int(max(1, list[left.buffer].mNumberChannels)), rStride = Int(max(1, list[right.buffer].mNumberChannels))
            let mask = LiveInput.capacity - 1
            var w = Int(written & UInt64(mask))
            for i in 0..<frames {
                samples[w * 2] = silent ? 0 : lData[i * lStride + left.channel]
                samples[w * 2 + 1] = silent ? 0 : rData[i * rStride + right.channel]
                w = (w + 1) & mask
            }
            written &+= UInt64(frames)
            OSMemoryBarrier()                  // samples first, then the count readers go by
            base.storeBytes(of: written, toByteOffset: 24, as: UInt64.self)
            base.storeBytes(of: CFAbsoluteTimeGetCurrent(), toByteOffset: 40, as: Double.self)
        }
    }

    /// A render pass's recording: the synth's inputs with the host time of each block's first frame.
    nonisolated final class Capture: @unchecked Sendable {
        let lock = NSLock()
        var chunks: [(host: UInt64, left: [Float], right: [Float])] = []
        let left: (buffer: Int, channel: Int)
        let right: (buffer: Int, channel: Int)
        let sampleRate: Double
        let inputLatency: Double
        init(left: (Int, Int), right: (Int, Int), sampleRate: Double, inputLatency: Double) {
            self.left = left; self.right = right; self.sampleRate = sampleRate; self.inputLatency = inputLatency
        }
        func append(_ list: UnsafeMutableAudioBufferListPointer, frames: Int, host: UInt64) {
            guard left.buffer < list.count, right.buffer < list.count,
                  let lData = list[left.buffer].mData?.assumingMemoryBound(to: Float.self),
                  let rData = list[right.buffer].mData?.assumingMemoryBound(to: Float.self) else { return }
            let lStride = Int(max(1, list[left.buffer].mNumberChannels)), rStride = Int(max(1, list[right.buffer].mNumberChannels))
            var l = [Float](repeating: 0, count: frames), r = [Float](repeating: 0, count: frames)
            for i in 0..<frames { l[i] = lData[i * lStride + left.channel]; r[i] = rData[i * rStride + right.channel] }
            lock.lock(); chunks.append((host, l, r)); lock.unlock()
        }
    }

    private let captureLock = NSLock()
    private var captures: [Capture] = []                 // under captureLock (IO thread reads it)
    private var running: (device: AudioDeviceID, layout: [Int], rate: Double, inputLatency: Double)?   // under captureLock
    /// True while a render pass records: the rings get silence (the passes aren't heard).
    var muted: Bool {
        get { captureLock.lock(); defer { captureLock.unlock() }; return _muted }
        set { captureLock.lock(); _muted = newValue; captureLock.unlock() }
    }
    private var _muted = false

    /// Any thread: records `inputs` (1-based) of `device` from the live IOProc. nil: it isn't running on that device.
    func startCapture(inputs: [Int], device: AudioDeviceID) -> Capture? {
        captureLock.lock(); defer { captureLock.unlock() }
        guard let run = running, run.device == device else { return nil }
        func locate(_ input: Int) -> (Int, Int)? {
            var n = max(0, input - 1)
            for (b, channels) in run.layout.enumerated() {
                if n < channels { return (b, n) }
                n -= channels
            }
            return nil
        }
        guard let l = locate(inputs.first ?? 1) else { return nil }
        let r = inputs.count > 1 ? (locate(inputs[1]) ?? l) : l
        let c = Capture(left: l, right: r, sampleRate: run.rate, inputLatency: run.inputLatency)
        captures.append(c)
        return c
    }

    func endCapture(_ c: Capture) {
        captureLock.lock(); captures.removeAll { $0 === c }; captureLock.unlock()
    }

    // main thread
    private var routes: [Route] = []
    private var deviceID: AudioDeviceID = 0
    private var procID: AudioDeviceIOProcID?
    private var askedPermission = false
    private(set) var micAllowed = true

    /// Main thread: the MPE+ Audios that want the live sound (hardware synth on), and their inputs.
    func update(_ wanted: [Route]) {
        guard HelperFeatures.liveInput else { return }
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        micAllowed = status != .denied && status != .restricted
        if status == .notDetermined, !wanted.isEmpty {
            if !askedPermission {
                askedPermission = true
                AVCaptureDevice.requestAccess(for: .audio) { ok in
                    EventLog.log("live input: microphone access \(ok ? "allowed" : "refused")")
                }
            }
            return
        }
        guard micAllowed else { stop(); return }
        let device = HardwarePlayer.logicInputDevice()
        if wanted == routes, device?.id == deviceID, procID != nil { return }
        stop()
        routes = wanted
        // Rings of MPE+ Audios that are gone
        let keep = Set(wanted.map { "\($0.id).ring" })
        for f in (try? FileManager.default.contentsOfDirectory(atPath: Self.dir.path)) ?? [] where !keep.contains(f) {
            try? FileManager.default.removeItem(at: Self.dir.appendingPathComponent(f))
        }
        guard !wanted.isEmpty, let device else { return }
        start(device: device, routes: wanted)
    }

    private func start(device: HardwarePlayer.Device, routes: [Route]) {
        try? FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
        let layout = HardwarePlayer.inputBufferLayout(device.id)
        let latency = HardwarePlayer.latencies(device.id)
        let frames = HardwarePlayer.bufferFrames(device.id)
        let rings = routes.compactMap {
            Ring(id: $0.id, inputs: $0.inputs, layout: layout, sampleRate: device.sampleRate, bufferFrames: frames, latency: latency)
        }
        guard !rings.isEmpty else { EventLog.log("live input: couldn't set up the inputs \(routes.map(\.inputs)) on \(device.name)"); return }
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, device.id, nil) { [weak self] _, inData, inTime, outData, _ in
            let input = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
            let output = UnsafeMutableAudioBufferListPointer(outData)
            for b in output { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }     // we never play anything
            guard input.count > 0 else { return }
            let first = input[0]
            let n = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * Int(max(1, first.mNumberChannels)))
            guard n > 0, let self else { return }
            self.captureLock.lock()
            let silent = self._muted
            for c in self.captures { c.append(input, frames: n, host: inTime.pointee.mHostTime) }
            self.captureLock.unlock()
            for r in rings { r.write(input, frames: n, silent: silent) }
        }
        guard status == noErr, let proc else { EventLog.log("live input: couldn't open \(device.name) (\(status))"); return }
        guard AudioDeviceStart(device.id, proc) == noErr else {
            AudioDeviceDestroyIOProcID(device.id, proc)
            EventLog.log("live input: couldn't start \(device.name)")
            return
        }
        deviceID = device.id
        procID = proc
        captureLock.lock(); running = (device.id, layout, device.sampleRate, latency.input); captureLock.unlock()
        EventLog.log(String(format: "live input: %@ inputs → %@ (buffer %ld, latency in %.1f ms / out %.1f ms)", device.name,
                            routes.map { "\($0.id) \($0.inputs.map(String.init).joined(separator: "-"))" }.joined(separator: ", "),
                            frames, latency.input * 1000, latency.output * 1000))
    }

    func stop() {
        captureLock.lock(); running = nil; captureLock.unlock()
        if let procID {
            AudioDeviceStop(deviceID, procID)
            AudioDeviceDestroyIOProcID(deviceID, procID)
            EventLog.log("live input: stopped")
        }
        procID = nil
        deviceID = 0
        routes = []
    }
}
#endif
