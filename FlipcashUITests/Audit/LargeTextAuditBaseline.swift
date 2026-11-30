//
//  LargeTextAuditBaseline.swift
//  FlipcashUITests
//

import Foundation
import XCTest

/// The known AX5 audit findings listed in `LargeTextAuditBaseline.tsv`, each with the PR or issue that owns its fix.
struct LargeTextAuditBaseline {

    private let entries: [(screen: String, key: String)]

    /// Reads `LargeTextAuditBaseline.tsv` from the test bundle's resources; a malformed line throws.
    static func load() throws -> LargeTextAuditBaseline {
        guard let url = Bundle(for: BundleToken.self).url(forResource: "LargeTextAuditBaseline", withExtension: "tsv") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        var entries: [(screen: String, key: String)] = []
        for (offset, line) in text.components(separatedBy: .newlines).enumerated() {
            if line.trimmingCharacters(in: .whitespaces).isEmpty || line.hasPrefix("#") {
                continue
            }
            let fields = line.components(separatedBy: "\t")
            guard fields.count == 4, !fields.contains(where: \.isEmpty), isOwner(fields[3]) else {
                throw MalformedLine(number: offset + 1, line: line)
            }
            entries.append((fields[0], fields[0..<3].joined(separator: "\t")))
        }
        return LargeTextAuditBaseline(entries: entries)
    }

    /// The finding keys listed for `screen`, once per listed finding.
    func keys(for screen: String) -> [String] {
        entries.filter { $0.screen == screen }.map(\.key)
    }

    private final class BundleToken {}

    private static func isOwner(_ field: String) -> Bool {
        field == "unowned" || field.wholeMatch(of: /#[0-9]+/) != nil
    }

    /// A baseline line without four tab-separated fields, or whose owner isn't `#<number>` or `unowned`.
    struct MalformedLine: LocalizedError {
        let number: Int
        let line: String

        var errorDescription: String? {
            "LargeTextAuditBaseline.tsv line \(number) needs screen, audit type, element and owner (#<number> or unowned), tab-separated: \(line)"
        }
    }
}

/// One accessibility-audit issue, named so it can be matched against a baseline entry.
@MainActor
struct LargeTextAuditFinding {

    /// The name prefix of the result-bundle attachment that lists one screen's findings.
    static let attachmentPrefix = "AX5 findings"

    /// Screen, audit type and element, tab-separated: a baseline entry without its owner.
    let key: String

    /// XCTest's short description of the issue.
    let summary: String

    /// Whether a baseline entry matched this finding.
    var isKnown = false

    /// Names the issue's element by its identifier, else by its label when `namingByLabel`, else by type alone.
    init(screen: String, issue: XCUIAccessibilityAuditIssue, namingByLabel: Bool) {
        key = [screen, Self.name(of: issue.auditType), Self.name(of: issue.element, byLabel: namingByLabel)]
            .joined(separator: "\t")
        summary = Self.clean(issue.compactDescription)
    }

    /// The key, description and `KNOWN` or `NEW`, tab-separated.
    var record: String {
        "\(key)\t\(summary)\t\(isKnown ? "KNOWN" : "NEW")"
    }

    private static func name(of element: XCUIElement?, byLabel: Bool) -> String {
        // snapshot() throws for an element that's gone, where reading its properties would fail the test.
        guard let snapshot = try? element?.snapshot() else {
            return "(no element)"
        }
        let type = name(of: snapshot.elementType)
        if !snapshot.identifier.isEmpty {
            return "\(type) #\(clean(snapshot.identifier))"
        }
        if byLabel, !snapshot.label.isEmpty {
            return "\(type) \"\(clean(snapshot.label))\""
        }
        return type
    }

    private static func name(of type: XCUIAccessibilityAuditType) -> String {
        switch type {
        case .dynamicType: "dynamicType"
        case .textClipped: "textClipped"
        case .contrast: "contrast"
        case .elementDetection: "elementDetection"
        case .hitRegion: "hitRegion"
        case .sufficientElementDescription: "sufficientElementDescription"
        case .trait: "trait"
        default: "auditType\(type.rawValue)"
        }
    }

    private static func name(of type: XCUIElement.ElementType) -> String {
        switch type {
        case .any: "any"
        case .other: "other"
        case .application: "application"
        case .group: "group"
        case .window: "window"
        case .alert: "alert"
        case .button: "button"
        case .navigationBar: "navigationBar"
        case .tabBar: "tabBar"
        case .toolbar: "toolbar"
        case .table: "table"
        case .cell: "cell"
        case .collectionView: "collectionView"
        case .scrollView: "scrollView"
        case .slider: "slider"
        case .segmentedControl: "segmentedControl"
        case .switch: "switch"
        case .toggle: "toggle"
        case .link: "link"
        case .image: "image"
        case .icon: "icon"
        case .searchField: "searchField"
        case .staticText: "staticText"
        case .textField: "textField"
        case .secureTextField: "secureTextField"
        case .textView: "textView"
        case .keyboard: "keyboard"
        case .key: "key"
        default: "elementType\(type.rawValue)"
        }
    }

    /// Folds tabs, newlines and runs of spaces to one space, so a field can't break the line format.
    private static func clean(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
