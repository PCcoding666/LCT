import Foundation

/// Supported source languages for speech recognition
enum SourceLanguage: String, Codable, CaseIterable, Identifiable {
    case english = "en-US"
    case englishUK = "en-GB"
    case chinese = "zh-CN"
    case chineseTW = "zh-TW"
    case japanese = "ja-JP"
    case korean = "ko-KR"
    case spanish = "es-ES"
    case french = "fr-FR"
    case german = "de-DE"
    case russian = "ru-RU"
    case portuguese = "pt-BR"
    case italian = "it-IT"
    case arabic = "ar-SA"
    case hindi = "hi-IN"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .english: return "English (US)"
        case .englishUK: return "English (UK)"
        case .chinese: return "Chinese (Simplified)"
        case .chineseTW: return "Chinese (Traditional)"
        case .japanese: return "Japanese"
        case .korean: return "Korean"
        case .spanish: return "Spanish"
        case .french: return "French"
        case .german: return "German"
        case .russian: return "Russian"
        case .portuguese: return "Portuguese (Brazil)"
        case .italian: return "Italian"
        case .arabic: return "Arabic"
        case .hindi: return "Hindi"
        }
    }

    var locale: Locale {
        Locale(identifier: rawValue)
    }

    /// ISO 639-1 language code for TranslateGemma
    var isoCode: String {
        switch self {
        case .english, .englishUK: return "en"
        case .chinese, .chineseTW: return "zh"
        case .japanese: return "ja"
        case .korean: return "ko"
        case .spanish: return "es"
        case .french: return "fr"
        case .german: return "de"
        case .russian: return "ru"
        case .portuguese: return "pt"
        case .italian: return "it"
        case .arabic: return "ar"
        case .hindi: return "hi"
        }
    }
}
