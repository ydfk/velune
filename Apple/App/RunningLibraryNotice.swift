import SwiftUI

struct RunningLibraryNotice: View {
    let state: RunningProfileLibraryState
    var body: some View {
        switch state {
        case .unchanged: EmptyView()
        case .updated(_, let name):
            Section {
                Label("配置“\(name)”已有新版本，当前连接继续使用原运行快照。", systemImage: "doc.badge.clock")
                Text("更新不会自动重启连接。需要使用新版本时，请先断开，再重新连接。")
                    .font(.footnote).foregroundStyle(.secondary)
            }.accessibilityIdentifier("running-profile-updated")
        case .removed:
            Section {
                Label("正在使用的配置已从资料库删除，当前连接和运行快照仍然保留。", systemImage: "doc.badge.minus")
                Text("重新连接前，请选择一份有效配置。")
                    .font(.footnote).foregroundStyle(.secondary)
            }.accessibilityIdentifier("running-profile-removed")
        }
    }
}
