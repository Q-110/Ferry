import FerryKit
import SwiftUI

struct PairingView: View {
    @ObservedObject var store: AppStore
    @State private var linkText = ""
    @State private var showScanner = false
    @State private var localMessage: String?
    @FocusState private var linkFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Text("Ferry")
                    .font(.largeTitle.weight(.semibold))

                Button {
                    linkFocused = false
                    showScanner = true
                } label: {
                    Label("扫描配对二维码", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                VStack(spacing: 12) {
                    TextField("ferry://pair?...", text: $linkText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .textFieldStyle(.roundedBorder)
                        .focused($linkFocused)

                    Button("连接") {
                        Task {
                            await connect(linkText)
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(linkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if store.phase == .connecting {
                    ProgressView()
                }

                if let message = localMessage ?? store.operationMessage {
                    Text(message)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(24)
            .frame(maxHeight: .infinity, alignment: .top)
            .sheet(isPresented: $showScanner) {
                QRScannerSheet { value in
                    linkText = value
                    Task {
                        await connect(value)
                    }
                }
            }
        }
    }

    @MainActor
    private func connect(_ rawValue: String) async {
        localMessage = nil
        do {
            let link = try PairingLink.parse(rawValue)
            await store.pair(with: link)
        } catch {
            localMessage = error.localizedDescription
        }
    }
}
