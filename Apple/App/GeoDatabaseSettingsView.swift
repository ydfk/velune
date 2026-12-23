import SwiftUI
import UniformTypeIdentifiers

/// 双端通用 Geo 数据库本机基线管理页：支持镜像一键更新、本地文件导入与缓存清理。
struct GeoDatabaseSettingsView: View {
    @Bindable var model: VeluneAppModel
    @AppStorage("velune.geo.preferSubscriptionURL") private var preferSubscriptionURL = false
    @State private var statuses: [GeoBaselineStatus] = []
    @State private var updating = false
    @State private var updateTask: Task<Void, Never>?
    @State private var statusMessage: String?
    @State private var importingAssetName: String?
    @State private var showingImporter = false

    var body: some View {
        Form {
            Section {
                Toggle("优先使用本地/内置 Geo 基线", isOn: Binding(
                    get: { !preferSubscriptionURL },
                    set: { preferSubscriptionURL = !$0 }
                ))
            } footer: {
                Text("开启后，导入和准备配置时直接复用应用内置或本地缓存的 Geo 数据库，不跟随订阅中的自定义地址每次下载；关闭后将优先尝试订阅配置内声明的 Geo 地址。")
            }

            Section {
                ForEach(statuses) { item in
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.displayName)
                                .font(.body.weight(.medium))
                            Text(subtitle(for: item))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Button("导入文件") {
                            importingAssetName = item.name
                            showingImporter = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(updating)
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("本地 Geo 基线缓存")
            } footer: {
                Text("若订阅配置中的自定义 Geo 地址直连超时，微澜会自动复用本地缓存或切换国内公共镜像，连接代理后可随时更新。")
            }

            Section {
                Button {
                    if updating {
                        updateTask?.cancel()
                    } else {
                        startUpdate()
                    }
                } label: {
                    HStack(spacing: 8) {
                        if updating {
                            ProgressView().controlSize(.small)
                            Text("正在下载更新（点击取消）")
                        } else {
                            Label("一键下载/更新公共 Geo 数据库", systemImage: "arrow.down.circle")
                        }
                    }
                }

                Button("清除本地 Geo 缓存", role: .destructive) {
                    clearCache()
                }
                .disabled(updating || statuses.allSatisfy { !$0.isCached })
            }

            if let statusMessage {
                Section {
                    Text(statusMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Geo 数据库")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear { reloadStatuses() }
        .onDisappear { updateTask?.cancel() }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.data, .item]) { result in
            guard let name = importingAssetName, let store = model.geoBaselineStore else { return }
            importingAssetName = nil
            switch result {
            case .success(let url):
                do {
                    try store.importLocalFile(url, for: name)
                    statusMessage = "已导入并校验本地 \(name) 文件。"
                    reloadStatuses()
                } catch {
                    statusMessage = "导入失败：文件无效或超过 \(Int64(SnapshotResources.maximumFileSize).formatted(.byteCount(style: .binary))) 上限。"
                }
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled {
                    statusMessage = "未能打开所选文件，请重试。"
                }
            }
        }
    }

    private func subtitle(for item: GeoBaselineStatus) -> String {
        guard let bytes = item.byteCount else {
            return "\(item.filename) · 未缓存"
        }
        let sizeText = Int64(bytes).formatted(.byteCount(style: .file))
        let sourceLabel = item.isBundled ? "应用内置" : "本地缓存"
        if let updated = item.updatedAt {
            return "\(item.filename) · \(sourceLabel) · \(sizeText) · \(updated.displayDateTime)"
        }
        return "\(item.filename) · \(sourceLabel) · \(sizeText)"
    }

    private func reloadStatuses() {
        statuses = model.geoBaselineStore?.statusList() ?? GeoBaselineStore.managedAssets.map {
            GeoBaselineStatus(name: $0.name, filename: $0.filename, displayName: $0.displayName, byteCount: nil, updatedAt: nil)
        }
    }

    private func startUpdate() {
        updating = true
        statusMessage = "正在尝试国内可达的公共镜像下载 GeoIP / GeoSite / MMDB…"
        updateTask = Task {
            defer {
                updating = false
                updateTask = nil
                reloadStatuses()
            }
            let summary = await model.downloadPublicGeoBaselines()
            statusMessage = summary
        }
    }

    private func clearCache() {
        do {
            try model.geoBaselineStore?.removeAllCached()
            statusMessage = "已清除本地 Geo 基线缓存。"
            reloadStatuses()
        } catch {
            statusMessage = "清除缓存时出错，请稍后重试。"
        }
    }
}
