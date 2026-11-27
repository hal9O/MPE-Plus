//
//  MPEdrawAudioUnit.swift
//  MPEdrawExtension
//
//  MPE+ Audio: an audio effect that goes in the first slot after the synth. It passes the synth's sound
//  through and adds the notes the helper rendered (notes that clash on a synth without MPE), in time with Logic.
//  Lives in the same plug-in bundle as MPE+ (second Audio Component in Info.plist).
//

import AVFoundation
import Combine
import Darwin

public class MPEdrawAudioUnit: AUAudioUnit, @unchecked Sendable {
    let kernel = MPEdrawAudioKernel()
    let store = AudioStore()

    private var inputBus: AUAudioUnitBus!
    private var outputBus: AUAudioUnitBus!
    private var _inputBusses: AUAudioUnitBusArray!
    private var _outputBusses: AUAudioUnitBusArray!
    private static let stateKey = "mpedrawAudio"
    /// Rendered audio is read and swapped in here, one set at a time.
    private let mixQueue = DispatchQueue(label: "MPE Draw Audio mix", qos: .userInitiated)

    @objc override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        try super.init(componentDescription: componentDescription, options: options)
        inputBus = try AUAudioUnitBus(format: format)
        inputBus.maximumChannelCount = 2
        outputBus = try AUAudioUnitBus(format: format)
        outputBus.maximumChannelCount = 2
        _inputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [inputBus])
        _outputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [outputBus])
        maximumFramesToRender = 4096
        parameterTree = AUParameterTree.createTree(withChildren: [])
        connectStore()
        EventLog.log("MPE Draw Audio created", source: "audio")
    }

    deinit {
        EventLog.log("MPE Draw Audio unloaded (id \(store.instanceID ?? "?"), track \(store.track ?? "?"))", source: "audio")
        store.goingAway()
    }

    public override var inputBusses: AUAudioUnitBusArray { _inputBusses }
    public override var outputBusses: AUAudioUnitBusArray { _outputBusses }
    /// Mono in → mono out, stereo in → stereo out.
    public override var channelCapabilities: [NSNumber]? { [1, 1, 2, 2] }
    public override var canProcessInPlace: Bool { false }
    public override var latency: TimeInterval { reportedLatency }
    private var reportedLatency: TimeInterval = 0

    // MARK: - Live sound of a hardware synth (the helper's ring, memory-mapped read-only)

    private final class Mapping: @unchecked Sendable {
        let base: UnsafeMutableRawPointer, bytes: Int, path: String, inode: UInt64
        init(base: UnsafeMutableRawPointer, bytes: Int, path: String, inode: UInt64) { self.base = base; self.bytes = bytes; self.path = path; self.inode = inode }
        func unmapLater() {
            // The render thread may still be reading it for a moment
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { munmap(self.base, self.bytes) }
        }
    }
    private var mapping: Mapping?

    /// Main thread: map the ring at `url` (nil: none). Remaps when the helper made a new file.
    private func mapLive(_ url: URL?) {
        guard let url else {
            if let m = mapping { kernel.setLiveRing(nil, 0); m.unmapLater(); mapping = nil }
            return
        }
        var st = stat()
        guard stat(url.path, &st) == 0, st.st_size >= 64 else {
            if let m = mapping { kernel.setLiveRing(nil, 0); m.unmapLater(); mapping = nil }
            return
        }
        if let m = mapping, m.path == url.path, m.inode == UInt64(st.st_ino), m.bytes == Int(st.st_size) { return }
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let bytes = Int(st.st_size)
        guard let p = mmap(nil, bytes, PROT_READ, MAP_SHARED, fd, 0), p != MAP_FAILED else { return }
        let old = mapping
        mapping = Mapping(base: p, bytes: bytes, path: url.path, inode: UInt64(st.st_ino))
        kernel.setLiveRing(p, Int64(bytes))
        old?.unmapLater()
        EventLog.log("live sound: reading the helper's stream (\(bytes / 1024) KB)", source: "audio \(store.instanceID ?? "?")")
    }

    /// Main thread: the delay of the live sound, told to Logic (it plays the track's MIDI that much earlier) and
    /// applied to the rendered notes so they stay with the live ones. `offsetMs`: the user's Latency offset.
    private func updateLatency(hardware: Bool, offsetMs: Double) {
        let rate = outputBus.format.sampleRate
        var total = reportedLatency
        switch kernel.liveState() {
        case 1:
            total = Double(kernel.liveDelayFrames()) / rate + kernel.liveDeviceLatency() + offsetMs / 1000
        case 0, 2:
            total = hardware ? offsetMs / 1000 : 0
        default:
            break       // no stream for now: keep the last value
        }
        total = max(0, total)
        // Only while Logic is stopped: a latency change makes Logic re-align the track (a glitch mid-playback), and
        // the renders move with it
        guard !kernel.transportIsPlaying() else { return }
        kernel.setRenderOffset(Int64((total * rate).rounded()))
        if abs(total - reportedLatency) > 0.002 {
            willChangeValue(forKey: "latency")
            reportedLatency = total
            didChangeValue(forKey: "latency")
            EventLog.log(String(format: "latency told to Logic: %.1f ms", total * 1000), source: "audio \(store.instanceID ?? "?")")
        }
    }
    public override var tailTime: TimeInterval { 0 }

    public override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        kernel.setMusicalContextBlock(musicalContextBlock)
        kernel.setTransportStateBlock(transportStateBlock)
        kernel.allocate(outputBus.format.sampleRate, maximumFramesToRender)
        store.inDAW = musicalContextBlock != nil
        store.sampleRate = outputBus.format.sampleRate
    }

    public override func deallocateRenderResources() {
        super.deallocateRenderResources()
    }

    public override var internalRenderBlock: AUInternalRenderBlock { kernel.renderBlock() }

    // MARK: - Store <-> engine

    private func connectStore() {
        let kernel = self.kernel           // shares the engine's state: safe to use from the mix queue
        store.readTransport = { (kernel.playheadBeat(), kernel.transportIsPlaying(), kernel.hostTempo()) }
        store.readMixState = { (Int(kernel.mixState()), Int(kernel.segmentCount())) }
        store.setLive = { [weak self] url in self?.mapLive(url) }
        store.holdRenders = { hold in kernel.setHoldRenders(hold) }
        store.setSilent = { silent in kernel.setSilent(silent) }
        store.readApplied = { Int(kernel.appliedMixes()) }
        store.readLiveJumps = { (Int(kernel.liveJumps()), Int(kernel.liveDelayFrames())) }
        store.updateLatency = { [weak self] hardware, offset in self?.updateLatency(hardware: hardware, offsetMs: offset) }
        store.readLive = { [weak self] in (Int(kernel.liveState()), (self?.reportedLatency ?? 0) * 1000) }
        store.loadMix = { [mixQueue] manifest, folder, done in
            mixQueue.async {
                var loaded = 0
                kernel.beginMix(manifest.tempo, manifest.sampleRate)
                kernel.setPreviewMode(manifest.mode == "preview")
                for seg in manifest.segments {
                    let url = folder.appendingPathComponent(seg.file)
                    guard let data = try? Data(contentsOf: url), data.count >= seg.frames * 2 * MemoryLayout<Float>.size else { continue }
                    data.withUnsafeBytes { raw in
                        let floats = raw.bindMemory(to: Float.self)
                        if let base = floats.baseAddress { kernel.addSegment(seg.startBeat, base, Int64(seg.frames)) }
                    }
                    loaded += 1
                }
                for seg in manifest.heldSegments ?? [] {
                    let url = folder.appendingPathComponent(seg.file)
                    guard let data = try? Data(contentsOf: url), data.count >= seg.frames * 2 * MemoryLayout<Float>.size else { continue }
                    data.withUnsafeBytes { raw in
                        let floats = raw.bindMemory(to: Float.self)
                        if let base = floats.baseAddress { kernel.addHeldSegment(seg.startBeat, base, Int64(seg.frames)) }
                    }
                }
                if manifest.segments.isEmpty && (manifest.heldSegments ?? []).isEmpty { kernel.clearMix() } else { kernel.commitMix() }
                DispatchQueue.main.async { done(loaded) }
            }
        }
    }

    // MARK: - Saving with the Logic project

    public override var fullState: [String: Any]? {
        get {
            var state = super.fullState ?? [:]
            state[Self.stateKey] = store.stateData
            return state
        }
        set {
            super.fullState = newValue
            store.load(newValue?[Self.stateKey] as? Data)
        }
    }
}
