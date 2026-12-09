//
//  DrawingListProvider.swift
//  DrawTogether
//
//  Created by Brian Plattenburg on 3/30/26.
//

import Foundation
import DittoSwift

struct DrawingInfo: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
}

@MainActor
class DrawingListProvider: ObservableObject {
    @Published var drawings: [DrawingInfo] = []

    private let ditto: Ditto
    private var observer: DittoStoreObserver?
    private var drawingListUpdateConsumerTask: Task<Void, Never>?

    init(ditto: Ditto = DittoManager.shared.ditto) {
        self.ditto = ditto

        let (updates, continuation) = AsyncStream<[DrawingInfo]>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )

        do {
            observer = try ditto.store.registerObserver(
                query: "SELECT _id, name FROM drawings"
            ) { @Sendable result in
                let infos = result.items.compactMap { item -> DrawingInfo? in
                    defer { item.dematerialize() }
                    guard let id = item.value["_id"] as? String else { return nil }
                    let name = item.value["name"] as? String ?? "Untitled (\(id.prefix(4)))"
                    return DrawingInfo(id: id, name: name)
                }
                continuation.yield(infos)
            }
        } catch {
            NSLog("DrawingListProvider: Failed to register observer: %@", "\(error)")
        }

        continuation.onTermination = { [weak observer] _ in observer?.cancel() }

        drawingListUpdateConsumerTask = Task { @MainActor [weak self] in
            for await infos in updates {
                self?.drawings = infos
            }
        }
    }

    func createDrawing(name: String) async throws -> String {
        let id = UUID().uuidString
        let doc: [String: Any] = ["_id": id, "name": name, "strokes": [String: Any]()]
        try await ditto.store.execute(
            query: "INSERT INTO drawings DOCUMENTS (:doc)",
            arguments: ["doc": doc]
        )
        return id
    }

    deinit {
        drawingListUpdateConsumerTask?.cancel()
        observer?.cancel()
    }
}
