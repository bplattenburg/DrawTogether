//
//  DittoManager.swift
//  DrawTogether
//
//  Created by Brian Plattenburg on 9/26/25.
//

import Foundation
import DittoSwift

final class DittoManager {
    private static var _sharedInstance: DittoManager?
    private static var sharedInstanceInitializationTask: Task<DittoManager, Error>?

    static var shared: DittoManager {
        guard let _sharedInstance else {
            fatalError("DittoManager.shared accessed before DittoManager.initializeSharedInstance() completed")
        }
        return _sharedInstance
    }

    static func initializeSharedInstance() async throws {
        if let sharedInstanceInitializationTask {
            _ = try await sharedInstanceInitializationTask.value
            return
        }
        let task = Task { try await DittoManager() }
        sharedInstanceInitializationTask = task
        _sharedInstance = try await task.value
    }

    let ditto: Ditto

    private init() async throws {
        let serverURL = URL(string: Env.DITTO_SERVER_URL)!
        let config = DittoConfig(databaseID: Env.DITTO_DATABASE_ID, connect: .server(url: serverURL))
        let ditto = try await Ditto.open(config: config)

        ditto.auth?.expirationHandler = { ditto, _ in
            ditto.auth?.login(token: Env.DITTO_PLAYGROUND_TOKEN, provider: .development) { _, error in
                if let error {
                    NSLog("Ditto auth failed: %@", "\(error)")
                }
            }
        }

        try ditto.sync.registerSubscription(query: "SELECT * FROM drawings")
        try ditto.sync.start()
        self.ditto = ditto
    }
}
