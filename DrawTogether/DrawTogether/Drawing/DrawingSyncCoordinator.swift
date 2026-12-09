//
//  DrawingSyncCoordinator.swift
//  DrawTogether
//
//  Created by Brian Plattenburg on 3/25/26.
//

import Foundation
import PencilKit
import DittoSwift

/// Coordinates bidirectional sync between a PKCanvasView and Ditto.
/// Observes local drawing changes, builds the desired state, and syncs to Ditto via transactions.
/// Observes remote Ditto changes and rebuilds the local drawing, preserving newly created local
/// strokes that are not in the synchronized model yet.
class DrawingSyncCoordinator: NSObject, PKCanvasViewDelegate {
    private var parent: DrawingCanvasView
    var toolPicker: PKToolPicker?
    private var observer: DittoStoreObserver?
    private(set) var model: DittoDrawingModel {
        didSet { onModelDidUpdate?() }
    }
    private var isUpdatingFromDitto = false

    /// Optional callback invoked after the model is updated (e.g., after inbound sync).
    /// Used by tests to fulfill expectations without timers or polling.
    var onModelDidUpdate: (() -> Void)?
    weak var canvasView: PKCanvasView?

    /// The Ditto instance used for sync. Injected for testability.
    private let ditto: Ditto

    /// Debounce task for outbound sync — cancelled and recreated on each drawing change
    private var outboundSyncDebounceTask: Task<Void, Never>?

    /// Debounce interval for coalescing rapid drawing changes
    private let syncDebounceNanoseconds: UInt64

    init(_ parent: DrawingCanvasView, ditto: Ditto = DittoManager.shared.ditto, syncDebounceNanoseconds: UInt64 = 100_000_000, drawingID: String) {
        self.parent = parent
        self.ditto = ditto
        self.model = DittoDrawingModel(drawingID: drawingID)
        self.syncDebounceNanoseconds = syncDebounceNanoseconds
        super.init()

        do {
            observer = try ditto.store.registerObserver(
                query: "SELECT * FROM drawings WHERE _id = :drawingID",
                arguments: ["drawingID": drawingID],
                handlerWithSignalNext: { @Sendable [weak self] result, signalNext in
                    // Extract Sendable values from the result inside the callback.
                    // item.value is [String: Any?] which is not Sendable.
                    var strokesMap: [String: String] = [:]
                    if let item = result.items.first {
                        defer { item.dematerialize() }
                        if let rawMap = item.value["strokes"] as? [String: Any] {
                            for (key, value) in rawMap {
                                if let strokeString = value as? String {
                                    strokesMap[key] = strokeString
                                }
                            }
                        }
                    }

                    // Hop to main for UI work. signalNext is held until the work
                    // completes, so the SDK coalesces intervening changes and delivers
                    // only the latest state on the next callback.
                    Task { @MainActor [weak self] in
                        defer { signalNext() }
                        self?.applyRemoteStrokesToCanvas(strokesMap: strokesMap)
                    }
                }
            )
        } catch {
            NSLog("Failed to register Ditto observer for drawingID %@: %@", model.drawingID, "\(error)")
            fatalError("DrawingSyncCoordinator failed to register Ditto observer: \(error)")
        }
    }

    deinit {
        outboundSyncDebounceTask?.cancel()
        observer?.cancel()
    }

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        guard !isUpdatingFromDitto else { return }

        // Cancel any in-flight sync and debounce
        outboundSyncDebounceTask?.cancel()
        outboundSyncDebounceTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: self?.syncDebounceNanoseconds ?? 0)
            } catch {
                return // Task was cancelled
            }

            // Capture current state on main
            guard let syncContext = await MainActor.run(body: { () -> (strokes: [PKStroke], drawingID: String, ditto: Ditto, knownCreationDateToKey: [Date: String], knownStrokeMap: [String: String], knownGroupFingerprints: [String: Data])? in
                guard let self, !self.isUpdatingFromDitto,
                      let strokes = self.canvasView?.drawing.strokes else { return nil }
                return (strokes: strokes, drawingID: self.model.drawingID, ditto: self.ditto, knownCreationDateToKey: self.model.creationDateToKey, knownStrokeMap: self.model.strokeMap, knownGroupFingerprints: self.model.groupFingerprints)
            }) else { return }

            // Build desired state off main — encoding can be CPU-intensive for many strokes
            let (desired, removes, newMappings) = DittoDrawingModel.buildDesiredState(
                currentStrokes: syncContext.strokes,
                knownCreationDateToKey: syncContext.knownCreationDateToKey,
                knownStrokeMap: syncContext.knownStrokeMap,
                knownGroupFingerprints: syncContext.knownGroupFingerprints
            )
            guard !desired.isEmpty || !removes.isEmpty else { return }

            // Persist pending state on main to prevent duplicate inserts on repeated diffs.
            // Capture rollback data as task-locals so concurrent task replacement can't corrupt them.
            let (oldValues, pendingMappings) = await MainActor.run { () -> ([String: String?], [(date: Date, key: String)]) in
                guard let self else { return ([:], []) }
                let old = self.model.persistPending(
                    newMappings: newMappings,
                    desired: desired,
                    currentStrokes: syncContext.strokes
                )
                return (old, newMappings)
            }

            // Run Ditto transaction off main
            do {
                try await syncContext.ditto.store.transaction { transaction in
                    if !desired.isEmpty {
                        let doc: [String: Any] = ["_id": syncContext.drawingID, "strokes": desired]
                        try await transaction.execute(
                            query: "INSERT INTO drawings VALUES (:doc) ON ID CONFLICT DO UPDATE_LOCAL_DIFF",
                            arguments: ["doc": doc]
                        )
                    }

                    for key in removes {
                        try await transaction.execute(
                            query: "UPDATE drawings UNSET strokes.`\(key)` WHERE _id = :drawingID",
                            arguments: ["drawingID": syncContext.drawingID]
                        )
                    }

                    return .commit
                }

                // Apply removes on main after successful commit
                await MainActor.run { self?.model.applyRemoves(removes) }
            } catch {
                // Rollback optimistic state so changes can be re-synced on next diff
                await MainActor.run {
                    self?.model.rollbackPending(
                        oldValues: oldValues,
                        newMappings: pendingMappings
                    )
                }
                NSLog("Error syncing strokes: %@", "\(error)")
            }
        }
    }

    private func applyRemoteStrokesToCanvas(strokesMap: [String: String]) {
        // Preserve newly created local strokes from the canvas (not the binding, which may be stale)
        let knownDates = Set(model.creationDateToKey.keys)
        let currentStrokes = canvasView?.drawing.strokes ?? parent.drawing.strokes
        let uncommittedStrokes = currentStrokes.filter { !knownDates.contains($0.path.creationDate) }

        model.updateFromStrokesMap(strokesMap)

        // Merge Ditto strokes with any uncommitted local strokes
        var strokes = model.drawing().strokes
        if !uncommittedStrokes.isEmpty {
            strokes.append(contentsOf: uncommittedStrokes)
            strokes.sort { $0.path.creationDate < $1.path.creationDate }
        }

        isUpdatingFromDitto = true
        parent.drawing = PKDrawing(strokes: strokes)
        isUpdatingFromDitto = false
    }

}
