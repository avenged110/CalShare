// MARK: - Filters.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// The conditions of a calendar-query (RFC 4791 §9.7) and an addressbook-query (RFC 6352 §10.5),
// as sent, and whether an item meets them.

import Foundation

struct TextMatch {
    var text: String
    var negate: Bool
    var matchType: VCard.MatchType

    init(_ element: XMLElementNode) {
        text = element.text
        negate = (element.attributes["negate-condition"] ?? "no").lowercased() == "yes"
        matchType = VCard.MatchType(rawValue: element.attributes["match-type"] ?? "contains") ?? .contains
    }

    func matches(_ value: String) -> Bool {
        VCard.textMatches(ContentLineParser.unescapeText(value), text, matchType) != negate
    }
}

struct ParamFilter {
    var name: String
    var isNotDefined: Bool
    var textMatch: TextMatch?

    init(_ element: XMLElementNode, _ namespace: String) {
        name = (element.attributes["name"] ?? "").uppercased()
        isNotDefined = element.child(namespace, "is-not-defined") != nil
        textMatch = element.child(namespace, "text-match").map(TextMatch.init)
    }

    func matches(_ property: ContentProperty) -> Bool {
        let values = property.parameters[name] ?? []
        if isNotDefined { return values.isEmpty }
        guard !values.isEmpty else { return false }
        guard let textMatch else { return true }
        return values.contains(where: textMatch.matches)
    }
}

struct PropFilter {
    var name: String
    var isNotDefined: Bool
    var textMatches: [TextMatch]
    var paramFilters: [ParamFilter]
    /// Whether every condition has to hold, rather than any.
    var testAll: Bool

    init(_ element: XMLElementNode, _ namespace: String) {
        name = (element.attributes["name"] ?? "").uppercased()
        isNotDefined = element.child(namespace, "is-not-defined") != nil
        textMatches = element.children(namespace, "text-match").map(TextMatch.init)
        paramFilters = element.children(namespace, "param-filter").map { ParamFilter($0, namespace) }
        testAll = (element.attributes["test"] ?? "anyof").lowercased() == "allof"
    }

    /// Whether any of `properties`, the item's ones by this name, meets it.
    func matches(_ properties: [ContentProperty]) -> Bool {
        if isNotDefined { return properties.isEmpty }
        guard !properties.isEmpty else { return false }
        if textMatches.isEmpty && paramFilters.isEmpty { return true }
        return properties.contains { property in
            let tests = textMatches.map { $0.matches(property.value) } + paramFilters.map { $0.matches(property) }
            return testAll ? tests.allSatisfy { $0 } : tests.contains(true)
        }
    }
}

struct CompFilter {
    var name: String
    var isNotDefined: Bool
    var timeRange: (Date?, Date?)?
    var propFilters: [PropFilter]
    var compFilters: [CompFilter]

    init(_ element: XMLElementNode) {
        name = (element.attributes["name"] ?? "").uppercased()
        isNotDefined = element.child(NS.caldav, "is-not-defined") != nil
        timeRange = element.child(NS.caldav, "time-range").map {
            ($0.attributes["start"].flatMap(TimeZoneResolver.utcDate), $0.attributes["end"].flatMap(TimeZoneResolver.utcDate))
        }
        propFilters = element.children(NS.caldav, "prop-filter").map {
            var filter = PropFilter($0, NS.caldav)
            // CalDAV has no such choice: every condition has to hold.
            filter.testAll = true
            return filter
        }
        compFilters = element.children(NS.caldav, "comp-filter").map(CompFilter.init)
    }

    /// Time ranges on the object component are answered by the index; nested ones (VALARM), and
    /// those on a property, are accepted, which errs toward returning the resource.
    func matches(_ component: ContentComponent) -> Bool {
        guard propFilters.allSatisfy({ $0.matches(component.properties($0.name)) }) else { return false }
        return compFilters.allSatisfy { filter in
            let candidates = component.children.filter { $0.name == filter.name }
            return filter.isNotDefined ? candidates.isEmpty : candidates.contains(where: filter.matches)
        }
    }
}
