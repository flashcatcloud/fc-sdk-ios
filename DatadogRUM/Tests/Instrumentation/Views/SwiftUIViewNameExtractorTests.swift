/*
 * Unless explicitly stated otherwise all files in this repository are licensed under the Apache License Version 2.0.
 * This product includes software developed at Datadog (https://www.datadoghq.com/).
 * Copyright 2019-Present Datadog, Inc.
 */

import XCTest
import SwiftUI
@testable import DatadogRUM
@testable import DatadogInternal

class SwiftUIViewNameExtractorTests: XCTestCase {
    var extractor: SwiftUIReflectionBasedViewNameExtractor! // swiftlint:disable:this implicitly_unwrapped_optional

    override func setUp() {
        super.setUp()
        extractor = SwiftUIReflectionBasedViewNameExtractor()
    }

    override func tearDown() {
        extractor = nil
        super.tearDown()
    }

    // MARK: - Page Resolution Tests
    func testResolvingPageFromTypeDescription() {
        let testCases: [(String, SwiftUIViewTypeResolution)] = [
            // Format: (String(reflecting:) of the reflected value's type, expected resolution)
            // Window root
            ("SwiftUI.ModifiedContent<SwiftUI.LazyView<App.ContentView>, SwiftUI.RootModifier>", .page("ContentView")),
            // `NavigationLink(value:)` destinations
            ("SwiftUI.ParameterizedLazyView<App.Route, App.DetailView>", .page("DetailView")),
            (
                "SwiftUI.ParameterizedLazyView<App.Route, SwiftUI.ModifiedContent<SwiftUI.ModifiedContent<App.DetailView, "
                + "SwiftUI.TransactionalPreferenceTransformModifier<SwiftUI.NavigationTitleKey>>, SwiftUI._PreferenceTransformModifier<SwiftUI.ToolbarKey>>>",
                .page("DetailView")
            ),
            // `NavigationLink(destination:)` destinations
            ("Swift.Optional<App.DetailScreen>", .page("DetailScreen")),
            ("Swift.Optional<App.ListView<App.Item>>", .page("ListView")),
            ("Swift.Optional<SwiftUI.ModifiedContent<App.DetailView, SwiftUI._EnvironmentKeyWritingModifier<Swift.Optional<App.Model>>>>", .page("DetailView")),
            // Function types in generic arguments (e.g. a closure injected with `.environment`)
            ("SwiftUI.ModifiedContent<App.DetailView, SwiftUI._EnvironmentKeyWritingModifier<Swift.Optional<() -> ()>>>", .page("DetailView")),
            ("SwiftUI.ModifiedContent<App.DetailView, App.Mod<@Sendable () -> ()>>", .page("DetailView")),
            ("SwiftUI.ModifiedContent<App.DetailView, App.Mod<@MainActor @Sendable (App.Route) throws -> Swift.Optional<App.Item>, App.Item>>", .page("DetailView")),
            (
                "Swift.Optional<SwiftUI.ModifiedContent<App.DetailView, SwiftUI.AlertModifier<SwiftUI.ModifiedContent<SwiftUI.EmptyView, "
                + "SwiftUI.ActionsModifier>, SwiftUI.EmptyView>>>",
                .page("DetailView")
            ),
            // Sheets and full screen covers
            ("SwiftUI.SheetContent<App.SettingsPage>", .page("SettingsPage")),
            (
                "SwiftUI.SheetContent<SwiftUI.ModifiedContent<SwiftUI.ModifiedContent<App.SettingsPage, SwiftUI._PaddingLayout>, "
                + "SwiftUI._PreferenceTransformModifier<SwiftUI.PresentationOptionsPreferenceKey>>>",
                .page("SettingsPage")
            ),
            // Type-erased content
            ("SwiftUI.AnyViewStorage<SwiftUI.ModifiedContent<App.DetailView, SwiftUI._PaddingLayout>>", .page("DetailView")),
            // Nested, private and local types
            ("Swift.Optional<App.Outer.InnerView>", .page("Outer.InnerView")),
            ("Swift.Optional<App.(unknown context at $10433cfb0).PrivateView>", .page("PrivateView")),
            ("App.(unknown context at $10433cf60).(unknown context at $10433cf68).LocalView", .page("LocalView")),
            // Metatypes
            ("App.DetailView.Type", .page("DetailView")),
            // Already tracked with `.trackRUMView(name:)`
            ("Swift.Optional<SwiftUI.ModifiedContent<App.DetailView, DatadogRUM.RUMViewModifier>>", .manuallyTracked),
            ("SwiftUI.ModifiedContent<SwiftUI.ModifiedContent<App.DetailView, DatadogRUM.RUMViewModifier>, SwiftUI._PaddingLayout>", .manuallyTracked),
            // No app-defined page
            ("SwiftUI.AnyView", .unresolved),
            ("SwiftUI._VariadicView.Tree<SwiftUI._VStackLayout, SwiftUI._VariadicView_Children>", .unresolved),
            ("Swift.Optional<SwiftUI.Text>", .unresolved),
            ("SwiftUI.VStack<SwiftUI.TupleView<(SwiftUI.Text, App.DetailView)>>", .unresolved),
            ("(App.Route) -> App.DetailView", .unresolved),
            ("", .unresolved),
            ("SwiftUI.ModifiedContent<App.DetailView", .unresolved),
        ]

        for (input, expected) in testCases {
            XCTAssertEqual(extractor.resolvePage(fromTypeDescription: input), expected, "Failed to resolve: \(input)")
        }
    }

    func testResolvingPageFromRuntimeTypes() {
        guard #available(iOS 16.0, tvOS 16.0, *) else {
            return
        }

        func resolve<V>(_ view: V) -> SwiftUIViewTypeResolution {
            return extractor.resolvePage(fromTypeDescription: String(reflecting: type(of: view)))
        }

        XCTAssertEqual(resolve(PageView()), .page("PageView"))
        XCTAssertEqual(resolve(OrderPage()), .page("OrderPage"))
        XCTAssertEqual(resolve(PageView().padding().navigationTitle("Title").task {}), .page("PageView"))
        XCTAssertEqual(resolve(PageView().navigationTitle("Title")), .page("PageView"))
        XCTAssertEqual(resolve(PageView().onAppear {}), .page("PageView"))
        XCTAssertEqual(resolve(PageView().frame(maxWidth: .infinity)), .page("PageView"))
        XCTAssertEqual(resolve(PageView().background(Color.gray)), .page("PageView"))
        XCTAssertEqual(resolve(PageView().toolbar { ToolbarItem { Text("item") } }), .page("PageView"))
        XCTAssertEqual(resolve(PageView().environmentObject(PageModel())), .page("PageView"))
        XCTAssertEqual(resolve(PageView().environment(\.pageAction, {})), .page("PageView"))
        XCTAssertEqual(resolve(Optional(GenericPageView<PageModel>())), .page("GenericPageView"))
        XCTAssertEqual(resolve(PageNamespace.NestedView()), .page("PageNamespace.NestedView"))
        XCTAssertEqual(resolve(PrivatePageView()), .page("PrivatePageView"))
        XCTAssertEqual(resolve(PageView().trackRUMView(name: "Manual")), .manuallyTracked)
        XCTAssertEqual(resolve(PageView().trackRUMView(name: "Manual").padding()), .manuallyTracked)
        XCTAssertEqual(resolve(AnyView(PageView())), .unresolved)
        XCTAssertEqual(resolve(Text("text")), .unresolved)
        XCTAssertEqual(resolve(VStack { PageView() }), .unresolved)
    }

    func testFallbackViewNameExtraction() {
        let testCases: [(String, String)] = [
            // Format: (input, expectedExtractedName)
            // Hosting Controller cases
            ("UIHostingController<HomeView>", "HomeView"),
            ("UIHostingController<AnyView>", "UIHostingController<AnyView>"),
            ("UIHostingController<ModifiedContent<ModifiedContent<Element, NavigationColumnModifier>, StyleContextWriter<SidebarStyleContext>>>", "AutoTracked_HostingController_Fallback"),
            // Navigation Stack Hosting Controller cases
            ("NavigationStackHostingController<DetailView>", "DetailView"),
            ("NavigationStackHostingController<AnyView>", "NavigationStackHostingController<AnyView>"),
            ("NavigationStackHostingController<ModifiedContent<ModifiedContent<Element, NavigationColumnModifier>, StyleContextWriter<SidebarStyleContext>>>", "AutoTracked_NavigationStackController_Fallback")
        ]

        for (input, expected) in testCases {
            // Use the internal method directly
            let result = extractor.extractFallbackViewName(from: input)
            XCTAssertEqual(result, expected, "Failed to extract fallback name from: \(input)")
        }
    }

    // MARK: - SwiftUIViewPath Tests
    func testSwiftUIViewPathComponents() {
        // HostingController cases
        XCTAssertEqual(
            SwiftUIViewPath.hostingControllerModifiedContent.pathComponents,
            [.host, .rootView, .content, .storage, .view]
        )
        XCTAssertEqual(
            SwiftUIViewPath.hostingControllerRootView.pathComponents,
            [.host, .rootView, .content, .storage, .view, .content, .storage, .view, .content, .content]
        )
        XCTAssertEqual(
            SwiftUIViewPath.hostingControllerBase.pathComponents,
            [.host, .rootView]
        )
        XCTAssertEqual(
            SwiftUIViewPath.hostingControllerAnyView.pathComponents,
            [.host, .rootView, .storage]
        )
        // NavigationStack cases
        XCTAssertEqual(
            SwiftUIViewPath.navigationStackBase.pathComponents,
            [.host, .rootView, .storage, .view, .content, .content, .content]
        )
        XCTAssertEqual(
            SwiftUIViewPath.navigationStackContent.pathComponents,
            [.host, .rootView, .storage, .view, .content, .content, .content, .content, .list, .item, .type]
        )
        XCTAssertEqual(
            SwiftUIViewPath.navigationStackAnyView.pathComponents,
            [.host, .rootView, .storage, .view, .content, .content, .content, .root]
        )
        // Modal case
        XCTAssertEqual(
            SwiftUIViewPath.sheetContent.pathComponents,
            [.host, .rootView, .storage, .view, .content]
        )
    }

    // MARK: - Controller Detection Tests
    @available(iOS 13.0, tvOS 13.0, *)
    func testDetectControllerType() {
        // Define test cases with controller, class name and expected controller type
        let testCases: [(String, ControllerType)] = [
            // Format: (controller, className, expectedType)
            ("_TtGC7SwiftUI19UIHostingController", .hostingController),
            ("SwiftUI.UIKitNavigationController", .navigationStackHostingController),
            ("NavigationStackHostingController", .navigationStackHostingController),
            ("_TtGC7SwiftUI29PresentationHostingController", .modal),
            ("UIViewController", .unknown)
        ]

        for (className, expectedType) in testCases {
            XCTAssertEqual(ControllerType(from: className), expectedType, "Controller type detection failed for: \(className)")
        }
    }

    func testShouldSkipViewController() {
        let navigationController = UINavigationController()
        let mockViewController = UIViewController()

        // Test cases with controller and class name
        let testCases: [(UIViewController, String, Bool)] = [
            // Format: (controller, className, expectedShouldSkipResult)
            // TabBarController cases
            (mockViewController, "SwiftUI.UIKitTabBarController", true),
            (mockViewController, "SwiftUI.TabHostingController", true),
            (mockViewController, "_TtGC7SwiftUI19UIHostingControllerVVS_7TabItem8RootView_", true),
            // NavigationController case
            (navigationController, navigationController.canonicalClassName, true),
            // Other ViewControllers cases
            (mockViewController, "SwiftUI.NotifyingMulticolumnSplitViewController", true),
            (mockViewController, mockViewController.canonicalClassName, false),
        ]

        for (controller, className, expectedResult) in testCases {
            let result = extractor.shouldSkipViewController(viewController: controller, className: className)
            XCTAssertEqual(result, expectedResult, "Skip logic failed for \(className)")
        }
    }

    func testExtractNameFilteringForUIKitControllers() {
        let tabbar = UITabBarController()
        let pageViewController = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal)
        let splitViewController = UISplitViewController()

        // Should return nil for UIKit bundle controllers
        XCTAssertNil(extractor.extractName(from: tabbar))
        XCTAssertNil(extractor.extractName(from: pageViewController))
        XCTAssertNil(extractor.extractName(from: splitViewController))

        if #available(iOS 13.0, tvOS 13.0, *) {
            let hostingController = UIHostingController(rootView: EmptyView())
            XCTAssertNotNil(hostingController)
        }
    }
}

// MARK: - Pages used to read real SwiftUI type names

@available(iOS 13.0, tvOS 13.0, *)
private struct PageView: View {
    var body: some View { Text("page") }
}

@available(iOS 13.0, tvOS 13.0, *)
private struct OrderPage: View {
    var body: some View { Text("order") }
}

@available(iOS 13.0, tvOS 13.0, *)
private struct GenericPageView<Model>: View {
    var body: some View { Text("generic") }
}

@available(iOS 13.0, tvOS 13.0, *)
private enum PageNamespace {
    struct NestedView: View {
        var body: some View { Text("nested") }
    }
}

@available(iOS 13.0, tvOS 13.0, *)
private struct PrivatePageView: View {
    var body: some View { Text("private") }
}

@available(iOS 13.0, tvOS 13.0, *)
private final class PageModel: ObservableObject {}

@available(iOS 13.0, tvOS 13.0, *)
private struct PageActionKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

@available(iOS 13.0, tvOS 13.0, *)
private extension EnvironmentValues {
    var pageAction: (() -> Void)? {
        get { self[PageActionKey.self] }
        set { self[PageActionKey.self] = newValue }
    }
}
