import SwiftUI

struct RootView: View {
    @ObservedObject var store: AppStore

    var body: some View {
        Group {
            if store.isPaired {
                DashboardView(store: store)
            } else {
                PairingView(store: store)
            }
        }
        .alert(
            "允许中继",
            isPresented: relayBinding
        ) {
            Button("取消", role: .cancel) {
                store.respondToRelayPrompt(allow: false)
            }
            Button("允许本次中继") {
                store.respondToRelayPrompt(allow: true)
            }
        } message: {
            Text(store.relayPrompt?.message ?? "")
        }
    }

    private var relayBinding: Binding<Bool> {
        Binding(
            get: {
                store.relayPrompt != nil
            },
            set: { _ in
            }
        )
    }
}
