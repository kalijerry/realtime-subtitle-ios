import SwiftData
import SwiftUI

@main
struct LiveSubtitleApp: App {
    private let store: Result<DataStore.Opened, Error>

    init() {
        store = Result { try DataStore.open() }
    }

    var body: some Scene {
        WindowGroup {
            switch store {
            case .success(let opened):
                ContentView()
                    .modelContainer(opened.container)
            case .failure(let error):
                StoreErrorView(error: error)
            }
        }
    }
}

/// 数据库打不开时不闪退，也不删除任何数据：说明情况，等修复版本。
struct StoreErrorView: View {
    let error: Error

    var body: some View {
        ContentUnavailableView {
            Label("历史记录暂时打不开", systemImage: "externaldrive.badge.exclamationmark")
        } description: {
            Text("你的记录仍保存在手机里，没有被删除。请不要删除 App，等待下一个版本修复。\n\n\(error.localizedDescription)")
        }
        .preferredColorScheme(.dark)
    }
}

/// 用户可调的显示偏好，用 @AppStorage 持久化。
enum DisplaySettings {
    static let fontSizeKey = "subtitleFontSize"
    static let alignmentKey = "subtitleAlignment"
    static let fadeHistoryKey = "subtitleFadeHistory"

    static let defaultFontSize: Double = 40
    static let fontSizeRange: ClosedRange<Double> = 24...80
}

enum SubtitleAlignment: String, CaseIterable, Identifiable {
    case leading, center

    var id: String { rawValue }

    var title: String {
        switch self {
        case .leading: "左对齐"
        case .center: "居中"
        }
    }

    var horizontal: HorizontalAlignment { self == .leading ? .leading : .center }
    var frame: Alignment { self == .leading ? .leading : .center }
    var text: TextAlignment { self == .leading ? .leading : .center }
}
