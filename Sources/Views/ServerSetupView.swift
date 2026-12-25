import SwiftUI

struct ServerSetupView: View {
    @Environment(AppState.self) private var appState
    @State private var attempt = UUID()
    @State private var pairing: Pairing?
    @State private var account: String?
    @State private var exchanging = false
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 32) {
            Wordmark(size: 72)
                .padding(.bottom, 24)
            if let error = appState.storageError {
                Text(error)
                Button("Try Again") { Task { await appState.restoreAccount() } }
                    .tvButtonStyle(TVPillButtonStyle(isPrimary: true))
            } else if let failure {
                Text(failure)
                Button("Try Again", action: restart).tvButtonStyle(TVPillButtonStyle(isPrimary: true))
            } else if exchanging {
                ProgressView("Signing in…")
            } else if let account, let pairing {
                Text("Sign in as \(account)?").font(.tv(.title2, weight: .bold))
                Text("Continue only if you approved this device.").foregroundStyle(TVStyle.textSecondary)
                HStack(spacing: 36) {
                    Button("Continue") {
                        guard !exchanging else { return }
                        guard pairing.expiresAt > .now else { expire(); return }
                        self.pairing = nil
                        exchanging = true
                        Task {
                            do {
                                let grant = try await appState.client.exchange(pairing)
                                try await appState.pair(PairedAccount(name: account, grant: grant))
                            } catch {
                                failure = (error as? SeikaiClientError)?.localizedDescription ?? "Couldn’t finish signing in. Pair again with a new code."
                            }
                            exchanging = false
                        }
                    }
                    .tvButtonStyle(TVPillButtonStyle(isPrimary: true))
                    Button("Not Me", action: restart).tvButtonStyle(TVPillButtonStyle())
                }
            } else if pairing?.demo == true, SeikaiClient.origin?.scheme == "http" {
                ProgressView("Preparing the offline demo…")
                Text("No phone needed. Choose Continue when Replay Viewer appears.")
                    .foregroundStyle(TVStyle.textSecondary)
            } else if let pairing {
                Text("On your phone, open").foregroundStyle(TVStyle.textSecondary)
                Text(verbatim: pairing.verificationUrl).font(.tv(.title2, weight: .bold))
                Text("Sign in with your passkey and enter this code.").foregroundStyle(TVStyle.textSecondary)
                Text(verbatim: pairing.code)
                    .font(.system(size: 72, weight: .semibold, design: .monospaced)).tracking(12)
                    .accessibilityIdentifier("pairing.code")
                    .padding(.horizontal, 46).padding(.vertical, 22)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 26))
                Button("Get a New Code", action: restart).tvButtonStyle(TVPillButtonStyle())
            } else {
                ProgressView("Getting a pairing code…")
            }
        }
        .frame(maxWidth: 1200)
        .multilineTextAlignment(.center)
        .task(id: attempt) { if appState.storageError == nil { await requestApproval() } }
        .onChange(of: appState.storageError) { _, error in
            if error == nil, !appState.isConnected { restart() }
        }
    }

    private func restart() {
        pairing = nil
        account = nil
        failure = nil
        attempt = UUID()
    }

    private func expire() {
        pairing = nil
        account = nil
        failure = "This code expired. Get a new code to sign in."
    }

    private func requestApproval() async {
        let client = appState.client
        do {
            let challenge = try await client.pair()
            try Task.checkCancellation()
            pairing = challenge
            while challenge.expiresAt > Date() {
                try await Task.sleep(for: .seconds(max(5, challenge.interval)))
                if exchanging { return }
                guard challenge.expiresAt > .now else { expire(); return }
                if account == nil {
                    let name = try await client.poll(challenge)
                    try Task.checkCancellation()
                    account = name
                }
            }
            expire()
        } catch {
            guard !Task.isCancelled else { return }
            pairing = nil
            account = nil
            failure = SeikaiClientError.viewerMessage(for: error, host: client.host)
        }
    }
}
