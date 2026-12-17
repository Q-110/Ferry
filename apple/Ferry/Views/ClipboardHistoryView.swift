import FerryKit
import SwiftUI

struct ClipboardHistoryView: View {
    @ObservedObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var showClearConfirmation = false

    var body: some View {
        NavigationStack {
            Group {
                if store.windowsClipboardHistory.isEmpty {
                    ContentUnavailableView(
                        "暂无剪贴板历史",
                        systemImage: "doc.on.clipboard",
                        description: Text("在 Windows 上复制文本后会出现在这里")
                    )
                } else {
                    List {
                        Section {
                            ForEach(store.windowsClipboardHistory) { item in
                                historyRow(item)
                            }
                        } header: {
                            Text("最近 \(store.windowsClipboardHistory.count) 条")
                        } footer: {
                            Text("仅保存在 Windows 端 最多保留最近 10 条")
                        }
                    }
                }
            }
            .navigationTitle("Windows 剪贴板")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !store.windowsClipboardHistory.isEmpty {
                        Button("清空", role: .destructive) {
                            showClearConfirmation = true
                        }
                        .disabled(store.isClearingClipboardHistory)
                    }
                    Button("完成") {
                        dismiss()
                    }
                }
            }
            .confirmationDialog(
                "清空全部剪贴板历史？",
                isPresented: $showClearConfirmation,
                titleVisibility: .visible
            ) {
                Button("清空", role: .destructive) {
                    Task {
                        await store.clearWindowsClipboardHistory()
                    }
                }
                Button("取消", role: .cancel) {
                }
            } message: {
                Text("Windows 端最近的复制记录会全部删除")
            }
        }
    }

    private func historyRow(_ item: ClipboardHistoryItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(summary(item), systemImage: kindIcon(item))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(item.createdAtUtc.formatted(date: .omitted, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(previewText(item))
                .font(.body)
                .lineLimit(3)
                .foregroundStyle(.primary)
            HStack(spacing: 10) {
                Button {
                    Task {
                        await store.applyWindowsClipboardHistoryItem(item)
                    }
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(store.isApplyingClipboard)
                Spacer()
                Button(role: .destructive) {
                    Task {
                        await store.deleteWindowsClipboardHistoryItem(item)
                    }
                } label: {
                    Label("删除", systemImage: "trash")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }

    private func previewText(_ item: ClipboardHistoryItem) -> String {
        if let preview = item.previewText, !preview.isEmpty {
            return preview
        }
        return typeLabel(item)
    }

    private func kindIcon(_ item: ClipboardHistoryItem) -> String {
        let types = Set(item.representations.map(\.mediaType))
        if types.contains("image/png") {
            return "photo"
        }
        if types.contains("text/html") || types.contains("text/rtf") {
            return "doc.richtext"
        }
        return "text.alignleft"
    }

    private func summary(_ item: ClipboardHistoryItem) -> String {
        if let name = item.sourceFileName, !name.isEmpty {
            return name
        }
        let types = Set(item.representations.map(\.mediaType))
        if types.contains("image/png") {
            return "图片"
        }
        if types.contains("text/plain") {
            return "文本"
        }
        if types.contains("text/html") || types.contains("text/rtf") {
            return "富文本"
        }
        return "剪贴板内容"
    }

    private func typeLabel(_ item: ClipboardHistoryItem) -> String {
        let types = Set(item.representations.map(\.mediaType))
        if types.contains("image/png") {
            return "无文本预览（图片）"
        }
        if types.contains("text/html") || types.contains("text/rtf") {
            return "无文本预览（富文本）"
        }
        return "无文本预览"
    }
}
