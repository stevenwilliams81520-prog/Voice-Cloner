import Foundation

/// The statements the user reads aloud (about 10 seconds each: OmniVoice clones
/// best from a 3–10 s reference, and Chatterbox only uses the first ~10 s).
/// The text is also given to OmniVoice
/// as the transcript of the recording, which helps it copy the voice.
enum Statement: String, CaseIterable, Identifiable {
    case english = "en"
    case welsh = "cy"
    /// For people who can't read Welsh: an English sentence, then Welsh words
    /// with sounds English doesn't have. The voice is tagged "en-cy".
    case englishWelshSounds = "en-cy"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .english: return "English"
        case .welsh: return "Cymraeg"
        case .englishWelshSounds: return "English + Welsh"
        }
    }

    /// Statements recorded one piece at a time: the English sentence, then each Welsh word.
    /// The pieces are joined into one clip. nil = recorded in one go.
    var parts: [String]? {
        guard self == .englishWelshSounds else { return nil }
        return [Self.mixedEnglish] + sounds.map(\.word)
    }

    private static let mixedEnglish = "Hello, my name is Steven, and this is my natural speaking voice."

    /// The language OmniVoice should default to for voices made from this statement.
    var targetLanguage: String { self == .english ? "en" : "cy" }

    /// Pronunciation help shown under the statement (not part of the transcript).
    struct Sound: Identifiable { let word: String; let ipa: String; let hint: String; var id: String { word } }

    var sounds: [Sound] {
        guard self == .englishWelshSounds else { return [] }
        return [
            Sound(word: "Llan", ipa: "/ɬan/", hint: "ll: tongue on the roof of your mouth for an 'l', then blow air out the sides"),
            Sound(word: "chwarae", ipa: "/ˈχwarai/", hint: "ch: the throaty sound in Scottish 'loch'"),
            Sound(word: "yng Nghymru", ipa: "/əŋ ˈŋ̊əmrɨ/", hint: "ngh: a breathy 'ng'; u: like 'ee' said with the tongue pulled back"),
            Sound(word: "rhaglen", ipa: "/ˈr̥aglɛn/", hint: "rh: a breathy rolled 'r'"),
            Sound(word: "fy nhad", ipa: "/və n̥ad/", hint: "nh: a breathy 'n'"),
        ]
    }

    var text: String {
        switch self {
        case .english:
            return """
            Hello, my name is Steven, and this is my natural speaking voice. \
            On a quiet Thursday morning, the fox jumped over a crooked fence and vanished behind the old stone church.
            """
        case .englishWelshSounds:
            return Self.mixedEnglish + " " + sounds.map(\.word).joined(separator: ", ") + "."
        case .welsh:
            return """
            Helo, Steven ydw i, a dyma fy llais naturiol. \
            Ar fore tawel ym mis Rhagfyr, roedd y gwynt yn chwythu dros y mynydd, \
            a'r defaid yn cysgodi wrth y wal gerrig.
            """
        }
    }
}
