import SwiftUI

struct ShareRootView: View {
    @ObservedObject var model: ShareViewModel
    let onDone: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            switch model.phase {
            case .preparing:
                ProgressView("正在准备")
            case .staged:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.green)
                Text("已加入 Ferry")
                    .font(.headline)
                Text("打开 Ferry 完成发送")
                    .foregroundStyle(.secondary)
                Button("完成", action: onDone)
                    .buttonStyle(.borderedProminent)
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
            await model.stageIfNeeded()
        }
    }
}
