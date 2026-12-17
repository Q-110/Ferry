import FerryKit
import PhotosUI
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct DashboardView: View {
    @ObservedObject var store: AppStore
    @ObservedObject private var coordinator: TransferCoordinator

    @State private var showSettings = false
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var showClipboardHistory = false
    @State private var selectedPhotos: [PhotosPickerItem] = []
    @State private var previewURL: URL?

    init(store: AppStore) {
        self.store = store
        _coordinator = ObservedObject(wrappedValue: store.coordinator)
    }

    var body: some View {
        NavigationStack {
            dashboardList
        }
    }

    private var dashboardList: some View {
        List {
            connectionSection
            messageSection
            windowsClipboardSection
            sendSection
            transfersSection
            inboxSectionIfNeeded
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Ferry")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("设置")
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(store: store)
        }
        .sheet(isPresented: $showClipboardHistory) {
            ClipboardHistoryView(store: store)
        }
        .photosPicker(
            isPresented: $showPhotos,
            selection: $selectedPhotos,
            maxSelectionCount: 20,
            selectionBehavior: .default,
            matching: .any(of: [.images, .videos]),
            preferredItemEncoding: .current
        )
        .onChange(of: selectedPhotos) { _, items in
            handlePhotoSelection(items)
        }
        .fileImporter(
            isPresented: $showFiles,
            allowedContentTypes: [.data],
            allowsMultipleSelection: true
        ) { result in
            handleFileSelection(result)
        }
        .quickLookPreview($previewURL)
    }

    @ViewBuilder
    private var messageSection: some View {
        if let message = store.operationMessage {
            Section {
                Text(message)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var windowsClipboardSection: some View {
        Section {
            if let clipboard = store.windowsClipboard {
                clipboardRow(clipboard)
            }
            if !store.windowsClipboardHistory.isEmpty {
                Button {
                    showClipboardHistory = true
                } label: {
                    Label("最近复制", systemImage: "clock.arrow.circlepath")
                }
            }
        } header: {
            Label("Windows 剪贴板", systemImage: "doc.on.clipboard")
        } footer: {
            if store.windowsClipboard == nil {
                Text("Windows 端复制文本或图片后，可在这里手动复制到 iPhone")
            }
        }
    }

    @ViewBuilder
    private var transfersSection: some View {
        if !visibleTransfers.isEmpty {
            Section("传输") {
                ForEach(visibleTransfers) { transfer in
                    TransferRow(
                        transfer: transfer,
                        progress: coordinator.progress[transfer.id] ?? 0,
                        onRetry: {
                            Task {
                                await store.retryTransfer(transfer.id)
                            }
                        },
                        onCancel: {
                            Task {
                                await store.cancelTransfer(transfer.id)
                            }
                        }
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var inboxSectionIfNeeded: some View {
        if !store.inboxItems.isEmpty {
            inboxSection
        }
    }

    private func handlePhotoSelection(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else {
            return
        }
        selectedPhotos = []
        Task {
            await store.sendPhotoItems(items)
        }
    }

    private func handleFileSelection(_ result: Result<[URL], Error>) {
        switch result {
        case let .success(urls):
            Task {
                await store.sendFileURLs(urls)
            }
        case let .failure(error):
            store.report(error)
        }
    }

    private var connectionSection: some View {
        Section {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(statusColor.opacity(0.18))
                        .frame(width: 36, height: 36)
                    Image(systemName: "desktopcomputer")
                        .foregroundStyle(statusColor)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.serverName.isEmpty ? "Windows" : store.serverName)
                        .font(.headline)
                    Label(pathLabel, systemImage: statusIcon)
                        .font(.subheadline)
                        .foregroundStyle(statusColor)
                }
                Spacer()
                Button {
                    Task {
                        await store.refreshPath()
                        await store.refreshFiles()
                        await store.refreshWindowsClipboard()
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("刷新连接")
            }
        } header: {
            Label("连接", systemImage: "antenna.radiowaves.left.and.right")
        }
    }

    private var sendSection: some View {
        Section {
            PasteControlView(isEnabled: !store.isSendingInput) { providers in
                Task {
                    await store.sendClipboard(providers: providers)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .disabled(store.isSendingInput)

            Button {
                showPhotos = true
            } label: {
                Label("照片或视频", systemImage: "photo.on.rectangle")
            }
            .disabled(store.isSendingInput)

            Button {
                showFiles = true
            } label: {
                Label("文件", systemImage: "folder")
            }
            .disabled(store.isSendingInput)

            if store.isSendingClipboard || store.isSendingFiles {
                ProgressView()
            }
        } header: {
            Label("发送到 Windows", systemImage: "paperplane")
        } footer: {
            Text("系统限制剪贴板只能在点击粘贴后读取")
        }
    }

    private var inboxSection: some View {
        Section("收件箱") {
            ForEach(store.inboxItems, id: \.self) { url in
                inboxRow(url)
            }
        }
    }

    private func clipboardRow(_ snapshot: ClipboardSnapshot) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(clipboardSummary(snapshot))
                Text(snapshot.createdAtUtc.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if store.isApplyingClipboard {
                ProgressView()
            } else {
                Button("写入剪贴板") {
                    Task {
                        await store.applyWindowsClipboard()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.isSendingInput)
            }
        }
    }

    private func inboxRow(_ url: URL) -> some View {
        HStack {
            Button {
                previewURL = url
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(url.lastPathComponent)
                        .lineLimit(1)
                    Text(fileSize(url))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)

            Spacer()

            Menu {
                Button("预览") {
                    previewURL = url
                }
                ShareLink(item: url) {
                    Label("导出", systemImage: "square.and.arrow.up")
                }
                if isImageOrVideo(url) {
                    Button("保存到照片") {
                        Task {
                            await store.saveInboxItemToPhotos(url)
                        }
                    }
                }
                Button("删除", role: .destructive) {
                    store.deleteInboxItem(url)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityLabel("文件操作")
        }
    }

    private var visibleTransfers: [FileTransfer] {
        coordinator.transfers.filter {
            $0.state != .completed && $0.state != .canceled
        }
    }

    private var statusColor: Color {
        switch store.phase {
        case .online:
            switch store.pathInfo?.kind {
            case .direct:
                return .green
            case .derp, .peerRelay:
                return .orange
            case .unknown, nil:
                return .yellow
            }
        case .connecting:
            return .yellow
        case .offline:
            return .red
        case .unpaired:
            return .gray
        }
    }

    private var statusIcon: String {
        switch store.phase {
        case .online:
            switch store.pathInfo?.kind {
            case .direct:
                return "bolt.horizontal.circle"
            case .derp, .peerRelay:
                return "arrow.triangle.branch"
            case .unknown, nil:
                return "questionmark.circle"
            }
        case .connecting:
            return "clock"
        case .offline:
            return "wifi.slash"
        case .unpaired:
            return "link.badge.plus"
        }
    }

    private var pathLabel: String {
        switch store.phase {
        case .connecting:
            return "连接中"
        case .offline:
            return "未连接"
        case .unpaired:
            return "未配对"
        case .online:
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
            case .unknown, nil:
                return "路径未知"
            }
        }
    }

    private func clipboardSummary(_ snapshot: ClipboardSnapshot) -> String {
        if let name = snapshot.sourceFileName, !name.isEmpty {
            return name
        }
        let types = Set(snapshot.representations.map(\.mediaType))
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

    private func fileSize(_ url: URL) -> String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }

    private func isImageOrVideo(_ url: URL) -> Bool {
        let type = FileStagingService.resolveMediaType(fileName: url.lastPathComponent)
        return type.hasPrefix("image/") || type.hasPrefix("video/")
    }
}
