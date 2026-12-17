import FerryKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var showUnpairConfirmation = false

    var body: some View {
        NavigationStack {
            Form {
                Section("连接") {
                    LabeledContent("Windows", value: store.serverName.isEmpty ? "—" : store.serverName)
                    LabeledContent("Tailscale", value: pathLabel)
                    Button("刷新连接") {
                        Task {
                            await store.refreshPath()
                            await store.refreshFiles()
                            await store.refreshWindowsClipboard()
                        }
                    }
                }

                Section("通知") {
                    Toggle(
                        "传输完成",
                        isOn: Binding(
                            get: {
                                store.notificationsEnabled
                            },
                            set: { enabled in
                                Task {
                                    await store.setNotificationsEnabled(enabled)
                                }
                            }
                        )
                    )
                }

                Section("系统分享菜单") {
                    Text("在照片或文件的分享页点“更多”并把 Ferry 加入收藏或移到前面 照片和文件需要分别设置")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Button("解除配对", role: .destructive) {
                        showUnpairConfirmation = true
                    }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
            .confirmationDialog(
                "解除与 \(store.serverName) 的配对？",
                isPresented: $showUnpairConfirmation,
                titleVisibility: .visible
            ) {
                Button("解除配对", role: .destructive) {
                    Task {
                        await store.unpair()
                        dismiss()
                    }
                }
                Button("取消", role: .cancel) {
                }
            }
        }
    }

    private var pathLabel: String {
        if store.phase == .connecting {
            return "连接中"
        }
        if store.phase == .offline {
            return "未连接"
        }
        switch store.pathInfo?.kind {
        case .direct:
            return "直连"
        case .derp:
            if let relay = store.pathInfo?.relay {
                return "DERP 中继 · \(relay)"
            }
            return "DERP 中继"
        case .peerRelay:
            return "Peer Relay"
        case .unknown:
            return "路径未知"
        case nil:
            return "未连接"
        }
    }
}
