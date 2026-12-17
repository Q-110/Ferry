import FerryKit
import SwiftUI

struct TransferRow: View {
    let transfer: FileTransfer
    let progress: Double
    let onRetry: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(transfer.name)
                    .lineLimit(1)
                Spacer()
                Text(directionLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if transfer.state == .uploading || transfer.state == .ready {
                ProgressView(value: min(max(progress, 0), 1))
            }

            HStack {
                Text(stateLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if transfer.state == .uploading || transfer.state == .ready {
                    Text("\(Int((min(max(progress, 0), 1) * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if transfer.state == .failed {
                    Button("重试", action: onRetry)
                        .buttonStyle(.bordered)
                    Button("取消", role: .destructive, action: onCancel)
                        .buttonStyle(.bordered)
                } else {
                    Button("取消", role: .cancel, action: onCancel)
                        .buttonStyle(.borderless)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var directionLabel: String {
        transfer.direction == .toWindows ? "发往 Windows" : "发往 iPhone"
    }

    private var stateLabel: String {
        switch transfer.state {
        case .uploading:
            return "传输中"
        case .ready:
            return "等待传输"
        case .completed:
            return "已完成"
        case .canceled:
            return "已取消"
        case .failed:
            return transfer.error ?? "失败"
        }
    }
}
