import SwiftUI
import WorkerCore

/// 仅用于设备运维：显示自检、连接状态和当前任务，不提供手动任务队列。
struct WorkerStatusView: View {
    @ObservedObject var runtime: WorkerRuntime

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("IPA Worker")
                .font(.title2.bold())
            Text(runtime.statusText)
                .font(.headline)
            Text(runtime.detailText)
                .font(.footnote.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            HStack(spacing: 12) {
                Button("自检") { runtime.refreshSelfCheck() }
                if runtime.isRunning {
                    Button("停止") { runtime.stop() }
                } else {
                    Button("启动") { runtime.start() }
                }
            }
            Spacer()
        }
        .padding(24)
        .onAppear { runtime.refreshSelfCheck() }
    }
}
