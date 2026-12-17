import SwiftUI

struct ShareRootView: View {
    @ObservedObject var model: ShareViewModel
    let onOpenApp: () -> Void
    let onDone: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            switch model.phase {
            case .preparing:
                ProgressView("正在准备")
            case let .sending(completed, total, detail):
                VStack(spacing: 12) {
                    Text("正在发送")
                        .font(.headline)
                    ProgressView(
                        value: Double(completed),
                        total: Double(max(total, 1))
                    )
                    Text(detail)
                        .foregroundStyle(.secondary)
                    Text("\(completed) / \(total)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            case let .sent(count):
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.green)
                Text("已发送 \(count) 项")
                    .font(.headline)
                Button("完成", action: onDone)
                    .buttonStyle(.borderedProminent)
            case let .needsHost(message):
                Image(systemName: "arrow.up.forward.app.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(.orange)
                Text(message)
                    .multilineTextAlignment(.center)
                HStack {
                    Button("关闭", action: onDone)
                        .buttonStyle(.bordered)
                    Button("打开 Ferry", action: onOpenApp)
                        .buttonStyle(.borderedProminent)
                }
            case let .failed(message):
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(.orange)
                Text(message)
                    .multilineTextAlignment(.center)
                Button("关闭", action: onDone)
                    .buttonStyle(.bordered)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            await model.startIfNeeded()
        }
    }
}
