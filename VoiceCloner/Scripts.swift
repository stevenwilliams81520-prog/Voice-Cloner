import Foundation

/// The statements the user reads aloud (about 10 seconds each: OmniVoice clones
/// best from a 3–10 s reference, and Chatterbox only uses the first ~10 s).
/// The text is also given to OmniVoice as the transcript of the recording.
/// The wording lives in statements.json, shared with the Windows app.
struct StatementLanguage: Decodable, Identifiable, Hashable {
    let code: String
    let english: String
    let native: String
    /// e.g. "Celtic", "Romance", "Germanic"
    let family: String
    /// e.g. "Brythonic", "Goidelic", "Ibero-Romance"
    let branch: String
    let statement: String
    let sounds: [Statement.Sound]
    var id: String { code }

    /// e.g. "Kernewek (Cornish)"
    var menuTitle: String { "\(native) (\(english))" }
}

private struct StatementFile: Decodable {
    struct Group: Decodable { let family: String; let branch: String }
    let english: String
    let mixedEnglish: String
    let languages: [StatementLanguage]
    let englishGroup: Group?
}

private let statementFile: StatementFile = {
    guard let url = Bundle.main.url(forResource: "statements", withExtension: "json"),
          let data = try? Data(contentsOf: url),
          let file = try? JSONDecoder().decode(StatementFile.self, from: data)
    else {
        return StatementFile(
            english: "Hello, my name is Steven, and this is my natural speaking voice.",
            mixedEnglish: "Hello, my name is Steven, and this is my natural speaking voice.",
            languages: [], englishGroup: nil)
    }
    return file
}()

/// What the user reads: English, a language in full (e.g. Kernewek), or
/// "<language> + English" (an English sentence, then that language's sound words one by one).
struct Statement: Hashable, Identifiable {
    /// "en", or the language code, e.g. "kw".
    let language: String
    /// true = "<language> + English" (recorded part by part).
    let mixed: Bool

    static let english = Statement(language: "en", mixed: false)
    static var languages: [StatementLanguage] { statementFile.languages }

    /// The menu group English is listed in, e.g. "Germanic › Anglo-Frisian".
    static var englishGroupTitle: String {
        statementFile.englishGroup.map { "\($0.family) › \($0.branch)" } ?? ""
    }

    /// Languages grouped for the menu, e.g. "Celtic › Brythonic", in file order.
    struct Group: Identifiable { let title: String; let languages: [StatementLanguage]; var id: String { title } }
    static let groups: [Group] = {
        var order: [String] = []
        var byTitle: [String: [StatementLanguage]] = [:]
        for l in statementFile.languages {
            let title = "\(l.family) › \(l.branch)"
            if byTitle[title] == nil { order.append(title) }
            byTitle[title, default: []].append(l)
        }
        return order.map { Group(title: $0, languages: byTitle[$0] ?? []) }
    }()

    struct Sound: Decodable, Identifiable, Hashable {
        let word: String
        let ipa: String
        let hint: String
        var id: String { word }
    }

    var id: String { rawValue }

    /// Saved as the voice's language: "kw" for Cornish, "en-kw" for Cornish + English.
    var rawValue: String { mixed ? "en-\(language)" : language }

    var info: StatementLanguage? { Self.languages.first { $0.code == language } }

    var label: String {
        guard let info else { return "English" }
        return mixed ? "\(info.native) + English" : info.native
    }

    var sounds: [Sound] { mixed ? (info?.sounds ?? []) : [] }

    /// Recorded one piece at a time (the English sentence, then each word), then joined.
    /// nil = recorded in one go.
    var parts: [String]? {
        guard mixed else { return nil }
        return [statementFile.mixedEnglish] + sounds.map(\.word)
    }

    var text: String {
        if mixed { return statementFile.mixedEnglish + " " + sounds.map(\.word).joined(separator: ", ") + "." }
        return info?.statement ?? statementFile.english
    }
}
