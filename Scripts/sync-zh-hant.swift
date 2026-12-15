#!/usr/bin/env swift
import Foundation

// Syncs zh-Hant (Traditional Chinese) entries across all .xcstrings catalogs
// from zh-Hans using macOS ICU Hans-Hant script transliteration while
// keeping printf/Swift format specifiers verbatim (I18N-10).

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let catalogs = [
    "Packages/VeilKit/Sources/VeilUI/Localizable.xcstrings",
    "Apps/VeilCLI/Sources/veil/Localizable.xcstrings",
    "Apps/VeilMac/Resources/Localizable.xcstrings",
]

let placeholderRegex = try! NSRegularExpression(pattern: #"%(\d+\$)?(@|lld|llu|ld|lu|d|u|f)"#)

func toTraditionalChinese(_ text: String) -> String {
    let ns = text as NSString
    let matches = placeholderRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
    var out = ""
    var cursor = 0
    for match in matches {
        if match.range.location > cursor {
            let chunk = ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            out += chunk.applyingTransform(.init("Hans-Hant"), reverse: false) ?? chunk
        }
        out += ns.substring(with: match.range)
        cursor = match.range.location + match.range.length
    }
    if cursor < ns.length {
        let tail = ns.substring(from: cursor)
        out += tail.applyingTransform(.init("Hans-Hant"), reverse: false) ?? tail
    }
    return out
}

func convertLocalizationNode(_ node: Any) -> Any {
    guard var dict = node as? [String: Any] else { return node }
    if var unit = dict["stringUnit"] as? [String: Any],
       let val = unit["value"] as? String {
        unit["value"] = toTraditionalChinese(val)
        dict["stringUnit"] = unit
    }
    if var variations = dict["variations"] as? [String: Any] {
        for (vKey, vVal) in variations {
            if var cat = vVal as? [String: Any] {
                for (fKey, fVal) in cat {
                    cat[fKey] = convertLocalizationNode(fVal)
                }
                variations[vKey] = cat
            }
        }
        dict["variations"] = variations
    }
    return dict
}

var updatedCount = 0
for relPath in catalogs {
    let url = root.appendingPathComponent(relPath)
    let raw = try Data(contentsOf: url)
    guard var doc = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
          var strings = doc["strings"] as? [String: Any] else {
        fatalError("Invalid catalog structure: \(relPath)")
    }

    for (key, entryAny) in strings {
        guard var entry = entryAny as? [String: Any],
              var locs = entry["localizations"] as? [String: Any],
              let zhHans = locs["zh-Hans"] else {
            continue
        }
        let converted = convertLocalizationNode(zhHans)
        locs["zh-Hant"] = converted
        entry["localizations"] = locs
        strings[key] = entry
        updatedCount += 1
    }

    doc["strings"] = strings
    let outData = try JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    try (String(decoding: outData, as: UTF8.self) + "\n").write(to: url, atomically: true, encoding: .utf8)
}

print("sync-zh-hant: synced \(updatedCount) entries across \(catalogs.count) catalogs")
