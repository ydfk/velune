import Foundation

enum BackupCopy {
    static func progress(_ phase: BackupPhase) -> String {
        switch phase {
        case .encrypting: "正在生成加密备份…"
        case .reading: "正在解密备份…"
        case .restoring: "正在检查并恢复资料…"
        default: "正在读取资料…"
        }
    }
    static func message(_ error: any Error) -> String {
        guard let error = error as? BackupError else { return AppErrorText.message(error) }
        switch error {
        case .authenticationFailed: return "口令不正确，或备份文件已损坏。"
        case .invalidPassphrase: return "请使用至少 12 个字符的备份口令，长度不能超过 1 KiB。"
        case .invalidFile, .invalidArchive: return "备份文件未通过检查，原有资料保持不变。"
        case .unsupportedVersion: return "此备份使用了尚未支持的格式或加密参数，请更新应用后再试。"
        case .limitExceeded: return "资料超过单次备份容量，请减少选择后分批处理。"
        case .invalidSelection: return "请选择要备份或恢复的配置。"
        case .busy: return "另一项备份操作尚未完成，请稍候。"
        case .stalePreview: return "恢复预览已变化，请重新读取备份。"
        case .scopeChanged: return "同步空间已变化。可关闭“加入当前同步空间”先恢复到本机，或重新打开此页面后再确认。"
        case .storage: return "本机数据暂无法保存，请检查可用空间后重试。"
        case .offlineValidationUnavailable: return "此版本尚未提供离线恢复检查，原有资料保持不变。"
        }
    }
}
