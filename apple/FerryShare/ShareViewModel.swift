import Combine
import FerryKit
import Foundation

@MainActor
final class ShareViewModel: ObservableObject {
    enum Phase: Equatable {
        case preparing
        case sending(completed: Int, total: Int, detail: String)
        case sent(Int)
        case needsHost(String)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .preparing

    private let providers: [NSItemProvider]
    private let fallbackTexts: [String]
    private var started = false

    init(
        providers: [NSItemProvider],
        fallbackTexts: [String]
    ) {
        self.providers = providers
        self.fallbackTexts = fallbackTexts
    }

    func startIfNeeded() async {
        guard !started else {
            return
        }
        started = true
        do {
            guard let container = SharedStaging.containerURL() else {
                phase = .failed("无法访问 Ferry 共享目录")
                return
            }
            let batch = try await ShareStager.stage(
                providers: providers,
                fallbackTexts: fallbackTexts
            )
            let credentials: SharedPairingCredentials?
            do {
                credentials = try SharedCredentialStore.load(
                    containerURL: container
                )
            } catch {
                phase = .needsHost("打开 Ferry 完成配对并发送")
                return
            }
            guard credentials != nil else {
                phase = .needsHost("打开 Ferry 完成配对并发送")
                return
            }
            let total = batch.manifest.items.count
            phase = .sending(
                completed: 0,
                total: total,
                detail: "正在准备"
            )
            let runner = ShareUploadRunner(
                containerURL: container,
                owner: "share-\(UUID().uuidString)"
            ) { [weak self] progress in
                Task { @MainActor [weak self] in
                    self?.apply(progress: progress)
                }
            }
            let result = await runner.processBatch(
                at: batch.batchURL,
                allowRelay: { false }
            )
            apply(result: result, total: total)
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func apply(progress: ShareBatchProgress) {
        let completed = progress.items.filter {
            $0.phase == .completed
        }.count
        let detail: String
        if let active = progress.items.first(where: {
            $0.phase != .completed
        }) {
            switch active.phase {
            case .pending, .creating:
                detail = "正在准备"
            case .uploading:
                detail = "正在发送"
            case .awaitingCompletion:
                detail = "正在确认"
            case .awaitingHost:
                detail = "等待在 Ferry 中继续"
            case .failed:
                detail = active.error ?? "发送失败"
            case .completed:
                detail = "正在发送"
            }
        } else {
            detail = "正在发送"
        }
        phase = .sending(
            completed: completed,
            total: progress.items.count,
            detail: detail
        )
    }

    private func apply(
        result: ShareUploadRunResult,
        total: Int
    ) {
        if result.unauthorized {
            phase = .failed("配对已失效，请打开 Ferry 重新配对")
        } else if result.completed == total
            && result.pending == 0
            && result.failed == 0 {
            phase = .sent(result.completed)
        } else if result.relayDenied {
            phase = .needsHost("需要在 Ferry 中确认中继后继续发送")
        } else if result.busy > 0 {
            phase = .needsHost("Ferry 正在发送，打开 Ferry 查看进度")
        } else if result.failed > 0 {
            phase = .needsHost("部分内容未发送，打开 Ferry 继续")
        } else {
            phase = .needsHost("已保存，打开 Ferry 继续发送")
        }
    }
}
