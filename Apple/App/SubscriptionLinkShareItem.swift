import CoreTransferable
import UniformTypeIdentifiers

// 只导出纯文本，预览使用本机标题与符号；不提供可能触发远程预览的 URL 表示。
struct SubscriptionLinkShareItem: Transferable {
    let snapshot: SubscriptionLinkSnapshot
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .plainText) { $0.snapshot.content }
            .suggestedFileName("Velune-subscription.txt")
    }
}
struct SubscriptionQRShareItem: Transferable {
    let code: SubscriptionQRCode
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { $0.code.png }
            .suggestedFileName("Velune-subscription.png")
    }
}
