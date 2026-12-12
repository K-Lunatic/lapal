import Foundation

struct HWPXRow: Codable, Sendable {
    let kind: String
    let content: String
}

func parseHWPX(_ url: URL) throws -> [HWPXRow] {
    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    guard size < 100_000_000 else {
        throw coreError("HWPX file is too large")
    }
    let names = try unzip(url, entry: nil)
    let sections = String(decoding: names, as: UTF8.self).split(separator: "\n").map(String.init)
        .filter { $0.hasPrefix("Contents/section") && $0.hasSuffix(".xml") && $0.dropFirst("Contents/section".count).dropLast(4).allSatisfy(\.isNumber) }
        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    guard !sections.isEmpty else { throw coreError("HWPX has no sections") }
    var rows: [HWPXRow] = []
    for section in sections {
        let xml = try unzip(url, entry: section)
        guard xml.count < 100_000_000 else { throw coreError("HWPX section is too large") }
        let parser = XMLParser(data: xml)
        let collector = HWPXCollector()
        parser.delegate = collector
        guard parser.parse() else { throw parser.parserError ?? coreError("HWPX XML could not be read") }
        rows += collector.rows
    }
    if rows.isEmpty {
        let preview = try unzip(url, entry: "Preview/PrvText.txt")
        rows = String(decoding: preview, as: UTF8.self).split(separator: "\n").map { HWPXRow(kind: "paragraph", content: jsonText(String($0))) }
    }
    return rows
}

func hwpxImages(_ url: URL) throws -> [(name: String, data: Data)] {
    let names = try unzip(url, entry: nil)
    return try String(decoding: names, as: UTF8.self).split(separator: "\n").map(String.init)
        .filter { $0.hasPrefix("BinData/") && ["png", "jpg", "jpeg"].contains(($0 as NSString).pathExtension.lowercased()) }
        .map { name in
            let data = try unzip(url, entry: name)
            guard data.count <= 50_000_000 else { throw coreError("HWPX image is too large") }
            return (name: (name as NSString).lastPathComponent, data: data)
        }
}

private func unzip(_ url: URL, entry: String?) throws -> Data {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    process.arguments = entry.map { ["-p", url.path, $0] } ?? ["-Z1", url.path]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let limit: Int
    if entry == nil { limit = 2_000_000 }
    else if entry?.hasPrefix("BinData/") == true { limit = 50_000_000 }
    else { limit = 100_000_000 }
    var data = Data()
    while let chunk = try output.fileHandleForReading.read(upToCount: min(1_048_576, limit + 1 - data.count)), !chunk.isEmpty {
        data.append(chunk)
        if data.count > limit {
            process.terminate()
            process.waitUntilExit()
            throw coreError("HWPX entry is too large")
        }
    }
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw coreError("HWPX archive could not be read") }
    return data
}

private func jsonText(_ text: String) -> String {
    let data = try? JSONSerialization.data(withJSONObject: ["text": text], options: [.fragmentsAllowed])
    return String(decoding: data ?? Data("{}".utf8), as: UTF8.self)
}

private final class HWPXCollector: NSObject, XMLParserDelegate {
    var rows: [HWPXRow] = []
    private var paragraph = ""
    private var cell = ""
    private var table: [[[String: String]]] = []
    private var row: [[String: String]] = []
    private var inTable = false
    private var inText = false
    private var paragraphDepth = 0

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        switch name.split(separator: ":").last ?? "" {
        case "tbl": inTable = true; table = []
        case "tr": row = []
        case "tc": cell = ""
        case "p": paragraphDepth += 1; if !inTable { paragraph = "" }
        case "t": inText = true
        case "pic": if inTable { cell += "[Image]" } else { rows.append(HWPXRow(kind: "paragraph", content: jsonText("[Image in source HWPX]"))) }
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inText else { return }
        if inTable { cell += string } else { paragraph += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch name.split(separator: ":").last ?? "" {
        case "t": inText = false
        case "p":
            paragraphDepth -= 1
            if !inTable, paragraphDepth == 0 {
                let text = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { rows.append(HWPXRow(kind: "paragraph", content: jsonText(text))) }
            }
        case "tc": row.append(["text": cell.trimmingCharacters(in: .whitespacesAndNewlines)])
        case "tr": table.append(row)
        case "tbl":
            if !table.isEmpty, let body = try? JSONSerialization.data(withJSONObject: ["text": "", "cells": table]) {
                rows.append(HWPXRow(kind: "table", content: String(decoding: body, as: UTF8.self)))
            }
            inTable = false
        default: break
        }
    }
}
