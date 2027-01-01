import Foundation

// 副唱罗马字与主行罗马字遵循同一条首字母大写显示约定：
// 整行静态那份与侧轨逐词那份都要归一，逐词只大写第一个真正含字母的分组。

var failures = 0

func require(_ condition: Bool, _ message: String) {
    if condition {
        print("  ok   \(message)")
    } else {
        failures += 1
        print("  FAIL \(message)")
    }
}

func requireEqual(_ actual: String, _ expected: String, _ message: String) {
    if actual == expected {
        print("  ok   \(message)")
    } else {
        failures += 1
        print("  FAIL \(message) — got \(actual), expected \(expected)")
    }
}

func requireEqual(_ actual: [String], _ expected: [String], _ message: String) {
    if actual == expected {
        print("  ok   \(message)")
    } else {
        failures += 1
        print("  FAIL \(message) — got \(actual), expected \(expected)")
    }
}

let plain = LyricsBackgroundVocalDto(
    syllables: [
        LyricsWordDto(text: "oh ", startMs: 0, endMs: 500),
        LyricsWordDto(text: "baby", startMs: 500, endMs: 1_000),
    ],
    isBeforePrimary: false,
    translation: "哦 宝贝",
    romanization: "ooh la la"
)
let plainCapitalized = plain.capitalizingRomanizationForDisplay()
requireEqual(plainCapitalized.romanization ?? "", "Ooh la la", "static romanization gets its first letter capitalized")
requireEqual(plain.romanization ?? "", "ooh la la", "source background vocal is not mutated")
requireEqual(plainCapitalized.text, "oh baby", "background original text keeps its casing")
requireEqual(plainCapitalized.translation ?? "", "哦 宝贝", "background translation is unchanged")
require(plainCapitalized.capitalizingRomanizationForDisplay().romanization == plainCapitalized.romanization,
        "static romanization capitalization is idempotent")

let decorated = LyricsBackgroundVocalDto(
    syllables: [LyricsWordDto(text: "ah", startMs: 0, endMs: 100)],
    isBeforePrimary: true,
    romanization: "  「ooh」 la"
)
requireEqual(decorated.capitalizingRomanizationForDisplay().romanization ?? "", "  「Ooh」 la",
             "static romanization skips decoration before the first letter")

let alreadyUpper = LyricsBackgroundVocalDto(
    syllables: [LyricsWordDto(text: "ah", startMs: 0, endMs: 100)],
    isBeforePrimary: false,
    romanization: "Ooh la la"
)
requireEqual(alreadyUpper.capitalizingRomanizationForDisplay().romanization ?? "", "Ooh la la",
             "already capitalized static romanization stays unchanged")

let timed = LyricsBackgroundVocalDto(
    syllables: [
        LyricsWordDto(text: "(oh ", startMs: 0, endMs: 500),
        LyricsWordDto(text: "baby)", startMs: 500, endMs: 1_000),
    ],
    isBeforePrimary: false,
    translation: "（哦 宝贝）",
    romanization: "ooh la la",
    romanizationSyllables: [
        LyricsWordDto(text: "(", startMs: 0, endMs: 100),
        LyricsWordDto(text: "ooh ", startMs: 100, endMs: 500),
        LyricsWordDto(text: "la ", startMs: 500, endMs: 800),
        LyricsWordDto(text: "la", startMs: 800, endMs: 1_000),
    ]
)
let timedCapitalized = timed.capitalizingRomanizationForDisplay()
requireEqual(timedCapitalized.romanizationSyllables.map(\.text), ["(", "Ooh ", "la ", "la"],
             "timed romanization capitalizes only the first group containing a letter")
requireEqual(timedCapitalized.romanization ?? "", "Ooh la la", "static romanization is normalized alongside timed groups")
requireEqual(timed.romanizationSyllables.map(\.text), ["(", "ooh ", "la ", "la"],
             "source timed romanization is not mutated")
let timedAgain = timedCapitalized.capitalizingRomanizationForDisplay()
require(timedAgain.romanizationSyllables.map(\.text) == timedCapitalized.romanizationSyllables.map(\.text),
        "timed romanization capitalization is idempotent")

let noRomanization = LyricsBackgroundVocalDto(
    syllables: [LyricsWordDto(text: "ah", startMs: 0, endMs: 100)],
    isBeforePrimary: false
)
require(noRomanization.capitalizingRomanizationForDisplay().romanization == nil,
        "missing static romanization stays nil")

let richRomanization = LyricsSubContentDto(
    languageCode: "ja-Latn",
    text: "ooh la la",
    words: [
        LyricsWordDto(text: "(", startMs: 0, endMs: 50),
        LyricsWordDto(text: "ooh ", startMs: 50, endMs: 400),
        LyricsWordDto(text: "la ", startMs: 400, endMs: 700),
        LyricsWordDto(text: "la", startMs: 700, endMs: 1_000),
    ]
)
let richBackground = LyricsBackgroundVocalDto(
    syllables: [LyricsWordDto(text: "oh", startMs: 0, endMs: 100)],
    isBeforePrimary: false,
    romanizations: [richRomanization]
)
let richCapitalized = richBackground.capitalizingRomanizationForDisplay()
requireEqual(richCapitalized.romanizations.first?.text ?? "", "Ooh la la",
             "rich romanization track text gets the display capitalization")
requireEqual(richCapitalized.romanizations.first?.words.map(\.text) ?? [],
             ["(", "Ooh ", "la ", "la"],
             "rich romanization track words capitalize only the first letter group")
requireEqual(richCapitalized.romanizations.first?.languageCode ?? "", "ja-Latn",
             "rich romanization language is untouched")
requireEqual(richCapitalized.translations.count, 0, "translation tracks are not created or rewritten")

requireEqual("hello".capitalizingFirstLetterIfAlphabetic(), "Hello", "shared helper capitalizes a plain line")
requireEqual("123 abc".capitalizingFirstLetterIfAlphabetic(), "123 abc", "shared helper leaves non-letter starts alone")

if failures == 0 {
    print("LyricsDisplayCapitalization: all assertions passed")
} else {
    print("LyricsDisplayCapitalization: \(failures) failure(s)")
    exit(1)
}
