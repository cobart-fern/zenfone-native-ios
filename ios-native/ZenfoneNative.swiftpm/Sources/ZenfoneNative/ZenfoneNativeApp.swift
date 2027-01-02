import SwiftUI
import UIKit

@main
struct ZenfoneNativeApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .statusBarHidden(true)
                // Hide home indicator / system overlays until swiped.
                .persistentSystemOverlays(.hidden)
                // First edge swipe goes to the app (touch drag),
                // only the second triggers the system gesture.
                // iOS 16+; no-op value-wise beyond deferral.
                .defersSystemGestures(on: .all)
                .onAppear {
                    UIApplication.shared.isIdleTimerDisabled = true
                }
        }
    }
}
