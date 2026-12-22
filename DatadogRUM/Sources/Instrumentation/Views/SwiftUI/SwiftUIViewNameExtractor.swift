/*
 * Unless explicitly stated otherwise all files in this repository are licensed under the Apache License Version 2.0.
 * This product includes software developed at Datadog (https://www.datadoghq.com/).
 * Copyright 2019-Present Datadog, Inc.
 */

import UIKit
import DatadogInternal

// MARK: - SwiftUIViewNameExtractor
/// Protocol defining interface for extracting view names for SwiftUI views
internal protocol SwiftUIViewNameExtractor {
    func extractName(from: UIViewController) -> String?
}

// MARK: - SwiftUIReflectionBasedViewNameExtractor
/// Default implementation that extracts SwiftUI view names using reflection and string parsing
internal struct SwiftUIReflectionBasedViewNameExtractor: SwiftUIViewNameExtractor {
    private let createReflector: (Any) -> TopLevelReflector

    init(
        reflectorFactory: @escaping (Any) -> TopLevelReflector = { subject in
            ReflectionMirror(reflecting: subject)
        }
    ) {
        self.createReflector = reflectorFactory
    }

    /// Attempts to extract a meaningful SwiftUI view name from a `UIViewController`
    /// - Parameter viewController: The `UIViewController` potentially hosting a SwiftUI view
    /// - Returns: The extracted view name or `nil`
    func extractName(from viewController: UIViewController) -> String? {
        // We ignore UIKit container view controllers
        if Bundle(for: type(of: viewController)).dd.isUIKit {
            return nil
        }

        // Skip known container controllers that shouldn't be tracked
        let className = NSStringFromClass(type(of: viewController))

        if shouldSkipViewController(viewController: viewController, className: className) {
            return nil
        }

        let controllerType = ControllerType(from: className)

        // Reflector to inspect the view controller's internals
        let reflector = createReflector(viewController)

        return extractViewName(
            from: viewController,
            controllerType: controllerType,
            withReflector: reflector
        )
    }

    private func extractViewName(
        from viewController: UIViewController,
        controllerType: ControllerType,
        withReflector reflector: TopLevelReflector
    ) -> String? {
        switch controllerType {
        case .hostingController:
            switch resolvePage(at: [.hostingControllerRootView, .hostingControllerModifiedContent, .hostingControllerBase, .hostingControllerAnyView], with: reflector) {
            case .page(let name):
                return name
            case .manuallyTracked:
                return nil
            case .unresolved:
                break
            }

            // TODO: RUM-9892 - Implement more robust fallback identifiers
            if SwiftUIViewPath.hostingControllerBase.traverse(with: reflector) != nil {
                return extractFallbackViewName(from: typeDescription(of: viewController))
            }

        case .navigationStackHostingController:
            switch resolvePage(at: [.navigationStackContent, .navigationStackBase], with: reflector) {
            case .page(let name):
                return name
            case .manuallyTracked:
                return nil
            case .unresolved:
                break
            }

            // The root of a `NavigationStack` is hosted without its type: only SwiftUI's own containers are reachable.
            // TODO: RUM-9892 - Implement more robust fallback identifiers
            if SwiftUIViewPath.navigationStackAnyView.traverse(with: reflector) != nil {
                return extractFallbackViewName(from: typeDescription(of: viewController))
            }

        case .modal:
            if case .page(let name) = resolvePage(at: [.sheetContent], with: reflector) {
                return name
            }

        case .unknown:
            break
        }

        return nil
    }

    /// Returns the first page found along `paths`. A path whose value holds no app-defined type
    /// (only SwiftUI containers or type-erased views) is skipped.
    private func resolvePage(at paths: [SwiftUIViewPath], with reflector: TopLevelReflector) -> SwiftUIViewTypeResolution {
        for path in paths {
            guard let output = path.traverse(with: reflector) else {
                continue
            }
            let resolution = resolvePage(fromTypeDescription: String(reflecting: type(of: output)))
            if resolution != .unresolved {
                return resolution
            }
        }
        return .unresolved
    }

    // MARK: - Helpers

    /// Resolves the page from a fully qualified type description (`String(reflecting:)`).
    /// Modifiers (`ModifiedContent`) and SwiftUI wrappers (`LazyView`, `SheetContent`, `Optional`,
    /// `ParameterizedLazyView`, `AnyViewStorage`) are unwrapped to their content; generic pages keep their own name.
    internal func resolvePage(fromTypeDescription description: String) -> SwiftUIViewTypeResolution {
        return SwiftUIViewTypeName(parsing: description)?.resolvePage() ?? .unresolved
    }

    private static let hostingControllerPattern: NSRegularExpression? = {
        try? NSRegularExpression(pattern: "UIHostingController<([A-Za-z0-9_]+)>")
    }()

    private static let navigationStackPattern: NSRegularExpression? = {
        try? NSRegularExpression(pattern: "NavigationStackHostingController<([A-Za-z0-9_]+)>")
    }()

    private static let HostingControllerFallbackViewName = "AutoTracked_HostingController_Fallback"
    private static let NavigationStackControllerFallbackViewName = "AutoTracked_NavigationStackController_Fallback"

    /// Extracts a fallback view name when reflection-based extraction fails.
    /// This method attempts to extract a reasonable name from the controller's description
    /// when our primary reflection-based methods cannot identify the hosted SwiftUI view.
    internal func extractFallbackViewName(from viewControllerDescription: String) -> String {
        // For generic `AnyView` containers, return the full description as it's
        // already the most informative name available
        if viewControllerDescription == "NavigationStackHostingController<AnyView>" || viewControllerDescription == "UIHostingController<AnyView>" {
            return viewControllerDescription
        }

        // For UIHostingController<SomeView>, extract `SomeView` as the name
        if let viewName = extractGenericViewName(from: viewControllerDescription, using: Self.hostingControllerPattern) {
            return viewName
        }

        // For NavigationStackHostingController<SomeView>, extract `SomeView` as the name
        if let viewName = extractGenericViewName(from: viewControllerDescription, using: Self.navigationStackPattern) {
            return viewName
        }

        // When no specific view name can be extracted,
        // return a generic fallback name based on the controller type
        return viewControllerDescription.contains("UIHostingController") ? Self.HostingControllerFallbackViewName : Self.NavigationStackControllerFallbackViewName
    }

    private func extractGenericViewName(from description: String, using pattern: NSRegularExpression?) -> String? {
        guard let pattern else {
            return nil
        }

        if let match = pattern.firstMatch(
            in: description,
            options: [],
            range: NSRange(description.startIndex..<description.endIndex, in: description)
        ),
           let range = Range(match.range(at: 1), in: description) {
            return String(description[range])
        }

        return nil
    }

    internal func shouldSkipViewController(viewController: UIViewController, className: String) -> Bool {
        // Skip TabBar controllers
        if className == "SwiftUI.UIKitTabBarController" {
            return true
        }

        if className == "_TtGC7SwiftUI19UIHostingControllerVVS_7TabItem8RootView_" {
            return true
        }

        if className == "SwiftUI.TabHostingController" {
            return true
        }

        // Skip Navigation controllers
        if viewController is UINavigationController {
            return true
        }

        if className == "SwiftUI.NotifyingMulticolumnSplitViewController" {
            return true
        }

        return false
    }

    private func typeDescription(of object: Any) -> String {
        return String(describing: type(of: object))
    }
}
