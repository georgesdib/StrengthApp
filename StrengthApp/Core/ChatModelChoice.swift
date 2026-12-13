import Foundation

/// Which engine answers training-chat questions: the on-device model or the configured DeepSeek
/// model. The choice affects narration only, never training decisions.
enum ChatModelChoice: String, CaseIterable, Identifiable {
    case onDevice
    case deepSeek

    var id: String { rawValue }

    var title: String {
        switch self {
        case .onDevice: return "On-device"
        case .deepSeek: return "DeepSeek"
        }
    }
}
