//
//  DrawTogetherApp.swift
//  DrawTogether
//
//  Created by Brian Plattenburg on 9/26/25.
//

import SwiftUI

@main
struct DrawTogetherApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}

private struct RootView: View {
    @State private var isDittoInitialized = false

    private var isRunningTests: Bool {
        NSClassFromString("XCTestCase") != nil
    }

    var body: some View {
        Group {
            if isRunningTests {
                EmptyView()
            } else if isDittoInitialized {
                DrawingListView()
            } else {
                ProgressView("Initializing...")
            }
        }
        .task {
            guard !isRunningTests else { return }
            try? await DittoManager.initializeSharedInstance()
            isDittoInitialized = true
        }
    }
}
