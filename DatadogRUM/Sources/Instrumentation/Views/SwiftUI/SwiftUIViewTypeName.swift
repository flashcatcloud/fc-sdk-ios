/*
 * Unless explicitly stated otherwise all files in this repository are licensed under the Apache License Version 2.0.
 * This product includes software developed at Datadog (https://www.datadoghq.com/).
 * Copyright 2019-Present Datadog, Inc.
 */

import Foundation

/// The page a SwiftUI view type stands for, as read from its fully qualified type name.
internal enum SwiftUIViewTypeResolution: Equatable {
    /// The page's type name, without module or generic arguments (e.g. `Outer.DetailView`).
    case page(String)
    /// The page is wrapped in `.trackRUMView(name:)`, so automatic tracking must leave it out.
    case manuallyTracked
    /// No app-defined page type was found (only SwiftUI containers, type-erased or opaque types).
    case unresolved
}

/// A type name parsed from `String(reflecting:)` into its name and generic arguments,
/// e.g. `SwiftUI.ModifiedContent<App.DetailView, SwiftUI._PaddingLayout>`.
internal struct SwiftUIViewTypeName: Equatable {
    /// Qualified name components, without `(unknown context at $…)` parts (private and local types).
    let components: [String]
    let arguments: [SwiftUIViewTypeName]
    /// Tuples and function types, kept as a single opaque argument.
    let isOpaque: Bool

    /// Modules whose types are never app pages.
    private static let systemModules: Set<String> = ["SwiftUI", "SwiftUICore", "Swift", "Builtin", "__C"]

    /// Wrappers whose page is their only generic argument.
    private static let singleContentWrappers: Set<String> = ["LazyView", "SheetContent", "Optional", "AnyViewStorage"]

    private static let manualTrackingModifier = "RUMViewModifier"

    /// Parses a type description produced by `String(reflecting:)`. Anything after the type (e.g. a value description) is ignored.
    init?(parsing description: String) {
        var parser = Parser(characters: Array(description))
        guard let name = parser.parseType() else {
            return nil
        }
        self = name
    }

    fileprivate init(components: [String], arguments: [SwiftUIViewTypeName], isOpaque: Bool) {
        self.components = components
        self.arguments = arguments
        self.isOpaque = isOpaque
    }

    /// The type's own name (last component).
    var simpleName: String { components.last ?? "" }

    /// The name shown for a page: the qualified name without its module.
    var pageName: String { components.count > 1 ? components.dropFirst().joined(separator: ".") : simpleName }

    private var isSystemType: Bool {
        guard let module = components.first, components.count > 1 else {
            return false
        }
        return Self.systemModules.contains(module)
    }

    /// Finds the page this type stands for: unwraps modifiers and SwiftUI wrappers, then returns the
    /// first app-defined type. SwiftUI's own types (containers, `AnyView`, `Text`, …) are not pages.
    func resolvePage() -> SwiftUIViewTypeResolution {
        if isOpaque {
            return .unresolved
        }
        if isSystemType {
            switch simpleName {
            case "ModifiedContent" where arguments.count == 2:
                if arguments[1].simpleName == Self.manualTrackingModifier {
                    return .manuallyTracked
                }
                return arguments[0].resolvePage()
            case "ParameterizedLazyView" where arguments.count == 2:
                return arguments[1].resolvePage()
            case let wrapper where arguments.count == 1 && Self.singleContentWrappers.contains(wrapper):
                return arguments[0].resolvePage()
            default:
                return .unresolved
            }
        }
        return .page(pageName)
    }
}

// MARK: - Parser

private struct Parser {
    let characters: [Character]
    var index = 0

    init(characters: [Character]) {
        self.characters = characters
    }

    private var current: Character? { index < characters.count ? characters[index] : nil }

    mutating func parseType() -> SwiftUIViewTypeName? {
        skipSpaces()
        guard let first = current else {
            return nil
        }
        // Tuples and function types, which may start with attributes (`@Sendable () -> ()`).
        if first == "(" || first == "@" {
            return parseOpaque()
        }

        var name = readName()
        var arguments: [SwiftUIViewTypeName] = []
        if current == "<" {
            index += 1
            while let argument = parseType() {
                arguments.append(argument)
                skipSpaces()
                if current == "," {
                    index += 1
                    continue
                }
                break
            }
            guard current == ">" else {
                return nil
            }
            index += 1
            // A member of a generic type (`Generic<T>.Type`, `Generic<T>.Element`).
            if current == "." {
                index += 1
                let member = readName()
                if member != "Type" {
                    return SwiftUIViewTypeName(components: components(of: member), arguments: [], isOpaque: false)
                }
            }
        }
        if name.hasSuffix(".Type") {
            name.removeLast(5)
        }
        guard !name.isEmpty else {
            return nil
        }
        return SwiftUIViewTypeName(components: components(of: name), arguments: arguments, isOpaque: false)
    }

    /// Reads a tuple or function type up to the next top-level `,` or `>`. The `>` of a function arrow (`->`) is part of it.
    private mutating func parseOpaque() -> SwiftUIViewTypeName {
        let start = index
        var depth = 0
        while let character = current {
            if character == ">" && index > start && characters[index - 1] == "-" {
                // The arrow of a function type, not the end of a generic argument list.
            } else if character == "(" || character == "<" {
                depth += 1
            } else if character == ")" || character == ">" {
                if depth == 0 {
                    break
                }
                depth -= 1
            } else if character == "," && depth == 0 {
                break
            }
            index += 1
        }
        let text = String(characters[start..<index]).trimmingCharacters(in: .whitespaces)
        return SwiftUIViewTypeName(components: [text], arguments: [], isOpaque: true)
    }

    /// Reads a (possibly qualified) name up to `<`, `,`, `>` or a value description.
    /// `(unknown context at $…)` components stay part of the name.
    private mutating func readName() -> String {
        let start = index
        var parenthesisDepth = 0
        while let character = current {
            if character == "(" {
                // `(unknown context at $…)` only ever follows a `.`.
                guard index > start, characters[index - 1] == "." else {
                    break
                }
                parenthesisDepth += 1
            } else if character == ")" {
                guard parenthesisDepth > 0 else {
                    break
                }
                parenthesisDepth -= 1
            } else if parenthesisDepth == 0 && (character == "<" || character == "," || character == ">") {
                break
            }
            index += 1
        }
        return String(characters[start..<index]).trimmingCharacters(in: .whitespaces)
    }

    private func components(of name: String) -> [String] {
        return name
            .split(separator: ".", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { !$0.hasPrefix("(unknown context") }
    }

    private mutating func skipSpaces() {
        while current == " " {
            index += 1
        }
    }
}
