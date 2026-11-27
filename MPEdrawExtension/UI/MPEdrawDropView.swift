//
//  MPEdrawDropView.swift
//  MPEdrawExtension
//
//  Root view of the plugin window. Accepts a MIDI region dragged from Logic
//  (file promise, file URL or raw MIDI data) and hands the MIDI file bytes over.
//

#if os(macOS)
import AppKit
import UniformTypeIdentifiers

final class MPEdrawDropView: NSView {
    var onData: ((Data) -> Void)?
    var onFailure: ((String) -> Void)?
    var onHover: ((Bool) -> Void)?
    /// A region dragged out of Logic (Logic only offers audio + private data, so the helper exports it).
    var onLogicRegion: (() -> Void)?
    /// Delete / Forward Delete that no editing surface took: handled here (selected notes' curves), never passed on
    /// to Logic (it would delete the track's regions).
    var onDelete: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 51 || event.keyCode == 117 {
            onDelete?()
            return
        }
        super.keyDown(with: event)
    }

    private let promiseQueue: OperationQueue = {
        let q = OperationQueue()
        q.qualityOfService = .userInitiated
        return q
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerTypes()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerTypes()
    }

    private func registerTypes() {
        var types: [NSPasteboard.PasteboardType] = [
            .fileURL,
            NSPasteboard.PasteboardType(UTType.midi.identifier),
            NSPasteboard.PasteboardType("public.midi"),
        ]
        types += NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
        registerForDraggedTypes(types)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        onHover?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func draggingExited(_ sender: NSDraggingInfo?) { onHover?(false) }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onHover?(false)
        let pb = sender.draggingPasteboard
        let offered = (pb.types ?? []).map(\.rawValue)

        // 0. A region dragged from Logic: let the helper export it as MIDI.
        if offered.contains("com.apple.musicapps.LGRegionsPboardType") {
            if Thread.isMainThread { onLogicRegion?() } else { DispatchQueue.main.async { self.onLogicRegion?() } }
            return true
        }

        // 1. Raw MIDI file bytes on the pasteboard (checked first: best case)
        for type in pb.types ?? [] {
            if let data = pb.data(forType: type), Self.isMIDI(data) {
                deliver(data)
                return true
            }
        }

        // 2. A real file (e.g. a .mid dragged from Finder or the Desktop)
        if let urls = pb.readObjects(forClasses: [NSURL.self],
                                     options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let url = urls.first {
            if let data = try? Data(contentsOf: url), Self.isMIDI(data) {
                deliver(data)
            } else {
                fail("\(url.lastPathComponent) isn't a MIDI file.")
            }
            return true
        }

        // 3. A file promise (the app writes the file when we ask for it)
        if let receivers = pb.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver],
           let receiver = receivers.first {
            let promisedTypes = receiver.fileTypes
            // Shared folder both Logic and the (sandboxed) plugin can reach — see MPEdrawExtension.entitlements
            let dir = URL(fileURLWithPath: "/private/tmp/MPEdrawDrops", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var delivered = false
            receiver.receivePromisedFiles(atDestination: dir, options: [:], operationQueue: promiseQueue) { [weak self] url, error in
                let data = error == nil ? try? Data(contentsOf: url) : nil
                DispatchQueue.main.async {
                    guard let self, !delivered else { return }
                    if let data, Self.isMIDI(data) {
                        delivered = true
                        self.deliver(data)
                    } else if let data, data.prefix(4) == Data("RIFF".utf8) || data.prefix(4) == Data("FORM".utf8) {
                        self.fail("Logic sent audio (\(url.lastPathComponent)), not MIDI. "
                                  + "Promised: \(promisedTypes.joined(separator: ", ")). Offered: \(offered.joined(separator: ", "))")
                    } else {
                        self.fail("Logic didn't hand over a MIDI file (\(error?.localizedDescription ?? url.lastPathComponent)). "
                                  + "Offered: \(offered.joined(separator: ", "))")
                    }
                }
            }
            return true
        }

        fail("Couldn't read that drop. It offered: \(offered.joined(separator: ", "))")
        return false
    }

    private static func isMIDI(_ data: Data) -> Bool {
        data.count > 14 && data.prefix(4) == Data("MThd".utf8)
    }

    private func deliver(_ data: Data) {
        if Thread.isMainThread { onData?(data) } else { DispatchQueue.main.async { self.onData?(data) } }
    }

    private func fail(_ message: String) {
        if Thread.isMainThread { onFailure?(message) } else { DispatchQueue.main.async { self.onFailure?(message) } }
    }
}
#endif
