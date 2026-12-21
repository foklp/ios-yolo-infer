import SwiftUI
import UIKit

/// 统一品牌信息：界面标题与日志 TAG。
enum CoreSightInfo {
    static let name = "核视 CoreSight"
    static let appTitle = "核视 · 推理端"
    static let subtitle = "CoreSight Infer"
    static let navTitle = "核视 · 推理端"
    static let logTag = "CoreSight"
}

@main
struct CoreSightApp: App {
    @StateObject private var viewModel = ServerViewModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView(vm: viewModel)
                .onAppear {
                    // iPhone 作为推理端必须前台常亮，后台会被系统挂起。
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
