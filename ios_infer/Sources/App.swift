import SwiftUI
import UIKit

@main
struct YoloInferApp: App {
    @StateObject private var viewModel = ServerViewModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView(vm: viewModel)
                .onAppear {
                    // iPhone 14 Pro 作为推理端必须前台常亮
                    UIApplication.shared.isIdleTimerDisabled = true
                    viewModel.start()
                }
                .onChange(of: scenePhase) { phase in
                    switch phase {
                    case .active:
                        UIApplication.shared.isIdleTimerDisabled = true
                        viewModel.resume()
                    case .background:
                        UIApplication.shared.isIdleTimerDisabled = false
                        viewModel.suspend()
                    default:
                        break
                    }
                }
        }
    }
}
