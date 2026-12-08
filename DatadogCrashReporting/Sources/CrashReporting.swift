/*
 * Unless explicitly stated otherwise all files in this repository are licensed under the Apache License Version 2.0.
 * This product includes software developed at Datadog (https://www.datadoghq.com/).
 * Copyright 2019-Present Datadog, Inc.
 */

import Foundation
import DatadogInternal

/// Enable iOS Crash Reporting and Error Tracking to get comprehensive crash reports and
/// error trends with Real User Monitoring. With this feature, you can access:
///
/// - Aggregated iOS crash dashboards and attributes
/// - Symbolicated iOS crash reports
/// - Trend analysis with iOS error tracking
///
/// In order to symbolicate your stack traces, find and upload your .dSYM files to Datadog.
/// Then, verify your configuration by running a test crash and restarting your application.
///
/// Your crash reports appear in [Error Tracking](https://app.datadoghq.com/rum/error-tracking).
public final class CrashReporting {
    /// Crash Reporting configuration.
    public struct Configuration {
        /// Resolve crash stack frames to function/method names **on-device**, at crash time,
        /// using the symbols already present in the binary (no dSYM upload required).
        ///
        /// When `true` (default), crash reports contain readable function names even when no
        /// dSYM has been uploaded. When `false`, frames carry raw addresses only and rely on
        /// server-side symbolication with an uploaded dSYM.
        public var symbolicateInProcess: Bool

        /// Also catch crashes through a Mach exception handler (`EXC_BAD_ACCESS`, `EXC_BAD_INSTRUCTION`,
        /// `EXC_BREAKPOINT`, ...), in addition to the signal handler.
        ///
        /// The kernel delivers a hardware exception to Mach exception handlers before it turns it into a signal,
        /// so crashes like segmentation faults and Swift runtime traps are recorded first, whichever signal handler
        /// another library (or crash reporter) has installed. Crashes raised as signals by the process itself
        /// (`abort()`, uncaught `NSException`, uncaught C++ exception) are not Mach exceptions and are unaffected.
        ///
        /// Disabled by default. Mach exception handling is not active while a debugger is attached.
        ///
        /// - Important: do not enable it in an app that recovers from hardware exceptions at runtime, for example
        ///   through a language runtime that turns invalid memory accesses into catchable errors (such as a Go core
        ///   built with gomobile, or Mono / .NET). The Mach handler sees such an exception before the runtime does:
        ///   it is recorded as a crash although the app keeps running, and crash reporting is turned off for the rest
        ///   of the process, so a later real crash is not recorded.
        public var handlesMachExceptions: Bool

        /// Keep the crash handlers in place once crash reporting is enabled: other code in the app (for example
        /// another crash reporter) can no longer replace or reset the crash signal handlers, the uncaught
        /// `NSException` handler or the C++ terminate handler; its attempts are recorded instead, and it is told
        /// that its handler is installed. Uncaught C++ exceptions are also reported with the stack of their throw
        /// site when the crash reporter could not capture it at throw time.
        ///
        /// Crash reporting still passes each crash on, once recorded, to the handler that was installed before it
        /// was enabled or, if another one was installed since, to that one: another crash reporter still receives
        /// crashes, after this one.
        ///
        /// Disabled by default. `SIGPIPE` is not affected.
        ///
        /// - Important: do not enable it in an app that installs its own handler for crash signals after crash
        ///   reporting is enabled and relies on it at runtime (for example a runtime that recovers from invalid
        ///   memory accesses): that handler is no longer installed.
        public var takesOverCrashHandlers: Bool

        /// Send a crash beacon when the app crashes in the foreground.
        ///
        /// A crash beacon is a small request (under 8 KB, with the top of the crashed thread's stack
        /// unless ``crashBeaconStackEnabled`` is `false`) sent while the crash takes the process
        /// down, so the crash is counted even if the app is never opened again. The full
        /// report still follows on the next launch. The crash waits for the beacon at most 1 second
        /// (adjustable from the console between 0.5 and 2 seconds): a crash on the main thread shows
        /// as a short freeze before the app closes. The console can turn beacons off per
        /// application, but cannot turn them on when this is `false`.
        ///
        /// Defaults to `false`. Beacons are only sent with tracking consent granted, for a session
        /// RUM tracks, and never while a debugger is attached.
        public var crashBeaconEnabled: Bool

        /// Have the crash beacon carry the top of the crashed thread's stack: up to 32 frames, in the
        /// lines of the full report (with function names when ``symbolicateInProcess`` is on), and the
        /// images they are in. Frames are dropped from the bottom to keep the beacon under 8 KB.
        ///
        /// The stack is recorded on the crashed thread from the one KSCrash walks for the report,
        /// without allocating or locking, and resolved on the beacon's thread.
        ///
        /// Defaults to `true`. Only used when ``crashBeaconEnabled`` is `true`.
        public var crashBeaconStackEnabled: Bool

        /// Creates a Crash Reporting configuration.
        /// - Parameters:
        ///   - symbolicateInProcess: see ``symbolicateInProcess``. Defaults to `true`.
        ///   - handlesMachExceptions: see ``handlesMachExceptions``. Defaults to `false`.
        ///   - takesOverCrashHandlers: see ``takesOverCrashHandlers``. Defaults to `false`.
        ///   - crashBeaconEnabled: see ``crashBeaconEnabled``. Defaults to `false`.
        ///   - crashBeaconStackEnabled: see ``crashBeaconStackEnabled``. Defaults to `true`.
        public init(
            symbolicateInProcess: Bool = true,
            handlesMachExceptions: Bool = false,
            takesOverCrashHandlers: Bool = false,
            crashBeaconEnabled: Bool = false,
            crashBeaconStackEnabled: Bool = true
        ) {
            self.symbolicateInProcess = symbolicateInProcess
            self.handlesMachExceptions = handlesMachExceptions
            self.takesOverCrashHandlers = takesOverCrashHandlers
            self.crashBeaconEnabled = crashBeaconEnabled
            self.crashBeaconStackEnabled = crashBeaconStackEnabled
        }
    }

    /// Initializes the Datadog Crash Reporter using the default `KSCrash` plugin.
    /// - Parameters:
    ///   - configuration: Crash Reporting configuration (in-process symbolication is on by default).
    ///   - core: the SDK core instance.
    public static func enable(
        with configuration: Configuration = .init(),
        in core: DatadogCoreProtocol = CoreRegistry.default
    ) {
        do {
            try runOnMainThreadSync {
                try enableOrThrow(
                    with: KSCrashPlugin(
                        telemetry: core.telemetry,
                        symbolicateInProcess: configuration.symbolicateInProcess,
                        handlesMachExceptions: configuration.handlesMachExceptions,
                        takesOverCrashHandlers: configuration.takesOverCrashHandlers
                    ),
                    in: core,
                    crashBeaconEnabled: configuration.crashBeaconEnabled,
                    crashBeaconStackEnabled: configuration.crashBeaconStackEnabled,
                    symbolicateInProcess: configuration.symbolicateInProcess
                )
            }
        } catch let error {
            consolePrint("\(error)", .error)
        }
    }

    /// Initializes the Datadog Crash Reporter with a custom Crash Reporting Plugin.
    ///
    /// The custom plugin will be responsible for:
    /// - Provide crash report
    /// - Store context data associated with crashes
    /// - Provide backtraces
    public static func enable(with plugin: @autoclosure () throws -> CrashReportingPlugin, in core: DatadogCoreProtocol = CoreRegistry.default) {
        do {
            // To ensure the correct registration order between Core and Features,
            // the entire initialization flow is synchronized on the main thread.
            try runOnMainThreadSync {
                try enableOrThrow(with: try plugin(), in: core)
            }
        } catch let error {
            consolePrint("\(error)", .error)
        }
    }

    internal static func enableOrThrow(
        with makePlugin: @autoclosure () throws -> CrashReportingPlugin,
        in core: DatadogCoreProtocol,
        processingDelay: TimeInterval = CrashReportingFeature.defaultProcessingDelay,
        crashBeaconEnabled: Bool = false,
        crashBeaconStackEnabled: Bool = true,
        symbolicateInProcess: Bool = true,
        beaconDirectory: URL = CrashBeacon.directory
    ) throws {
        guard !(core is NOPDatadogCore) else {
            throw ProgrammerError(
                description: "Datadog SDK must be initialized before calling `CrashReporting.enable()`."
            )
        }
        // FLASHCAT FORK - registering a second Feature would replace the first one, and a second plugin over the same
        // reports would answer `crashedLastLaunch` and count unread launches again: checked before the plugin is made.
        guard core.get(feature: CrashReportingFeature.self) == nil else {
            throw ProgrammerError(description: "Crash reporting is already enabled.")
        }

        // FLASHCAT FORK - the beacon's signal handler goes in once the core is valid and before KSCrash's
        // (made by `makePlugin()`), so that KSCrash re-raises into it once the crash report is written.
        // One crash id per process ties the beacon to the report: a beacon installed by an earlier call
        // whose plugin failed keeps its own id, so the reports take that one.
        let beacon = CrashBeacon.install(
            crashId: UUID().uuidString.lowercased(),
            enabled: crashBeaconEnabled,
            recordsStack: crashBeaconStackEnabled,
            symbolicateInProcess: symbolicateInProcess,
            directory: beaconDirectory,
            sender: core as? CrashBeaconRequestSender
        )
        let crashId = beacon?.crashId ?? UUID().uuidString.lowercased()

        let plugin = try makePlugin()

        let contextProvider = CrashContextCoreProvider(crashId: crashId)

        let reporter = CrashReportingFeature(
            crashReportingPlugin: plugin,
            crashContextProvider: contextProvider,
            sender: MessageBusSender(core: core),
            // The beacon goes first and never consumes a message, so the provider sees them all.
            messageReceiver: beacon.map { CombinedFeatureMessageReceiver($0, contextProvider) } ?? contextProvider,
            telemetry: core.telemetry,
            processingDelay: processingDelay,
            beaconDirectory: beaconDirectory
        )

        // The crash context otherwise reaches the crash reporter through several asynchronous hops after the
        // Feature is registered, which can take seconds at launch: a crash in between was recorded without it and
        // then dropped. Write the first one now, before registering, so later updates always replace it.
        if let context = core.currentContext() {
            var initialCrashContext = CrashContext(context, lastLogAttributes: nil)
            initialCrashContext.crashId = crashId // FLASHCAT FORK - see `CrashContext.crashId`
            reporter.inject(initialCrashContext: initialCrashContext)
        }

        try core.register(feature: reporter)

        if let backtraceReporter = plugin.backtraceReporter {
            try core.register(backtraceReporter: backtraceReporter)
        }

        reporter.start()

        core.telemetry.configuration(trackErrors: true)
    }
}

/// Enable iOS Crash Reporting and Error Tracking to get comprehensive crash reports and
/// error trends with Real User Monitoring. With this feature, you can access:
///
/// - Aggregated iOS crash dashboards and attributes
/// - Symbolicated iOS crash reports
/// - Trend analysis with iOS error tracking
///
/// In order to symbolicate your stack traces, find and upload your .dSYM files to Datadog.
/// Then, verify your configuration by running a test crash and restarting your application.
///
/// Your crash reports appear in [Error Tracking](https://app.datadoghq.com/rum/error-tracking).
@available(swift, obsoleted: 1)
@objc(DDCrashReporter)
public final class objc_CrashReporting: NSObject {
    /// Initializes the Datadog Crash Reporter (in-process symbolication on by default).
    @objc
    public static func enable() {
        CrashReporting.enable()
    }

    /// Initializes the Datadog Crash Reporter.
    /// - Parameter symbolicateInProcess: resolve stack frames to function names on-device,
    ///   at crash time, without requiring a dSYM upload.
    @objc
    public static func enable(symbolicateInProcess: Bool) {
        CrashReporting.enable(with: .init(symbolicateInProcess: symbolicateInProcess))
    }

    /// Initializes the Datadog Crash Reporter.
    /// - Parameters:
    ///   - symbolicateInProcess: resolve stack frames to function names on-device,
    ///     at crash time, without requiring a dSYM upload.
    ///   - handlesMachExceptions: also catch crashes through a Mach exception handler,
    ///     see `CrashReporting.Configuration.handlesMachExceptions`.
    @objc
    public static func enable(symbolicateInProcess: Bool, handlesMachExceptions: Bool) {
        CrashReporting.enable(with: .init(symbolicateInProcess: symbolicateInProcess, handlesMachExceptions: handlesMachExceptions))
    }

    /// Initializes the Datadog Crash Reporter.
    /// - Parameters:
    ///   - symbolicateInProcess: resolve stack frames to function names on-device,
    ///     at crash time, without requiring a dSYM upload.
    ///   - handlesMachExceptions: also catch crashes through a Mach exception handler,
    ///     see `CrashReporting.Configuration.handlesMachExceptions`.
    ///   - takesOverCrashHandlers: keep the crash handlers in place once crash reporting is enabled,
    ///     see `CrashReporting.Configuration.takesOverCrashHandlers`.
    @objc
    public static func enable(symbolicateInProcess: Bool, handlesMachExceptions: Bool, takesOverCrashHandlers: Bool) {
        CrashReporting.enable(with: .init(
            symbolicateInProcess: symbolicateInProcess,
            handlesMachExceptions: handlesMachExceptions,
            takesOverCrashHandlers: takesOverCrashHandlers
        ))
    }

    /// Initializes the Datadog Crash Reporter.
    /// - Parameters:
    ///   - symbolicateInProcess: resolve stack frames to function names on-device,
    ///     at crash time, without requiring a dSYM upload.
    ///   - handlesMachExceptions: also catch crashes through a Mach exception handler,
    ///     see `CrashReporting.Configuration.handlesMachExceptions`.
    ///   - takesOverCrashHandlers: keep the crash handlers in place once crash reporting is enabled,
    ///     see `CrashReporting.Configuration.takesOverCrashHandlers`.
    ///   - crashBeaconEnabled: send a crash beacon when the app crashes in the foreground,
    ///     see `CrashReporting.Configuration.crashBeaconEnabled`.
    @objc
    public static func enable(symbolicateInProcess: Bool, handlesMachExceptions: Bool, takesOverCrashHandlers: Bool, crashBeaconEnabled: Bool) {
        CrashReporting.enable(with: .init(
            symbolicateInProcess: symbolicateInProcess,
            handlesMachExceptions: handlesMachExceptions,
            takesOverCrashHandlers: takesOverCrashHandlers,
            crashBeaconEnabled: crashBeaconEnabled
        ))
    }

    /// Initializes the Datadog Crash Reporter.
    /// - Parameters:
    ///   - symbolicateInProcess: resolve stack frames to function names on-device,
    ///     at crash time, without requiring a dSYM upload.
    ///   - handlesMachExceptions: also catch crashes through a Mach exception handler,
    ///     see `CrashReporting.Configuration.handlesMachExceptions`.
    ///   - takesOverCrashHandlers: keep the crash handlers in place once crash reporting is enabled,
    ///     see `CrashReporting.Configuration.takesOverCrashHandlers`.
    ///   - crashBeaconEnabled: send a crash beacon when the app crashes in the foreground,
    ///     see `CrashReporting.Configuration.crashBeaconEnabled`.
    ///   - crashBeaconStackEnabled: have the crash beacon carry the top of the crashed thread's stack,
    ///     see `CrashReporting.Configuration.crashBeaconStackEnabled`.
    @objc
    public static func enable(
        symbolicateInProcess: Bool,
        handlesMachExceptions: Bool,
        takesOverCrashHandlers: Bool,
        crashBeaconEnabled: Bool,
        crashBeaconStackEnabled: Bool
    ) {
        CrashReporting.enable(with: .init(
            symbolicateInProcess: symbolicateInProcess,
            handlesMachExceptions: handlesMachExceptions,
            takesOverCrashHandlers: takesOverCrashHandlers,
            crashBeaconEnabled: crashBeaconEnabled,
            crashBeaconStackEnabled: crashBeaconStackEnabled
        ))
    }
}
