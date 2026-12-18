import SwiftUI

struct RootView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        ZStack {
            Theme.canvas.ignoresSafeArea()

            if appState.isConnected {
                MainTabView()
                    .transition(.opacity)
            } else if !appState.didFinishLaunchConnect {
                // Reconnecting to the saved server at launch: no setup form flashing by.
                LaunchView()
                    .transition(.opacity)
            } else {
                ServerSetupView()
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.35), value: appState.isConnected)
        .remoteCover(isPresented: Binding(
            get: { appState.isPlayerPresented },
            set: { if !$0, appState.isPlayerPresented { appState.closePlayer() } }
        )) {
            PlayerView()
                .environment(appState)
        }
    }
}

struct LaunchView: View {
    var body: some View {
        VStack(spacing: 28) {
            BrandMark(size: 96)
            ProgressView()
        }
    }
}

struct BrandMark: View {
    let size: CGFloat

    var body: some View {
        Image("SeikaiMark")
            .resizable()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct Wordmark: View {
    let size: CGFloat

    var body: some View {
        HStack(spacing: size * 0.34) {
            BrandMark(size: size * 1.2)
            Text("Seikai")
                .font(.system(size: size, weight: .bold))
                .tracking(-size * 0.04)
                .foregroundStyle(.white)
        }
    }
}
