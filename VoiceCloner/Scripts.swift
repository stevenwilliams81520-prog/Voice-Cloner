import Foundation

/// The statements the user reads aloud (about 10 seconds each: OmniVoice clones
/// best from a 3–10 s reference, and Chatterbox only uses the first ~10 s).
/// The text is also given to OmniVoice
/// as the transcript of the recording, which helps it copy the voice.
enum Statement: String, CaseIterable, Identifiable {
    case english = "en"
    case welsh = "cy"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .english: return "English"
        case .welsh: return "Cymraeg"
        }
    }

    var text: String {
        switch self {
        case .english:
            return """
            Hello, my name is Steven, and this is my natural speaking voice. \
            On a quiet Thursday morning, the fox jumped over a crooked fence and vanished behind the old stone church.
            """
        case .welsh:
            return """
            Helo, Steven ydw i, a dyma fy llais naturiol. \
            Ar fore tawel ym mis Rhagfyr, roedd y gwynt yn chwythu dros y mynydd, \
            a'r defaid yn cysgodi wrth y wal gerrig.
            """
        }
    }
}
