//
//  DrawingSyncCoordinatorTests.swift
//  DrawTogetherTests
//
//  Created by Brian Plattenburg on 3/25/26.
//

import XCTest
import PencilKit
import DittoSwift
@testable import DrawTogether

/// Integration tests that exercise the full DrawingSyncCoordinator flow against a real local Ditto instance.
/// Uses offline playground identity with no sync started.
@MainActor
final class DrawingSyncCoordinatorTests: XCTestCase {

    private var ditto: Ditto!
    private var coordinator: DrawingSyncCoordinator!
    private var canvasView: PKCanvasView!

    override func setUp() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let config = DittoConfig(databaseID: "test", connect: .smallPeersOnly(), persistenceDirectory: dir)
        ditto = try Ditto.openSync(config: config)

        let parent = DrawingCanvasView(drawing: .constant(PKDrawing()), toolPicker: .constant(nil), drawingID: "1")
        coordinator = DrawingSyncCoordinator(parent, ditto: ditto, syncDebounceNanoseconds: 0, drawingID: "1")

        canvasView = PKCanvasView()
        coordinator.canvasView = canvasView
    }

    override func tearDown() async throws {
        coordinator = nil
        canvasView = nil
        ditto = nil
    }

    // MARK: - Helpers

    private func makeStroke(at point: CGPoint = CGPoint(x: 100, y: 100), creationDate: Date = Date()) -> PKStroke {
        let ink = PKInk(.pen, color: .black)
        let path = PKStrokePath(controlPoints: [
            PKStrokePoint(location: point, timeOffset: 0, size: CGSize(width: 4, height: 4), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2),
            PKStrokePoint(location: CGPoint(x: point.x + 50, y: point.y + 50), timeOffset: 0.1, size: CGSize(width: 4, height: 4), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        ], creationDate: creationDate)
        return PKStroke(ink: ink, path: path)
    }

    private func queryStrokesMap() async throws -> [String: Any] {
        let result = try await ditto.store.execute(
            query: "SELECT * FROM drawings WHERE _id = :id",
            arguments: ["id": coordinator.model.drawingID]
        )
        return result.items.first?.value["strokes"] as? [String: Any] ?? [:]
    }

    /// Triggers a canvas drawing change and waits for Ditto to commit the expected stroke count.
    /// Uses a Ditto store observer to detect the commit, then waits for the coordinator's
    /// model to catch up via onModelDidUpdate.
    private func triggerSyncAndWait(expectedStrokeCount: Int, timeout: TimeInterval = 5.0) async throws {
        let dittoExp = expectation(description: "Ditto has \(expectedStrokeCount) strokes")

        let observer = try ditto.store.registerObserver(
            query: "SELECT * FROM drawings WHERE _id = :id",
            arguments: ["id": coordinator.model.drawingID]
        ) { result in
            guard let item = result.items.first,
                  let strokes = item.value["strokes"] as? [String: Any],
                  strokes.count == expectedStrokeCount else { return }
            dittoExp.fulfill()
        }

        coordinator.canvasViewDrawingDidChange(canvasView)
        await fulfillment(of: [dittoExp], timeout: timeout)
        observer.cancel()

        // Wait for the coordinator's model to reflect the committed state.
        // The model updates via the coordinator's observer (handlerWithSignalNext),
        // which delivers after the Ditto commit.
        if coordinator.model.strokeMap.count != expectedStrokeCount {
            let modelExp = expectation(description: "Model has \(expectedStrokeCount) strokes")
            coordinator.onModelDidUpdate = { [weak self] in
                guard let self, self.coordinator.model.strokeMap.count == expectedStrokeCount else { return }
                modelExp.fulfill()
                self.coordinator.onModelDidUpdate = nil
            }
            await fulfillment(of: [modelExp], timeout: timeout)
        }
    }

    // MARK: - Outbound Sync Tests

    func testNewStrokesSyncToDitto() async throws {
        let stroke = makeStroke(at: CGPoint(x: 10, y: 10), creationDate: Date(timeIntervalSince1970: 1000))
        canvasView.drawing = PKDrawing(strokes: [stroke])

        try await triggerSyncAndWait(expectedStrokeCount: 1)

        let map = try await queryStrokesMap()
        XCTAssertEqual(map.count, 1)
    }

    func testMultipleStrokesSyncInBatch() async throws {
        let stroke1 = makeStroke(at: CGPoint(x: 10, y: 10), creationDate: Date(timeIntervalSince1970: 1000))
        let stroke2 = makeStroke(at: CGPoint(x: 50, y: 50), creationDate: Date(timeIntervalSince1970: 2000))
        let stroke3 = makeStroke(at: CGPoint(x: 90, y: 90), creationDate: Date(timeIntervalSince1970: 3000))
        canvasView.drawing = PKDrawing(strokes: [stroke1, stroke2, stroke3])

        try await triggerSyncAndWait(expectedStrokeCount: 3)

        let map = try await queryStrokesMap()
        XCTAssertEqual(map.count, 3)
    }

    func testRemovedStrokesUnsetFromDitto() async throws {
        let stroke1 = makeStroke(at: CGPoint(x: 10, y: 10), creationDate: Date(timeIntervalSince1970: 1000))
        let stroke2 = makeStroke(at: CGPoint(x: 50, y: 50), creationDate: Date(timeIntervalSince1970: 2000))

        canvasView.drawing = PKDrawing(strokes: [stroke1, stroke2])
        try await triggerSyncAndWait(expectedStrokeCount: 2)

        canvasView.drawing = PKDrawing(strokes: [stroke2])
        try await triggerSyncAndWait(expectedStrokeCount: 1)

        let map = try await queryStrokesMap()
        XCTAssertEqual(map.count, 1)
    }

    func testMixedInsertAndRemoveInSingleSync() async throws {
        let stroke1 = makeStroke(at: CGPoint(x: 10, y: 10), creationDate: Date(timeIntervalSince1970: 1000))
        let stroke2 = makeStroke(at: CGPoint(x: 50, y: 50), creationDate: Date(timeIntervalSince1970: 2000))

        canvasView.drawing = PKDrawing(strokes: [stroke1, stroke2])
        try await triggerSyncAndWait(expectedStrokeCount: 2)

        let stroke3 = makeStroke(at: CGPoint(x: 90, y: 90), creationDate: Date(timeIntervalSince1970: 3000))
        canvasView.drawing = PKDrawing(strokes: [stroke2, stroke3])
        try await triggerSyncAndWait(expectedStrokeCount: 2)

        let map = try await queryStrokesMap()
        XCTAssertEqual(map.count, 2)
    }

    // MARK: - Inbound Sync Tests

    func testObserverUpdatesModelOnRemoteInsert() async throws {
        let stroke1 = makeStroke(at: CGPoint(x: 10, y: 10), creationDate: Date(timeIntervalSince1970: 1000))
        canvasView.drawing = PKDrawing(strokes: [stroke1])
        try await triggerSyncAndWait(expectedStrokeCount: 1)

        // Simulate a remote peer inserting a stroke by writing directly to Ditto
        let remoteStroke = makeStroke(at: CGPoint(x: 200, y: 200), creationDate: Date(timeIntervalSince1970: 5000))
        guard let remoteJSON = DittoStrokeModel.encode(remoteStroke) else {
            XCTFail("Failed to encode remote stroke")
            return
        }
        let remoteKey = DittoStrokeModel.generateKey(for: remoteStroke.path.creationDate)
        let doc: [String: Any] = ["_id": coordinator.model.drawingID, "strokes": [remoteKey: remoteJSON]]

        let exp = expectation(description: "Model has 2 strokes")
        coordinator.onModelDidUpdate = { [weak self] in
            guard let self, self.coordinator.model.strokeMap.count == 2 else { return }
            exp.fulfill()
            self.coordinator.onModelDidUpdate = nil
        }

        try await ditto.store.execute(
            query: "INSERT INTO drawings VALUES (:doc) ON ID CONFLICT DO MERGE",
            arguments: ["doc": doc]
        )

        await fulfillment(of: [exp], timeout: 5.0)
    }

    // MARK: - Modified Stroke Tests

    func testModifiedStrokeSyncsToDitto() async throws {
        let date = Date(timeIntervalSince1970: 1000)
        let stroke = makeStroke(at: CGPoint(x: 10, y: 10), creationDate: date)
        canvasView.drawing = PKDrawing(strokes: [stroke])
        try await triggerSyncAndWait(expectedStrokeCount: 1)

        // Apply a mask (simulating bitmap eraser) and sync again
        let mask = UIBezierPath(rect: CGRect(x: 0, y: 0, width: 50, height: 50))
        let maskedStroke = PKStroke(ink: stroke.ink, path: stroke.path, transform: stroke.transform, mask: mask)
        canvasView.drawing = PKDrawing(strokes: [maskedStroke])

        let exp = expectation(description: "Model updated with masked stroke")
        coordinator.onModelDidUpdate = { [weak self] in
            guard let self else { return }
            if let key = self.coordinator.model.creationDateToKey[date],
               let encoded = self.coordinator.model.strokeMap[key] {
                let decoded = DittoStrokeModel.decodeGroup(from: encoded)
                if decoded.first?.mask != nil {
                    exp.fulfill()
                    self.coordinator.onModelDidUpdate = nil
                }
            }
        }
        coordinator.canvasViewDrawingDidChange(canvasView)
        await fulfillment(of: [exp], timeout: 5.0)
    }

    func testModifiedStrokeFromRemoteUpdatesLocal() async throws {
        let date = Date(timeIntervalSince1970: 1000)
        let stroke = makeStroke(at: CGPoint(x: 10, y: 10), creationDate: date)
        canvasView.drawing = PKDrawing(strokes: [stroke])
        try await triggerSyncAndWait(expectedStrokeCount: 1)

        // Simulate a remote peer applying a bitmap eraser
        let mask = UIBezierPath(rect: CGRect(x: 0, y: 0, width: 50, height: 50))
        let maskedStroke = PKStroke(ink: stroke.ink, path: stroke.path, transform: stroke.transform, mask: mask)
        guard let maskedEncoded = DittoStrokeModel.encode(maskedStroke) else {
            XCTFail("Failed to encode masked stroke")
            return
        }
        let key = coordinator.model.creationDateToKey[date]!
        let doc: [String: Any] = ["_id": coordinator.model.drawingID, "strokes": [key: maskedEncoded]]

        let exp = expectation(description: "Model updated with remote masked stroke")
        coordinator.onModelDidUpdate = { [weak self] in
            guard let self else { return }
            if let encoded = self.coordinator.model.strokeMap[key] {
                let decoded = DittoStrokeModel.decodeGroup(from: encoded)
                if decoded.first?.mask != nil {
                    exp.fulfill()
                    self.coordinator.onModelDidUpdate = nil
                }
            }
        }

        try await ditto.store.execute(
            query: "INSERT INTO drawings VALUES (:doc) ON ID CONFLICT DO UPDATE",
            arguments: ["doc": doc]
        )

        await fulfillment(of: [exp], timeout: 5.0)
        XCTAssertNotNil(coordinator.model.groupFingerprints[key])
    }

    func testMixedInsertUpdateAndRemove() async throws {
        let dateA = Date(timeIntervalSince1970: 1000)
        let dateB = Date(timeIntervalSince1970: 2000)
        let strokeA = makeStroke(at: CGPoint(x: 10, y: 10), creationDate: dateA)
        let strokeB = makeStroke(at: CGPoint(x: 50, y: 50), creationDate: dateB)
        canvasView.drawing = PKDrawing(strokes: [strokeA, strokeB])
        try await triggerSyncAndWait(expectedStrokeCount: 2)

        let keyA = coordinator.model.creationDateToKey[dateA]!
        let keyB = coordinator.model.creationDateToKey[dateB]!

        // Modify A (add mask), remove B, add C
        let mask = UIBezierPath(rect: CGRect(x: 0, y: 0, width: 50, height: 50))
        let maskedA = PKStroke(ink: strokeA.ink, path: strokeA.path, transform: strokeA.transform, mask: mask)
        let dateC = Date(timeIntervalSince1970: 3000)
        let strokeC = makeStroke(at: CGPoint(x: 90, y: 90), creationDate: dateC)
        canvasView.drawing = PKDrawing(strokes: [maskedA, strokeC])

        let exp = expectation(description: "Model has mixed changes applied")
        coordinator.onModelDidUpdate = { [weak self] in
            guard let self else { return }
            let model = self.coordinator.model
            if model.strokeMap.count == 2 && model.strokeMap[keyB] == nil {
                exp.fulfill()
                self.coordinator.onModelDidUpdate = nil
            }
        }
        coordinator.canvasViewDrawingDidChange(canvasView)
        await fulfillment(of: [exp], timeout: 5.0)

        // Verify A has a mask in Ditto
        let dittoMap = try await queryStrokesMap()
        if let encodedA = dittoMap[keyA] as? String {
            let decodedA = DittoStrokeModel.decodeGroup(from: encodedA)
            XCTAssertFalse(decodedA.isEmpty, "Stroke A should decode successfully")
            XCTAssertNotNil(decodedA.first?.mask, "Stroke A should have a mask after modification")
        } else {
            XCTFail("Stroke A not found in Ditto")
        }
    }

    // MARK: - Round-Trip Tests

    func testFullRoundTrip() async throws {
        let stroke1 = makeStroke(at: CGPoint(x: 10, y: 10), creationDate: Date(timeIntervalSince1970: 1000))
        let stroke2 = makeStroke(at: CGPoint(x: 50, y: 50), creationDate: Date(timeIntervalSince1970: 2000))
        canvasView.drawing = PKDrawing(strokes: [stroke1, stroke2])
        try await triggerSyncAndWait(expectedStrokeCount: 2)

        XCTAssertEqual(coordinator.model.drawing().strokes.count, 2)

        canvasView.drawing = PKDrawing(strokes: [stroke2])
        try await triggerSyncAndWait(expectedStrokeCount: 1)

        XCTAssertEqual(coordinator.model.drawing().strokes.count, 1)
    }

    // MARK: - Per-Drawing Coordinator Isolation Tests

    func testNewCoordinatorStartsWithCleanState() async throws {
        let stroke = makeStroke(at: CGPoint(x: 10, y: 10), creationDate: Date(timeIntervalSince1970: 1000))
        canvasView.drawing = PKDrawing(strokes: [stroke])
        try await triggerSyncAndWait(expectedStrokeCount: 1)

        let parent2 = DrawingCanvasView(drawing: .constant(PKDrawing()), toolPicker: .constant(nil), drawingID: "2")
        let coordinator2 = DrawingSyncCoordinator(parent2, ditto: ditto, syncDebounceNanoseconds: 0, drawingID: "2")

        XCTAssertEqual(coordinator2.model.drawingID, "2")
        XCTAssertTrue(coordinator2.model.strokeMap.isEmpty)
        XCTAssertTrue(coordinator2.model.creationDateToKey.isEmpty)
    }

    func testNewCoordinatorReceivesExistingDrawingStrokes() async throws {
        let stroke = makeStroke(at: CGPoint(x: 42, y: 42), creationDate: Date(timeIntervalSince1970: 1000))
        guard let encoded = DittoStrokeModel.encode(stroke) else {
            XCTFail("Failed to encode stroke")
            return
        }
        let key = DittoStrokeModel.generateKey(for: Date(timeIntervalSince1970: 1000))
        let doc: [String: Any] = ["_id": "2", "strokes": [key: encoded]]
        try await ditto.store.execute(
            query: "INSERT INTO drawings VALUES (:doc) ON ID CONFLICT DO MERGE",
            arguments: ["doc": doc]
        )

        let parent2 = DrawingCanvasView(drawing: .constant(PKDrawing()), toolPicker: .constant(nil), drawingID: "2")
        let coordinator2 = DrawingSyncCoordinator(parent2, ditto: ditto, syncDebounceNanoseconds: 0, drawingID: "2")

        let exp = expectation(description: "Coordinator 2 model updated")
        coordinator2.onModelDidUpdate = {
            if coordinator2.model.strokeMap.count == 1 {
                exp.fulfill()
                coordinator2.onModelDidUpdate = nil
            }
        }
        await fulfillment(of: [exp], timeout: 5.0)

        XCTAssertEqual(coordinator2.model.drawingID, "2")
        XCTAssertEqual(coordinator2.model.strokeMap.count, 1)
    }
}
