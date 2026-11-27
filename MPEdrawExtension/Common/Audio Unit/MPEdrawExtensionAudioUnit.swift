//
//  MPEdrawExtensionAudioUnit.swift
//  MPEdrawExtension
//
//  Created by studio on 25/11/2026.
//

import AVFoundation

public class MPEdrawExtensionAudioUnit: AUAudioUnit, @unchecked Sendable
{
	// C++ Objects
	var kernel = MPEdrawExtensionDSPKernel()
    var processHelper: AUProcessHelper?

    /// Notes + curves shown in the editor and saved with the project.
    let store = MPEdrawStore()

	private var outputBus: AUAudioUnitBus?
	private var _outputBusses: AUAudioUnitBusArray!

	private var format:AVAudioFormat

    private static let stateKey = "mpedrawNotes"

	@objc override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions) throws {
		self.format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
		try super.init(componentDescription: componentDescription, options: options)
		outputBus = try AUAudioUnitBus(format: self.format)
        outputBus?.maximumChannelCount = 2
		_outputBusses = AUAudioUnitBusArray(audioUnit: self, busType: AUAudioUnitBusType.output, busses: [outputBus!])
        kernel.initialize(outputBus!.format.sampleRate)
        processHelper = AUProcessHelper(&kernel)
        EventLog.log("plugin created (waiting for Logic's settings before contacting the helper)", source: "plugin")
        kernel.setSendsRangeMessages(Features.sendBendRangeToSynth)
        kernel.setPassThroughMemberChannels(Features.passThroughPrintedMPE)
        connectStore()
	}

    /// Removed from the track (or the project closed): close this track's Piano Roll window.
    deinit {
        EventLog.log("plugin unloaded (id \(store.instanceID ?? "?"), track \(store.linkedTrack ?? "?"))", source: "plugin")
        store.goingAway()
    }

	public override var outputBusses: AUAudioUnitBusArray {
		return _outputBusses
	}

    public override var  maximumFramesToRender: AUAudioFrameCount {
        get {
            return kernel.maximumFramesToRender()
        }

        set {
            kernel.setMaximumFramesToRender(newValue)
        }
    }

    public override var  shouldBypassEffect: Bool {
        get {
            return kernel.isBypassed()
        }

        set {
            kernel.setBypass(newValue)
        }
    }

    // MARK: - MIDI
    public override var audioUnitMIDIProtocol: MIDIProtocolID {
        return kernel.AudioUnitMIDIProtocol()
    }

    // MARK: - Rendering
    public override var internalRenderBlock: AUInternalRenderBlock {
        return processHelper!.internalRenderBlock()
    }

    // Allocate resources required to render.
    // Subclassers should call the superclass implementation.
    public override func allocateRenderResources() throws {
        kernel.setMusicalContextBlock(self.musicalContextBlock)
        store.inDAW = self.musicalContextBlock != nil
        kernel.setTransportStateBlock(self.transportStateBlock)
        kernel.setMIDIOutputEventBlock(self.midiOutputEventListBlock);
        kernel.initialize(outputBus!.format.sampleRate)
		try super.allocateRenderResources()
	}

    // Deallocate resources allocated in allocateRenderResourcesAndReturnError:
    // Subclassers should call the superclass implementation.
    public override func deallocateRenderResources() {

        // Deallocate your resources.
        kernel.deInitialize()

        super.deallocateRenderResources()
    }

    // MARK: - Store <-> engine

    private func connectStore() {
        store.pushCurves = { [weak self] notes in
            self?.sendCurvesToKernel(notes)
        }
        store.pushControls = { [weak self] list in
            for c in list { self?.kernel.setControl(c.lane, c.cc, c.home) }
        }
        store.readTransport = { [weak self] in
            guard let self else { return (0, false) }
            return (self.kernel.playheadBeat(), self.kernel.transportIsPlaying())
        }
        store.readHeld = { [weak self] in
            guard let self else { return (0, 0) }
            return (self.kernel.heldPitchesLow(), self.kernel.heldPitchesHigh())
        }
        store.readDiag = { [weak self] in
            guard let self else { return ([], -1, 0) }
            return ((0..<6).map { self.kernel.diagCounter(Int32($0)) },
                    self.kernel.diagLastMissDiff(), self.kernel.diagLastNoteBeat())
        }
        store.readTempo = { [weak self] in
            self?.kernel.hostTempo() ?? 120
        }
        store.readContextName = { [weak self] in
            self?.contextName
        }
        store.setOutput = { [weak self] mode, channel, slideCC in
            self?.kernel.setOutputMode(Int32(mode), Int32(channel - 1), Int32(slideCC))
        }
        store.readControllers = { [weak self] since in
            guard let self else { return (since, []) }
            let end = self.kernel.controllerWriteIndex()
            var out: [(number: Int, beat: Double, value: Int)] = []
            var i = (end &- since) > 512 ? end &- 512 : since
            while i != end {
                out.append((Int(self.kernel.controllerNumber(i)), self.kernel.controllerBeat(i), Int(self.kernel.controllerValue(i))))
                i &+= 1
            }
            return (end, out)
        }
        store.setLiveBend = { [weak self] up, down in
            self?.kernel.setLiveBendRange(up, down)
        }
        store.setHold = { [weak self] always, whenStopped in
            self?.kernel.setHold(always, whenStopped)
        }
        store.readBendRange = { [weak self] in
            Double(self?.parameterTree?.parameter(withAddress: MPEdrawExtensionParameterAddress.bendRange.rawValue)?.value ?? 48)
        }
        store.readSampleRate = { [weak self] in
            self?.outputBus?.format.sampleRate ?? 48_000
        }
        store.readVelocities = { [weak self] since in
            guard let self else { return (since, []) }
            let end = self.kernel.velocityWriteIndex()
            var out: [(pitch: Int, beat: Double, velocity: Int)] = []
            var i = (end &- since) > 256 ? end &- 256 : since
            while i != end {
                out.append((Int(self.kernel.velocityPitch(i)), self.kernel.velocityBeat(i), Int(self.kernel.velocityValue(i))))
                i &+= 1
            }
            return (end, out)
        }
        store.setBendRange = { [weak self] value in
            // Through the parameter tree, so Logic, the UI and the kernel all see the change
            self?.parameterTree?.parameter(withAddress: MPEdrawExtensionParameterAddress.bendRange.rawValue)?.value = AUValue(value)
        }
        store.syncToKernel()
    }

    /// Curves (already shaped, Intensity applied) and vibrato settings for the engine, swapped in as one set.
    private func sendCurvesToKernel(_ notes: [EngineNote]) {
        kernel.beginCurves()
        for note in notes {
            kernel.addCurveNote(Int32(note.pitch), note.start)
            for lane in Lane.allCases {
                for (t, v) in note.lanes[lane] ?? [] { kernel.addLanePoint(lane.engineIndex, t, v) }
            }
            if let v = note.vibrato, note.vibratoDepthSemis > 0 {
                kernel.setCurveVibrato(v.rate, note.vibratoDepthSemis, v.delay, v.rise, v.organic, note.seed)
            }
            if note.rendered { kernel.setCurveRendered(true) }
        }
        kernel.commitCurves()
    }

    // MARK: - Saving with the Logic project

    public override var fullState: [String : Any]? {
        get {
            var state = super.fullState ?? [:]
            state[Self.stateKey] = store.stateData
            return state
        }
        set {
            super.fullState = newValue
            EventLog.log("Logic set the plugin's settings (\(newValue?[Self.stateKey] == nil ? "none of ours" : "with our data"))", source: "plugin")
            store.load(newValue?[Self.stateKey] as? Data)
        }
    }

    // MARK: - Parameters

	public func setupParameterTree(_ parameterTree: AUParameterTree) {
		self.parameterTree = parameterTree

		// Set the Parameter default values before setting up the parameter callbacks
		for param in parameterTree.allParameters {
            kernel.setParameter(param.address, param.value)
		}

		setupParameterCallbacks()
	}

	private func setupParameterCallbacks() {
		// implementorValueObserver is called when a parameter changes value.
		parameterTree?.implementorValueObserver = { [weak self] param, value -> Void in
            self?.kernel.setParameter(param.address, value)
		}

		// implementorValueProvider is called when the value needs to be refreshed.
		parameterTree?.implementorValueProvider = { [weak self] param in
            return self!.kernel.getParameter(param.address)
		}

		// A function to provide string representations of parameter values.
		parameterTree?.implementorStringFromValueCallback = { param, valuePtr in
			guard let value = valuePtr?.pointee else {
				return "-"
			}
			return NSString.localizedStringWithFormat("%.f", value) as String
		}
	}
}
