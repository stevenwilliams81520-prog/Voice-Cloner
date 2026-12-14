import Foundation

/// The statements the user reads aloud. The text is also given to OmniVoice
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
            Hello, my name is Steven, and this is a recording of my natural speaking voice. \
            I'm reading this short statement so the app can learn how I sound. \
            On a quiet Thursday morning, the fox jumped over a crooked fence, chased a yellow butterfly across the field, \
            and vanished behind the old stone church. Would you believe it? Six thick thistle sticks, a bowl of warm porridge, \
            and a cheerful voice on the phone. I usually speak at an easy, steady pace, sometimes a little faster when I'm excited, \
            and quieter when I'm thinking things through. Thanks for listening, and have a brilliant day.
            """
        case .welsh:
            return """
            Helo, Steven ydw i, a dyma recordiad o fy llais naturiol. \
            Dw i'n darllen y datganiad byr hwn er mwyn i'r ap ddysgu sut dw i'n swnio. \
            Ar fore tawel ym mis Rhagfyr, roedd y gwynt yn chwythu dros y mynydd, \
            a'r defaid yn cysgodi wrth y wal gerrig. Mae'r dref ger y môr yn hyfryd, \
            ac mae'r goleudy'n edrych yn wych yn yr haul. Dw i'n hoffi paned o de, \
            darn o fara brith, a sgwrs dda gyda ffrindiau. \
            Diolch yn fawr am wrando, a mwynhewch eich diwrnod.
            """
        }
    }
}
