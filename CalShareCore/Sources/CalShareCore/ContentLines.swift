// MARK: - ContentLines.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// The text format shared by iCalendar (RFC 5545) and vCard (RFC 6350): folded content
// lines grouped into BEGIN/END components. The parser is tolerant of what real clients
// send (bare LF line endings, lowercase names, quoted parameters containing ':' or ';')
// and strict about structure (balanced BEGIN/END, a single root).

import Foundation

public struct ContentProperty: Sendable, Equatable {
    /// Uppercased name, without any vCard group prefix ("item1.EMAIL" → "EMAIL").
    public var name: String
    public var group: String?
    /// Parameter names uppercased; values in order, unquoted.
    public var parameters: [String: [String]]
    public var value: String

    public func parameter(_ name: String) -> String? { parameters[name.uppercased()]?.first }
}

public struct ContentComponent: Sendable, Equatable {
    public var name: String
    public var properties: [ContentProperty] = []
    public var children: [ContentComponent] = []

    public func property(_ name: String) -> ContentProperty? {
        let upper = name.uppercased()
        return properties.first { $0.name == upper }
    }

    public func properties(_ name: String) -> [ContentProperty] {
        let upper = name.uppercased()
        return properties.filter { $0.name == upper }
    }
}

public struct ContentParseError: Error, CustomStringConvertible, Equatable {
    public let description: String
    init(_ description: String) { self.description = description }
}

public enum ContentLineParser {
    /// Unfolds lines: a line beginning with a space or tab continues the previous one.
    ///
    /// Works on bytes, as folding does (RFC 5545 §3.1): a continuation can begin with a
    /// combining mark or a variation selector, which makes one Character with the space
    /// before it, and "\r\n" is one Character too.
    public static func unfold(_ text: String) -> [String] {
        let bytes = Array(text.utf8)
        var lines: [String] = []
        var current: [UInt8] = []
        func finish() {
            if !current.isEmpty { lines.append(String(decoding: current, as: UTF8.self)) }
            current.removeAll(keepingCapacity: true)
        }
        var start = 0
        while start < bytes.count {
            var end = start
            while end < bytes.count, bytes[end] != 0x0A, bytes[end] != 0x0D { end += 1 }
            if end > start, bytes[start] == 0x20 || bytes[start] == 0x09 {
                current.append(contentsOf: bytes[(start + 1)..<end])
            } else {
                finish()
                current.append(contentsOf: bytes[start..<end])
            }
            // CRLF, a bare LF and a lone CR each end a line.
            if end + 1 < bytes.count, bytes[end] == 0x0D, bytes[end + 1] == 0x0A { end += 1 }
            start = end + 1
        }
        finish()
        return lines
    }

    /// Compares scalars, not Characters: a delimiter followed by a combining mark is still
    /// a delimiter.
    public static func parseLine(_ text: String) throws -> ContentProperty {
        let line = text.unicodeScalars
        var nameEnd = line.startIndex
        while nameEnd < line.endIndex, line[nameEnd] != ";", line[nameEnd] != ":" {
            nameEnd = line.index(after: nameEnd)
        }
        guard nameEnd < line.endIndex else { throw ContentParseError("Line has no value: \(text.prefix(60))") }
        var fullName = String(line[line.startIndex..<nameEnd])
        guard !fullName.isEmpty else { throw ContentParseError("Line has no name") }
        var group: String?
        if let dot = fullName.lastIndex(of: ".") {
            group = String(fullName[fullName.startIndex..<dot])
            fullName = String(fullName[fullName.index(after: dot)...])
        }
        var parameters: [String: [String]] = [:]
        var index = nameEnd
        // Parameters: ;NAME=value,value or ;NAME="quoted;value"
        while index < line.endIndex, line[index] == ";" {
            index = line.index(after: index)
            var paramNameEnd = index
            while paramNameEnd < line.endIndex, !"=;:".unicodeScalars.contains(line[paramNameEnd]) {
                paramNameEnd = line.index(after: paramNameEnd)
            }
            let paramName = String(line[index..<paramNameEnd]).uppercased()
            index = paramNameEnd
            var values: [String] = []
            if index < line.endIndex, line[index] == "=" {
                index = line.index(after: index)
                repeat {
                    if index < line.endIndex, line[index] == "," { index = line.index(after: index) }
                    if index < line.endIndex, line[index] == "\"" {
                        let start = line.index(after: index)
                        guard let close = line[start...].firstIndex(of: "\"") else {
                            throw ContentParseError("Unterminated quoted parameter")
                        }
                        values.append(String(line[start..<close]))
                        index = line.index(after: close)
                    } else {
                        let start = index
                        while index < line.endIndex, !",;:".unicodeScalars.contains(line[index]) {
                            index = line.index(after: index)
                        }
                        values.append(String(line[start..<index]))
                    }
                } while index < line.endIndex && line[index] == ","
            } else {
                // vCard 2.1-style bare parameter ("TEL;CELL:") is treated as a TYPE.
                values.append(paramName)
                parameters["TYPE", default: []].append(contentsOf: values)
                continue
            }
            if !paramName.isEmpty { parameters[paramName, default: []].append(contentsOf: values) }
        }
        guard index < line.endIndex, line[index] == ":" else {
            throw ContentParseError("Malformed parameters: \(text.prefix(60))")
        }
        let value = String(line[line.index(after: index)...])
        return ContentProperty(name: fullName.uppercased(), group: group, parameters: parameters, value: value)
    }

    /// Parses the whole text into its root components (usually exactly one).
    public static func parse(_ text: String) throws -> [ContentComponent] {
        var roots: [ContentComponent] = []
        var stack: [ContentComponent] = []
        for line in unfold(text) {
            if line.allSatisfy({ $0 == " " || $0 == "\t" }) { continue }
            let property = try parseLine(line)
            switch property.name {
            case "BEGIN":
                stack.append(ContentComponent(name: property.value.uppercased().trimmingCharacters(in: .whitespaces)))
                guard stack.count <= 32 else { throw ContentParseError("Components nested too deeply") }
            case "END":
                guard let component = stack.popLast() else { throw ContentParseError("END without BEGIN") }
                guard component.name == property.value.uppercased().trimmingCharacters(in: .whitespaces) else {
                    throw ContentParseError("END:\(property.value) does not close BEGIN:\(component.name)")
                }
                if stack.isEmpty { roots.append(component) } else { stack[stack.count - 1].children.append(component) }
            default:
                guard !stack.isEmpty else { throw ContentParseError("Property outside any component") }
                stack[stack.count - 1].properties.append(property)
            }
        }
        guard stack.isEmpty else { throw ContentParseError("BEGIN:\(stack.last!.name) is never closed") }
        return roots
    }

    /// Unescapes a TEXT value (\\n, \\, \\; \\,).
    public static func unescapeText(_ value: String) -> String {
        guard value.utf8.contains(UInt8(ascii: "\\")) else { return value }
        var out = String.UnicodeScalarView()
        var iterator = value.unicodeScalars.makeIterator()
        while let scalar = iterator.next() {
            if scalar == "\\", let next = iterator.next() {
                out.append(next == "n" || next == "N" ? "\n" : next)
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }

    /// Serializes a component back to text with CRLF endings and 75-octet folding.
    public static func serialize(_ component: ContentComponent) -> String {
        var out = ""
        func emit(_ line: String) {
            let utf8 = Array(line.utf8)
            // Walks forward by index: removing each piece from the front instead would move
            // the rest of a long value along for every 75 bytes written.
            var start = 0
            while start < utf8.count {
                let limit = start == 0 ? 75 : 74
                var cut = min(start + limit, utf8.count)
                // Never split inside a multi-byte UTF-8 sequence.
                while cut < utf8.count, cut > start, (utf8[cut] & 0xC0) == 0x80 { cut -= 1 }
                out += (start == 0 ? "" : " ") + String(decoding: utf8[start..<cut], as: UTF8.self) + "\r\n"
                start = cut
            }
        }
        func write(_ component: ContentComponent) {
            emit("BEGIN:\(component.name)")
            for property in component.properties {
                // A name that starts with a space would join its line onto the one before.
                var line = ((property.group.map { $0 + "." } ?? "") + property.name).trimmingCharacters(in: .whitespaces)
                if line.isEmpty { continue }
                for (name, values) in property.parameters.sorted(by: { $0.key < $1.key }) {
                    let rendered = values.map { original in
                        // No parameter can hold a double quote (RFC 5545 §3.2). Written as it
                        // came, it would swallow what follows and make the whole file unreadable.
                        let value = original.replacingOccurrences(of: "\"", with: "'")
                        return value.unicodeScalars.contains(where: { ",;:".unicodeScalars.contains($0) }) ? "\"\(value)\"" : value
                    }
                    line += ";\(name)=" + rendered.joined(separator: ",")
                }
                emit(line + ":" + property.value)
            }
            for child in component.children { write(child) }
            emit("END:\(component.name)")
        }
        write(component)
        return out
    }
}
