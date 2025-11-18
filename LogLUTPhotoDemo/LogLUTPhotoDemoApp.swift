import SwiftUI

@main
struct LogLUTPhotoDemoApp: App {
    @StateObject private var lutManager = LUTManager()
    @StateObject private var captureManager = CaptureManager()
    @StateObject private var pipelineViewModel = PipelineViewModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(lutManager)
                .environmentObject(captureManager)
                .environmentObject(pipelineViewModel)
        }
    }
}
