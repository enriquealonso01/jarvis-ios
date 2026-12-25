import SwiftUI

@main
struct JarvisWatchApp: App {
    /// PushKit, CallKit and notification taps all arrive on a delegate object, as on the phone.
    @WKApplicationDelegateAdaptor(WatchAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}

/// The Watch's root. A call it is ringing, or has taken, holds the screen; otherwise the stack.
struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        @Bindable var model = WatchModel.shared
        Group {
            if WatchCallCenter.shared.tracked?.adopted == false {
                CallView()
            } else {
                NavigationStack(path: $model.stack) {
                    HomeView()
                        .navigationDestination(for: Screen.self) { screen in
                            switch screen {
                            case .requests: RequestsView()
                            case .request(let id): RequestView(requestID: id)
                            case .note: NoteView()
                            case .chat: ChatView()
                            case .call: CallView()
                            case .settings: SettingsView()
                            }
                        }
                }
            }
        }
        .onOpenURL { url in model.open(WatchDeepLink(url: url), from: "widget url=\(url.host ?? "")") }
        .onChange(of: scenePhase, initial: true) {
            switch scenePhase {
            case .active: model.becameActive()
            case .background: model.wentBackground()
            default: break
            }
        }
    }
}
