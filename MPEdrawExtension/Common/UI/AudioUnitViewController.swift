//
//  AudioUnitViewController.swift
//  MPEdrawExtension
//
//  Created by studio on 25/11/2026.
//

import Combine
import CoreAudioKit
import os
import SwiftUI

private let log = Logger(subsystem: "com.hal.MPEdrawExtension", category: "AudioUnitViewController")

@MainActor
public class AudioUnitViewController: AUViewController, AUAudioUnitFactory {
    var audioUnit: AUAudioUnit?
    
    var hostingController: HostingController<MPEdrawExtensionMainView>?
    /// MPE+ Audio's window (the audio effect in the same bundle)
    var audioHostingController: HostingController<AudioPluginView>?
    
    private var observation: NSKeyValueObservation?

	/* iOS View lifcycle
	public override func viewWillAppear(_ animated: Bool) {
		super.viewWillAppear(animated)

		// Recreate any view related resources here..
	}

	public override func viewDidDisappear(_ animated: Bool) {
		super.viewDidDisappear(animated)

		// Destroy any view related content here..
	}
	*/

	/* macOS View lifcycle
	public override func viewWillAppear() {
		super.viewWillAppear()
		
		// Recreate any view related resources here..
	}

	public override func viewDidDisappear() {
		super.viewDidDisappear()

		// Destroy any view related content here..
	}
	*/

	deinit {
	}

    #if os(macOS)
    /// The root view accepts regions dragged in from Logic.
    public override func loadView() {
        view = MPEdrawDropView(frame: NSRect(x: 0, y: 0, width: 960, height: 560))
    }
    #endif

    #if os(macOS)
    /// Each time the plugin window opens, give this track its own Piano Roll window in Logic.
    public override func viewDidAppear() {
        super.viewDidAppear()
        let store = (audioUnit as? MPEdrawExtensionAudioUnit)?.store
        store?.editorVisible = true
        store?.editorOpened()
        // Clicks and keys in this window: this MPE+ is the one in use
        if useMonitor == nil {
            useMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
                guard let self, event.window != nil, event.window === self.view.window,
                      let store = (self.audioUnit as? MPEdrawExtensionAudioUnit)?.store else { return event }
                store.used()
                let window = self.view.window
                // A click anywhere in the window: keys come to MPE+ (its own view if no control takes them),
                // so Delete never reaches Logic's regions
                if event.type == .leftMouseDown, let window, window.firstResponder == nil || window.firstResponder === window {
                    window.makeFirstResponder(self.view)
                }
                // Space: play / stop Logic, as in Logic's own windows (not while typing in a text field)
                if event.type == .keyDown, event.keyCode == 49, !(window?.firstResponder is NSText),
                   event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
                    if !event.isARepeat { store.toggleLogicPlayback() }
                    return nil
                }
                return event
            }
        }
    }

    public override func viewDidDisappear() {
        super.viewDidDisappear()
        (audioUnit as? MPEdrawExtensionAudioUnit)?.store.editorVisible = false
        if let m = useMonitor { NSEvent.removeMonitor(m); useMonitor = nil }
    }

    private var useMonitor: Any?
    #endif

    public override func viewDidLoad() {
        super.viewDidLoad()
        preferredContentSize = CGSize(width: 960, height: 560)
        
        // Accessing the `audioUnit` parameter prompts the AU to be created via createAudioUnit(with:)
        guard let audioUnit = self.audioUnit else {
            return
        }
        configureSwiftUIView(audioUnit: audioUnit)
    }
    
	nonisolated public func createAudioUnit(with componentDescription: AudioComponentDescription) throws -> AUAudioUnit {
		return try DispatchQueue.main.sync {
			// MPE+ Audio (audio effect): its own unit and window
			if componentDescription.componentType == kAudioUnitType_Effect {
				let unit = try MPEdrawAudioUnit(componentDescription: componentDescription, options: [])
				audioUnit = unit
				DispatchQueue.main.async { self.configureSwiftUIView(audioUnit: unit) }
				return unit
			}
			
			audioUnit = try MPEdrawExtensionAudioUnit(componentDescription: componentDescription, options: [])
			
			guard let audioUnit = self.audioUnit as? MPEdrawExtensionAudioUnit else {
				log.error("Unable to create MPEdrawExtensionAudioUnit")
				return audioUnit!
			}
			
			defer {
				// Configure the SwiftUI view after creating the AU, instead of in viewDidLoad,
				// so that the parameter tree is set up before we build our @AUParameterUI properties
				DispatchQueue.main.async {
					self.configureSwiftUIView(audioUnit: audioUnit)
				}
			}
			
			audioUnit.setupParameterTree(MPEdrawExtensionParameterSpecs.createAUParameterTree())
			
			self.observation = audioUnit.observe(\.allParameterValues, options: [.new]) { object, change in
				guard let tree = audioUnit.parameterTree else { return }
				
				// This insures the Audio Unit gets initial values from the host.
				for param in tree.allParameters { param.value = param.value }
			}
			
			guard audioUnit.parameterTree != nil else {
				log.error("Unable to access AU ParameterTree")
				return audioUnit
			}
			
			return audioUnit
		}
	}
    
    private func configureSwiftUIView(audioUnit: AUAudioUnit) {
        if let host = hostingController {
            host.removeFromParent()
            host.view.removeFromSuperview()
        }
        if let audio = audioUnit as? MPEdrawAudioUnit {
            configureAudioView(audio)
            return
        }
        
        guard let observableParameterTree = audioUnit.observableParameterTree,
              let mpeUnit = audioUnit as? MPEdrawExtensionAudioUnit else {
            return
        }
        #if os(macOS)
        if let dropView = self.view as? MPEdrawDropView {
            let store = mpeUnit.store
            dropView.onData = { data in store.importMIDI(data) }
            dropView.onFailure = { message in store.importMessage = message }
            dropView.onHover = { hovering in store.isDropTargeted = hovering }
            dropView.onDelete = { if !store.selection.isEmpty { store.clearCurves(store.selection) } }
            dropView.onLogicRegion = {
                store.importMessage = "No need to drag regions: open the region in Logic's Piano Roll and MPE+ follows it live."
            }
        }
        #endif
        let content = MPEdrawExtensionMainView(parameterTree: observableParameterTree, store: mpeUnit.store)
        let host = HostingController(rootView: content)
        self.addChild(host)
        host.view.frame = self.view.bounds
        self.view.addSubview(host.view)
        hostingController = host
        
        // Make sure the SwiftUI view fills the full area provided by the view controller
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.topAnchor.constraint(equalTo: self.view.topAnchor).isActive = true
        host.view.leadingAnchor.constraint(equalTo: self.view.leadingAnchor).isActive = true
        host.view.trailingAnchor.constraint(equalTo: self.view.trailingAnchor).isActive = true
        host.view.bottomAnchor.constraint(equalTo: self.view.bottomAnchor).isActive = true
        self.view.bringSubviewToFront(host.view)
    }

    private func configureAudioView(_ unit: MPEdrawAudioUnit) {
        if let host = audioHostingController {
            host.removeFromParent()
            host.view.removeFromSuperview()
        }
        preferredContentSize = CGSize(width: 480, height: 640)
        let host = HostingController(rootView: AudioPluginView(store: unit.store))
        self.addChild(host)
        host.view.frame = self.view.bounds
        self.view.addSubview(host.view)
        audioHostingController = host
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.topAnchor.constraint(equalTo: self.view.topAnchor).isActive = true
        host.view.leadingAnchor.constraint(equalTo: self.view.leadingAnchor).isActive = true
        host.view.trailingAnchor.constraint(equalTo: self.view.trailingAnchor).isActive = true
        host.view.bottomAnchor.constraint(equalTo: self.view.bottomAnchor).isActive = true
    }
}
