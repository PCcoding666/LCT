import Foundation

/// Semantic failures are kept separate from connection failures, so a bad
/// answer never triggers a server restart or a second automatic retry loop.
enum TranslationQualityError: Error, LocalizedError, Equatable {
    case empty
    case sourceEcho
    case termMismatch

    var errorDescription: String? {
        switch self {
        case .empty: return "The model returned an empty translation."
        case .sourceEcho: return "The model repeated the source instead of translating it."
        case .termMismatch: return "The translation conflicts with the source terminology."
        }
    }
}

/// Shared, deterministic checks for the caption pipeline and replay benchmarks.
/// This is a narrow screen for known failures, not a semantic quality score.
struct TranslationQuality {
    let hasRecognizedTerm: Bool
    let issue: TranslationQualityError?
    var isSourceEcho: Bool { issue == .sourceEcho }
    var hasTermMismatch: Bool { issue == .termMismatch }

    static func evaluate(
        source: String, translation: String, context: [String] = [], target: TargetLanguage = .chinese
    ) -> Self {
        Policy(source: source, context: context, target: target).check(translation)
    }

    /// Prepare once per request. Do not repeatedly scan long source text on
    /// the main thread as incremental tokens arrive.
    struct Policy {
        private let echoCandidate: String?
        private let expectsPCL: Bool
        private let expectsACL: Bool

        private static let anatomy: Set<String> = [
            "knee", "knees", "ligament", "ligaments", "tibia", "femur", "cruciate",
            "injury", "injuries", "tear", "torn", "rupture", "surgery", "reconstruction", "rehab", "rehabilitation",
        ]
        private static let technical: Set<String> = [
            "printer", "printing", "driver", "access", "permissions", "rule", "rules", "firewall", "network",
            "library", "cloud", "polycaprolactone",
        ]

        init(source: String, context: [String], target: TargetLanguage) {
            guard target == .chinese, !TextUtils.containsCJK(source) else {
                echoCandidate = nil
                expectsPCL = false
                expectsACL = false
                return
            }
            let words = Self.tokens(source)
            // Preserve digits, names, addresses and lists of acronyms. Ignore
            // case and punctuation when comparing actual English prose.
            let prose = words.filter { $0.first?.isLowercase == true && $0.count > 1 }
            let phrase = words.joined(separator: " ").lowercased()
            echoCandidate = words.count >= 4 && prose.count >= 2 && !source.contains("://") ? phrase : nil

            let posterior = phrase.contains("posterior cruciate ligament")
            let anterior = phrase.contains("anterior cruciate ligament")
            let abbreviations = Set(words.map { $0.lowercased() })
            let knee = !abbreviations.isDisjoint(with: ["pcl", "acl"])
                && abbreviations.isDisjoint(with: Self.technical)
                && (!abbreviations.isDisjoint(with: Self.anatomy) || context.suffix(5).contains { line in
                    Self.tokens(line.lowercased()).contains { Self.anatomy.contains(String($0)) }
                })
            expectsPCL = posterior || (knee && abbreviations.contains("pcl"))
            expectsACL = anterior || (knee && abbreviations.contains("acl"))
        }

        private static func tokens(_ text: String) -> [Substring] {
            text.split { !$0.isLetter && !$0.isNumber }
        }

        var glossary: String {
            var terms: [String] = []
            if expectsPCL { terms.append("PCL = 后交叉韧带") }
            if expectsACL { terms.append("ACL = 前交叉韧带") }
            return terms.isEmpty ? "" : "\nUse these exact terms when translating the current sentence. " + terms.joined(separator: ", ")
        }

        func check(_ translation: String) -> TranslationQuality {
            let text = TextUtils.cleanTranslationOutput(translation)
            let issue: TranslationQualityError?
            if !TextUtils.hasSpeechContent(text) {
                issue = .empty
            } else if let echoCandidate, Self.tokens(text).joined(separator: " ").lowercased() == echoCandidate {
                issue = .sourceEcho
            } else if conflictsWithGlossary(text) {
                issue = .termMismatch
            } else {
                issue = nil
            }
            return TranslationQuality(hasRecognizedTerm: expectsPCL || expectsACL, issue: issue)
        }

        /// Withhold an apparent English echo until it diverges from the
        /// source. A correct translation starting with a name or number can
        /// still stream as soon as the first translated word arrives.
        func shouldHold(_ text: String) -> Bool {
            if let echoCandidate, !TextUtils.containsCJK(text),
               echoCandidate.hasPrefix(Self.tokens(text).joined(separator: " ").lowercased()) {
                return true
            }
            return conflictsWithGlossary(text)
        }

        private func conflictsWithGlossary(_ text: String) -> Bool {
            guard expectsPCL || expectsACL else { return false }
            let normalized = text.uppercased()
                .filter { !$0.isWhitespace }
                .replacingOccurrences(of: "（", with: "(")
                .replacingOccurrences(of: "）", with: ")")
                .replacingOccurrences(of: "韌帶", with: "韧带")
                .replacingOccurrences(of: "後", with: "后")
                .replacingOccurrences(of: "十字交叉", with: "交叉")
                .replacingOccurrences(of: "十字", with: "交叉")
            // When both are discussed, direction by itself is not evidence
            // of an error. Only reject an explicit contradiction.
            if normalized.contains("前交叉韧带(PCL)") || normalized.contains("后交叉韧带(ACL)")
                || normalized.contains("PCL(前交叉韧带)") || normalized.contains("ACL(后交叉韧带)") {
                return true
            }
            if expectsPCL && expectsACL { return false }
            let opposite = expectsPCL ? "前交叉韧带" : "后交叉韧带"
            let otherID = expectsPCL ? "ACL" : "PCL"
            let abbreviations = text.uppercased().split { !$0.isASCII || (!$0.isLetter && !$0.isNumber) }
            return normalized.contains(opposite) || abbreviations.contains(Substring(otherID))
                || ["腘窝韧带", "腘交叉韧带", "腘斜韧带", "后胫腓侧韧带"].contains(where: normalized.contains)
        }
    }
}
