// swift-tools-version: 5.9

import PackageDescription
import Foundation

// If the `OTEL_SWIFT` environment variable is set, `dd-sdk-ios` will be compiled against `OpenTelemetryApi`
// from https://github.com/open-telemetry/opentelemetry-swift, which includes the full OpenTelemetry SDK.
// Otherwise, it will use our lightweight mirror from https://github.com/DataDog/opentelemetry-swift-packages.
//
// This split is driven by feedback from https://github.com/DataDog/dd-sdk-ios/issues/1877, where
// users reported that fetching the full OpenTelemetry SDK significantly increased dependency size.
//
// By using this environment variable, `dd-sdk-ios` consumers can choose whether to depend on the entire
// OpenTelemetry SDK or just the API. This remains necessary until OpenTelemetry officially separates
// the API and SDK packages (see https://github.com/open-telemetry/opentelemetry-swift/issues/486).
let useOTelSwiftPackage = ProcessInfo.processInfo.environment["OTEL_SWIFT"] != nil

// `dd-sdk-ios` supports a broader range of platform versions than `OpenTelemetryApi`.
// When compiled in `OTEL_SWIFT` mode, we need to adjust the supported platforms accordingly.
let platforms: [SupportedPlatform] = useOTelSwiftPackage ?
    [.iOS(.v13), .tvOS(.v13), .macOS(.v12), .watchOS(.v7)] :
    [.iOS(.v12), .tvOS(.v12), .macOS(.v12), .watchOS(.v7)]

let internalSwiftSettings: [SwiftSetting] = ProcessInfo.processInfo.environment["DD_BENCHMARK"] != nil ?
    [.define("DD_BENCHMARK")] : []

let package = Package(
    name: "Flashcat",
    platforms: platforms,
    products: [
        .library(
            name: "FlashcatCore",
            targets: ["DatadogCore"]
        ),
        .library(
            name: "FlashcatLogs-NoOp",
            targets: ["DatadogLogs"]
        ),
        .library(
            name: "FlashcatTrace",
            targets: ["DatadogTrace"]
        ),
        .library(
            name: "FlashcatRUM",
            targets: ["DatadogRUM"]
        ),
        .library(
            name: "FlashcatCrashReporting",
            targets: ["DatadogCrashReporting"]
        ),
        .library(
            name: "FlashcatWebViewTracking",
            targets: ["DatadogWebViewTracking"]
        ),
        .library(
            name: "FlashcatSessionReplay-NoOp",
            targets: ["DatadogSessionReplay"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/kstenerud/KSCrash.git", exact: "2.5.1"),
        .package(url: "https://github.com/open-telemetry/opentelemetry-swift-core", .upToNextMinor(from: "2.3.0")),
    ],
    targets: [
        .target(
            name: "DatadogCore",
            dependencies: [
                .target(name: "DatadogInternal"),
                .target(name: "DatadogPrivate"),
            ],
            path: "DatadogCore",
            sources: ["Sources"],
            resources: [
                .copy("Resources/PrivacyInfo.xcprivacy")
            ],
            swiftSettings: [.define("SPM_BUILD")] + internalSwiftSettings
        ),
        .target(
            name: "DatadogPrivate",
            path: "DatadogCore/Private"
        ),

        .target(
            name: "DatadogInternal",
            path: "DatadogInternal/Sources",
            swiftSettings: internalSwiftSettings
        ),
        .testTarget(
            name: "DatadogInternalTests",
            dependencies: [
                .target(name: "DatadogInternal"),
                .target(name: "TestUtilities"),
            ],
            path: "DatadogInternal/Tests"
        ),

        .target(
            name: "DatadogLogs",
            dependencies: [
                .target(name: "DatadogInternal"),
            ],
            path: "DatadogLogs/Sources",
            swiftSettings: [.define("FC_NOOP_LOGS")]
        ),
        // DatadogLogsTests excluded from SPM: the DatadogLogs target is compiled No-Op here
        // (FC_NOOP_LOGS), but these tests assert the real Logs behavior, so `swift test` would
        // fail against the No-Op module. Real Logs tests run via the Xcode project (make test-ios).
        // .testTarget(
        //     name: "DatadogLogsTests",
        //     dependencies: [
        //         .target(name: "DatadogLogs"),
        //         .target(name: "TestUtilities"),
        //     ],
        //     path: "DatadogLogs/Tests"
        // ),

        .target(
            name: "DatadogTrace",
            dependencies: [
                .target(name: "DatadogInternal"),
                .product(name: "OpenTelemetryApi", package: "opentelemetry-swift-core")
            ],
            path: "DatadogTrace/Sources"
        ),
        .testTarget(
            name: "DatadogTraceTests",
            dependencies: [
                .target(name: "DatadogTrace"),
                .target(name: "TestUtilities"),
            ],
            path: "DatadogTrace/Tests"
        ),

        .target(
            name: "DatadogRUM",
            dependencies: [
                .target(name: "DatadogInternal"),
            ],
            path: "DatadogRUM",
            sources: ["Sources"],
            resources: [
                .copy("Resources/PrivacyInfo.xcprivacy")
            ]
        ),
        .testTarget(
            name: "DatadogRUMTests",
            dependencies: [
                .target(name: "DatadogRUM"),
                .target(name: "TestUtilities"),
            ],
            path: "DatadogRUM/Tests"
        ),

        .target(
            name: "DatadogCrashReporting",
            dependencies: [
                .target(name: "DatadogInternal"),
                .target(name: "DatadogCrashReportingPrivate"),
                .product(name: "Recording", package: "KSCrash"),
                .product(name: "Filters", package: "KSCrash")
            ],
            path: "DatadogCrashReporting",
            sources: ["Sources"],
            resources: [
                .copy("Resources/PrivacyInfo.xcprivacy")
            ],
            swiftSettings: [.define("SPM_BUILD")]
        ),
        .target(
            name: "DatadogCrashReportingPrivate",
            dependencies: [
                // FLASHCAT FORK - the crash beacon reads the crashed thread's stack from KSCrash's callback.
                .product(name: "Recording", package: "KSCrash")
            ],
            path: "DatadogCrashReporting/Private"
        ),
        .testTarget(
            name: "DatadogCrashReportingTests",
            dependencies: [
                .target(name: "DatadogCrashReporting"),
                .target(name: "TestUtilities"),
            ],
            path: "DatadogCrashReporting/Tests"
        ),

        .target(
            name: "DatadogWebViewTracking",
            dependencies: [
                .target(name: "DatadogInternal"),
            ],
            path: "DatadogWebViewTracking/Sources"
        ),
        .testTarget(
            name: "DatadogWebViewTrackingTests",
            dependencies: [
                .target(name: "DatadogWebViewTracking"),
                .target(name: "TestUtilities"),
            ],
            path: "DatadogWebViewTracking/Tests"
        ),

        .target(
            name: "DatadogSessionReplay",
            dependencies: ["DatadogInternal"],
            path: "DatadogSessionReplay/Sources",
            swiftSettings: [.define("FC_NOOP_SESSION_REPLAY")]
        ),
        // DatadogSessionReplayTests excluded from SPM: the DatadogSessionReplay target is compiled
        // No-Op here (FC_NOOP_SESSION_REPLAY), but these tests assert the real Session Replay
        // behavior, so `swift test` would fail against the No-Op module. Real tests run via the
        // Xcode project (make test-ios).
        // .testTarget(
        //     name: "DatadogSessionReplayTests",
        //     dependencies: [
        //         .target(name: "DatadogSessionReplay"),
        //         .target(name: "TestUtilities"),
        //     ],
        //     path: "DatadogSessionReplay/Tests",
        //     resources: [
        //         .process("Resources/Assets.xcassets")
        //     ]
        // ),
        
        // DatadogProfiling and DatadogFlags are disabled for Flashcat.
        // Before enabling DatadogProfiling: its Mach sampling profiler reads memory under its own SIGSEGV/SIGBUS
        // handler and recovers from faults with `siglongjmp`. With `CrashReporting.Configuration.takesOverCrashHandlers`
        // that handler is recorded but never installed, so a faulting read crashes the app; with `handlesMachExceptions`
        // the fault is recorded as a crash before the handler runs. Both options must stay off in an app that profiles.
        // .target(
        //     name: "DatadogProfiling",
        //     dependencies: [
        //         .target(name: "DatadogInternal"),
        //         .target(name: "DatadogMachProfiler")
        //     ],
        //     path: "DatadogProfiling/Sources",
        //     resources: [
        //         .copy("Resources/PrivacyInfo.xcprivacy")
        //     ],
        //     swiftSettings: internalSwiftSettings
        // ),
        // .target(
        //     name: "DatadogMachProfiler",
        //     path: "DatadogProfiling/Mach",
        //     cxxSettings: [.unsafeFlags(["-std=c++17"])]
        // ),
        // .testTarget(
        //     name: "DatadogProfilingTests",
        //     dependencies: [
        //         .target(name: "DatadogMachProfiler"),
        //         .target(name: "DatadogProfiling"),
        //         .target(name: "TestUtilities"),
        //     ],
        //     path: "DatadogProfiling/Tests",
        //     swiftSettings: [.interoperabilityMode(.Cxx)] + internalSwiftSettings
        // ),
        //
        // .target(
        //     name: "DatadogFlags",
        //     dependencies: [
        //         .target(name: "DatadogInternal"),
        //     ],
        //     path: "DatadogFlags/Sources"
        // ),
        // .testTarget(
        //     name: "DatadogFlagsTests",
        //     dependencies: [
        //         .target(name: "DatadogFlags"),
        //         .target(name: "TestUtilities"),
        //     ],
        //     path: "DatadogFlags/Tests"
        // ),

        .target(
            name: "TestUtilities",
            dependencies: [
                .target(name: "DatadogCore"),
                .target(name: "DatadogPrivate"),
                .target(name: "DatadogInternal"),
                .target(name: "DatadogLogs"),
                .target(name: "DatadogRUM"),
                .target(name: "DatadogSessionReplay"),
                .target(name: "DatadogTrace"),
                .target(name: "DatadogCrashReporting"),
                .target(name: "DatadogWebViewTracking")
            ],
            path: "TestUtilities/Sources",
            swiftSettings: [.define("SPM_BUILD")] + internalSwiftSettings
        )
    ]
)

// If the `DD_TEST_UTILITIES_ENABLED` development ENV is set, export additional utility packages.
// To set this ENV for Xcode projects that fetch this package locally, use `open --env DD_TEST_UTILITIES_ENABLED path/to/<project or workspace>`.
if ProcessInfo.processInfo.environment["DD_TEST_UTILITIES_ENABLED"] != nil {
    package.products.append(
        .library(
            name: "FlashcatTestUtilities",
            targets: ["TestUtilities"]
        )
    )
}
