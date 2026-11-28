import SwiftUI

@main
struct BMPCCAutofocusApp: App {
    @StateObject private var controller = FocusController()

    var body: some Scene {
        WindowGroup {
            ContentView(controller: controller)
                .preferredColorScheme(.dark)
                .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        }
    }
}
