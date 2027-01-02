import Foundation

/// Assertions for `LyricsCrossSourceAlignment` (pure Foundation, run by CI).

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

// Identical lines align.
require(
    LyricsCrossSourceAlignment.isAligned(
        base: ["君と観たとある映画", "ねぇ Tell me why", "この不完全な人生"],
        donor: ["君と観たとある映画", "ねぇ Tell me why", "この不完全な人生"]
    ),
    "identical lines align"
)

// Formatting-only differences do not break the gate.
require(
    LyricsCrossSourceAlignment.isAligned(
        base: ["君と観たとある映画　札束を海に投げ飛ばすシーン", "ねぇ Tell me why", "ＡＢＣ！", "夏、何でもない或る日　君は"],
        donor: ["君と観たとある映画 札束を海に投げ飛ばすシーン", "ねぇ tell me why", "ABC", "夏 何でもない或る日 君は"]
    ),
    "case, width, whitespace and punctuation differences are ignored"
)

requireEqual(
    LyricsCrossSourceAlignment.canonicalLine("  ＡＢＣ！　ねぇ、Tell me why… "),
    "abcねぇtellmewhy",
    "canonical form folds width and case and strips whitespace and punctuation"
)

// No partial matching: a single changed character rejects the whole donor.
require(
    !LyricsCrossSourceAlignment.isAligned(
        base: ["君と観たとある映画", "ねぇ Tell me why", "この不完全な人生"],
        donor: ["君と観たとある映画", "ねぇ Tell me why tell me why tell me why", "この不完全な人生"]
    ),
    "an extra repeated phrase in one line rejects the donor"
)

require(
    LyricsCrossSourceAlignment.isAligned(
        base: ["あいうえお", "かきくけこ"],
        donor: ["あいうえお", "かきくけこ。"]
    ),
    "trailing punctuation alone is formatting"
)

require(
    !LyricsCrossSourceAlignment.isAligned(
        base: ["あいうえお", "かきくけこ"],
        donor: ["あいうえお", "かきくけき"]
    ),
    "same count with a different character is rejected"
)

// Order matters even when the multiset of lines is identical.
require(
    !LyricsCrossSourceAlignment.isAligned(
        base: ["あいうえお", "かきくけこ"],
        donor: ["かきくけこ", "あいうえお"]
    ),
    "reordered lines are rejected"
)

// Line count is not repaired by trimming or dropping rows.
require(
    !LyricsCrossSourceAlignment.isAligned(
        base: ["君と観たとある映画　札束を海に投げ飛ばすシーン", "俗を抜けて　現抜けて　世界と繋がるような感覚"],
        donor: ["君と観たとある映画", "札束を海に投げ飛ばすシーン", "俗を抜けて 現抜けて", "世界と繋がるような感覚"]
    ),
    "coarse full lines and finer word-timed rows are rejected"
)

require(
    !LyricsCrossSourceAlignment.isAligned(
        base: ["あいうえお", "かきくけこ"],
        donor: ["あいうえお", "", "かきくけこ"]
    ),
    "an extra blank donor row changes the count and is rejected"
)

require(
    !LyricsCrossSourceAlignment.isAligned(base: [], donor: []),
    "empty line sets do not align"
)

require(
    !LyricsCrossSourceAlignment.isAligned(base: ["あいうえお"], donor: []),
    "an empty donor never aligns"
)

if failures > 0 {
    print("\(failures) failure(s)")
    exit(1)
}
print("all cross-source alignment assertions passed")
