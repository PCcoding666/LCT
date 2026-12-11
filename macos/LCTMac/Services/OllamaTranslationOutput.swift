import Foundation

/// Parses the content field of one Ollama reply. A caption can be revised when
/// the model emits a stray closing tag between a first answer and a second one.
struct OllamaTranslationOutput {
    private static let markers = ["<think>", "</think>", "[thinking]", "[/thinking]"]

    private(set) var text = ""
    private var partialMarker = ""
    private var closingMarkers: [String] = []
    private var awaitingRevision = false

    mutating func append(_ chunk: String) {
        // Match the ASCII delimiters by scalar. A combining mark in the
        // surrounding language must not change whether a delimiter matches.
        for scalar in chunk.unicodeScalars where scalar != "🔤" {
            if !partialMarker.isEmpty {
                let candidate = partialMarker + String(scalar)
                let folded = candidate.lowercased()
                if scalar.isASCII, let marker = Self.markers.first(where: { $0.hasPrefix(folded) }) {
                    if folded == marker {
                        partialMarker = ""
                        consume(marker)
                    } else {
                        partialMarker = candidate
                    }
                    continue
                }
                flushPartialMarker()
            }

            if scalar == "<" || scalar == "[" {
                partialMarker = String(scalar)
            } else {
                appendVisible(scalar)
            }
        }
    }

    /// Flush an undecided prefix as literal text (e.g. a trailing comparison
    /// sign), once the following scalar or the end of the reply rules out a tag.
    mutating func flushPartialMarker() {
        for scalar in partialMarker.unicodeScalars {
            appendVisible(scalar)
        }
        partialMarker = ""
    }

    private mutating func consume(_ marker: String) {
        switch marker {
        case "<think>": closingMarkers.append("</think>")
        case "[thinking]": closingMarkers.append("[/thinking]")
        default:
            if closingMarkers.last == marker {
                closingMarkers.removeLast()
            } else if closingMarkers.isEmpty {
                // Keep a valid answer before a trailing close. Replace it only
                // once a new answer actually starts after the delimiter.
                text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                awaitingRevision = true
            }
        }
    }

    private mutating func appendVisible(_ scalar: Unicode.Scalar) {
        guard closingMarkers.isEmpty else { return }
        if awaitingRevision {
            guard !scalar.properties.isWhitespace else { return }
            text = ""
            awaitingRevision = false
        }
        text.unicodeScalars.append(scalar)
    }
}
