import Foundation

private func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError("FAIL: \(message)") }
}

/// Reads one protobuf varint and advances `cursor`.
private func readVarint(_ data: Data, _ cursor: inout Int) -> UInt64 {
    var value: UInt64 = 0
    var shift: UInt64 = 0
    while true {
        precondition(cursor < data.count, "truncated varint")
        let byte = data[data.startIndex + cursor]
        cursor += 1
        value |= UInt64(byte & 0x7f) << shift
        if byte & 0x80 == 0 { return value }
        shift += 7
    }
}

/// Collects the length-delimited fields; the bool field is skipped here and
/// checked separately with `boolValue`.
private func lengthFields(_ data: Data) -> [Int: [Data]] {
    var result: [Int: [Data]] = [:]
    var cursor = 0
    while cursor < data.count {
        let key = readVarint(data, &cursor)
        let number = Int(key >> 3)
        let wire = Int(key & 7)
        if wire == 0 {
            _ = readVarint(data, &cursor)
            continue
        }
        precondition(wire == 2, "field \(number) is not length-delimited")
        let length = Int(readVarint(data, &cursor))
        precondition(cursor + length <= data.count, "truncated field \(number)")
        let start = data.startIndex + cursor
        result[number, default: []].append(Data(data[start..<(start + length)]))
        cursor += length
    }
    return result
}

private func text(_ fields: [Int: [Data]], _ number: Int) -> String {
    let value = fields[number]?.first ?? Data()
    return String(decoding: value, as: UTF8.self)
}

private func boolValue(_ data: Data, field: Int) -> Bool? {
    var cursor = 0
    var found: Bool?
    while cursor < data.count {
        let key = readVarint(data, &cursor)
        let number = Int(key >> 3)
        let wire = Int(key & 7)
        if wire == 0 {
            let value = readVarint(data, &cursor)
            if number == field { found = value != 0 }
        } else {
            precondition(wire == 2, "field \(number) is not length-delimited")
            let length = Int(readVarint(data, &cursor))
            cursor += length
        }
    }
    return found
}

let bytes = ShowValueYourPremiumResponse.make()
let top = lengthFields(bytes)
require(text(top, 1) == "Auralis", "page title")
require(text(top, 2) == "Spotify, arranged like Apple Music", "page subtitle")
require(top[3]?.count == 1, "one section")

let section = lengthFields(top[3]!.first!)
require(text(section, 1) == "subscription-card", "section id")
let cardBytes = section[2]!.first!
let card = lengthFields(cardBytes)
require(text(card, 1) == "Auralis", "plan name")
require(text(card, 2) == "Auralis", "short plan name")
require(text(card, 3) == "#FFD2D7", "primary colour")
require(text(card, 4) == "#FFD2D7", "secondary colour")
require(card[5]?.count == 1, "one plan member")
let member = lengthFields(card[5]!.first!)
require(text(member, 1) == "Auralis", "member name")
require(member[2] == nil, "empty member image URI is omitted")
require(boolValue(cardBytes, field: 6) == true, "display Premium logo")
require(text(card, 7) == "Auralis", "expiration text")

// A string longer than 127 UTF-8 bytes needs a multi-byte length varint.
let longTitle = String(repeating: "é", count: 200)
let large = ShowValueYourPremiumResponse.make(pageTitle: longTitle, planName: longTitle)
let largeTop = lengthFields(large)
require(text(largeTop, 1) == longTitle, "multi-byte string length")
let largeCard = lengthFields(lengthFields(largeTop[3]!.first!)[2]!.first!)
require(text(largeCard, 1) == longTitle, "multi-byte nested message length")

let withoutOptional = ShowValueYourPremiumResponse.make(
    expirationText: nil,
    displayPremiumLogo: false
)
let optionalCardBytes = lengthFields(lengthFields(withoutOptional)[3]!.first!)[2]!.first!
let optionalCard = lengthFields(optionalCardBytes)
require(boolValue(optionalCardBytes, field: 6) == nil, "false bool is omitted")
require(optionalCard[7] == nil, "nil expiration text is omitted")

print("ShowValue YourPremium response tests passed")
