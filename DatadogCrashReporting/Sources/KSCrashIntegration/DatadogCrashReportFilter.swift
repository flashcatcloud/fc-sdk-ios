/*
 * Unless explicitly stated otherwise all files in this repository are licensed under the Apache License Version 2.0.
 * This product includes software developed at Datadog (https://www.datadoghq.com/).
 * Copyright 2019-Present Datadog, Inc.
 */

import Foundation
import Darwin
import DatadogInternal

// swiftlint:disable duplicate_imports
#if COCOAPODS
import KSCrash
#elseif swift(>=6.0)
internal import KSCrashRecording
#else
@_implementationOnly import KSCrashRecording
#endif
// swiftlint:enable duplicate_imports

/// A KSCrash filter that converts crash reports into Datadog's internal format.
///
/// This filter implements KSCrash's `CrashReportFilter` protocol and serves as a
/// transformation layer between KSCrash's raw crash data and Datadog's structured
/// crash report format. It processes crash reports by extracting and restructuring
/// information such as threads, stack traces, binary images, system metadata, and
/// user context.
///
/// ## Processing Pipeline
///
/// 1. Receives raw KSCrash reports
/// 2. Validates report structure
/// 3. Converts to Datadog's `DDCrashReport` format
/// 4. Wraps in `CrashReportDatadog` for further processing
///
/// ## Error Handling
///
/// If a report cannot be converted (invalid format, missing required fields),
/// the original report is passed through and an error is provided to the completion handler.
internal final class DatadogCrashReportFilter: NSObject, CrashReportFilter {
    /// Parse timestamp with fractional seconds support
    /// KSCrash timestamps use ISO8601 format with microsecond precision (e.g., "2025-10-22T14:14:12.007336Z")
    let dateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    let telemetry: Telemetry

    /// When `true`, frames are formatted with the on-device symbol name that KSCrash already
    /// resolved (via `dladdr`), so stacks are human-readable without uploading a dSYM. When
    /// `false`, frames keep the raw `address + base + offset` form for server-side symbolication.
    let symbolicateInProcess: Bool

    init(telemetry: Telemetry = NOPTelemetry(), symbolicateInProcess: Bool = true) {
        self.telemetry = telemetry
        self.symbolicateInProcess = symbolicateInProcess
    }

    /// Filters and converts crash reports to Datadog's format.
    ///
    /// This method processes each report by converting it from KSCrash's format
    /// to Datadog's internal representation. If conversion fails for any report,
    /// the error is reported but processing continues for remaining reports.
    ///
    /// - Parameters:
    ///   - reports: The KSCrash reports to process
    ///   - onCompletion: Completion handler called with converted reports and any error.
    ///                   Receives `nil` for reports if all conversions failed, otherwise
    ///                   receives converted reports array (may include original reports
    ///                   for items that failed conversion).
    func filterReports(
        _ reports: [CrashReport],
        onCompletion: (([CrashReport]?, (Error)?) -> Void)?
    ) {
        do {
            try onCompletion?(reports.map(parse(report:)), nil)
        } catch {
            onCompletion?(reports, error)
        }
    }

    /// Creates a Datadog crash report from a KSCrash report.
    ///
    /// This initializer converts a KSCrash `CrashReport` into Datadog's internal format,
    /// extracting and structuring crash information including threads, binary images,
    /// system metadata, and user context.
    ///
    /// - Parameter report: The KSCrash crash report to convert
    /// - Throws: `CrashReportException` if the report format is invalid or required fields are missing
    func parse(report: CrashReport) throws -> CrashReport {
        // Validate and extract the type-safe report dictionary
        guard let dict = report.untypedValue as? CrashFieldDictionary else {
            throw CrashReportException(description: "KSCrash report untypedValue is not a CrashDictionary")
        }

        let date = try dateFormatter.date(from: dict.value(forKey: .report, .timestamp))

        // Extract required crash and system information
        let system: CrashFieldDictionary = try dict.value(forKey: .system)
        let crash: CrashFieldDictionary = try dict.value(forKey: .crash)

        // Build crash type string from signal information
        // Format: "SIGNAL_NAME (SIGNAL_CODE)" e.g., "SIGSEGV (SEGV_MAPERR)"
        let signalName: String = try crash.valueIfPresent(forKey: .error, .signal, .name) ?? "<unknown>"
        let signalCodeName: String = try signalCodeName(of: crash, signalName: signalName, cpuArch: system.valueIfPresent(forKey: .cpuArch))
        let type = "\(signalName) (\(signalCodeName))"

        // Build metadata with process information
        // Process format: "processName [pid]" or just "[pid]" if name is unavailable
        let meta = try DDCrashReport.Meta(
            incidentIdentifier: dict.value(forKey: .report, .id),
            process: system.valueIfPresent(Int64.self, forKey: .processID).map { id in
                try system.valueIfPresent(String.self, forKey: .processName).map { "\($0) [\(id)]" } ?? "[\(id)]"
            },
            parentProcess: system.valueIfPresent(Int64.self, forKey: .parentProcessID).map { id in
                try system.valueIfPresent(String.self, forKey: .parentProcessName).map { "\($0) [\(id)]" } ?? "[\(id)]"
            },
            path: system.valueIfPresent(forKey: .executablePath),
            codeType: system.valueIfPresent(forKey: .cpuArch),
            exceptionType: signalName,
            exceptionCodes: signalCodeName
        )

        // Extract crash diagnosis message
        let message: String = try crash.valueIfPresent(forKey: .diagnosis) ?? "No crash reason provided"

        // Transform binary images (loaded libraries/frameworks)
        // Extract memory address ranges and distinguish system vs. user libraries
        let binaryImages: [BinaryImage] = try dict.value([CrashFieldDictionary].self, forKey: .binaryImages).compactMap { image in
            guard let path: NSString = try image.valueIfPresent(forKey: .name) else {
                return nil
            }

            let imageAddress: UInt64 = try image.value(forKey: .imageAddress)
            let imageSize: UInt64 = try image.value(forKey: .imageSize)
            let cpuType: cpu_type_t = try image.value(forKey: .cpuType)
            let cpuSubType: cpu_subtype_t = try image.value(forKey: .cpuSubType)
            let architecture = String(cString: kscpu_archForCPU(cpuType, cpuSubType))

            return try BinaryImage(
                libraryName: path.lastPathComponent,
                uuid: image.value(forKey: .uuid),
                architecture: architecture,
                path: path,
                loadAddress: imageAddress,
                maxAddress: imageAddress + imageSize
            )
        }

        var wasTruncated = false

        // Transform thread information with stack traces
        // Each thread contains a backtrace showing the call stack at crash time
        let threads: [DDThread] = try crash.value([CrashFieldDictionary].self, forKey: .threads).map { thread in
            let backtrace: [String] = try thread.value([CrashFieldDictionary].self, forKey: .backtrace, .contents).enumerated().compactMap { index, frame in
                let instructionAddr: Int64 = try frame.value(forKey: .instructionAddr)

                guard
                    let objectAddr: Int64 = try frame.valueIfPresent(forKey: .objectAddr),
                    let objectName: NSString = try frame.valueIfPresent(forKey: .objectName)
                else {
                    return CrashStackFrame.format(index: index, instructionAddress: instructionAddr, image: nil, symbol: nil, telemetry: telemetry)
                }

                // In-process symbolication: KSCrash already resolved the symbol on-device via `dladdr`.
                var symbol: CrashStackFrame.Symbol?
                if symbolicateInProcess,
                   let symbolName: NSString = try frame.valueIfPresent(forKey: .symbolName),
                   let symbolAddr: Int64 = try frame.valueIfPresent(forKey: .symbolAddr) {
                    symbol = (name: symbolName as String, address: symbolAddr)
                }
                return CrashStackFrame.format(
                    index: index,
                    instructionAddress: instructionAddr,
                    image: (name: objectName, address: objectAddr),
                    symbol: symbol,
                    telemetry: telemetry
                )
            }

            let index: Int64 = try thread.value(forKey: .index)
            wasTruncated = try wasTruncated || thread.valueIfPresent(forKey: .backtrace, .truncated) ?? false

            return try DDThread(
                name: "Thread \(index)",
                stack: backtrace.joined(separator: "\n"),
                crashed: thread.value(forKey: .crashed),
                state: nil // TODO: RUMM-1462 Send registers state for crashed thread
            )
        }

        // Extract primary stack trace from crashed thread
        // This is used as the main stack trace for the crash report
        let stack = threads.first(where: { $0.crashed })?.stack
            ?? threads.first?.stack
            ?? "???"

        // Extract injected context.
        // Context is allowed to be missing but not malformed.
        let context = try dict.valueIfPresent(CrashFieldDictionary.self, forKey: .user).map {
            try JSONSerialization.data(withJSONObject: $0)
        }

        return AnyCrashReport(
            DDCrashReport(
                date: date,
                type: type,
                message: message,
                stack: stack,
                threads: threads,
                binaryImages: binaryImages,
                meta: meta,
                wasTruncated: wasTruncated,
                context: context,
                additionalAttributes: nil,
                // Optional details: a malformed one is left out rather than failing the report.
                system: DDCrashReport.System(
                    appVersion: try? system.valueIfPresent(forKey: .bundleShortVersion),
                    appBuild: try? system.valueIfPresent(forKey: .bundleVersion),
                    osName: try? system.valueIfPresent(forKey: .systemName),
                    osVersion: try? system.valueIfPresent(forKey: .systemVersion),
                    osBuild: try? system.valueIfPresent(forKey: .osVersion)
                )
            )
        )
    }
}

// FLASHCAT FORK - one frame of a crash stack, shared by the crash report and the crash beacon so that
// both carry the same lines for the same frames.
internal enum CrashStackFrame {
    typealias Image = (name: NSString, address: Int64)
    typealias Symbol = (name: String, address: Int64)

    /// Formats a frame as `index module 0xINSTR <field> + offset`, the shape the intake parses.
    ///
    /// - Parameters:
    ///   - image: the image the frame is in (its file name and load address), `nil` when it is not known.
    ///   - symbol: the raw symbol and its address, given when symbolicating in process: `<field>` is then
    ///     the demangled function name and the offset counts from it, else the load address and the offset
    ///     counts from the image.
    static func format(index: Int, instructionAddress: Int64, image: Image?, symbol: Symbol?, telemetry: Telemetry) -> String {
        guard let image = image else {
            return String(format: "%-4ld ??? 0x%016llx 0x0 + 0", index, instructionAddress)
        }

        if let symbol = symbol {
            let symbolOffset = instructionAddress >= symbol.address ? instructionAddress - symbol.address : 0
            let readableSymbol = SymbolDemangler.demangle(symbol.name)
            return String(format: "%-4ld %-35@ 0x%016llx %@ + %lld", index, image.name, instructionAddress, readableSymbol, symbolOffset)
        }

        let offset: Int64
        if instructionAddress >= image.address {
            offset = instructionAddress - image.address
        } else {
            offset = 0
            telemetry.error("Invalid image load address, symbolication will fail")
        }

        // Format: frame_index (4 chars left-aligned) + library_name (35 chars left-aligned) + instruction_addr + image_base_addr + offset
        return String(format: "%-4ld %-35@ 0x%016llx 0x%016llx + %lld", index, image.name, instructionAddress, image.address, offset)
    }
}

extension BinaryImage {
    init(
        libraryName: String,
        uuid: String,
        architecture: String,
        path: NSString,
        loadAddress: UInt64,
        maxAddress: UInt64
    ) {
        #if targetEnvironment(simulator)
        // Simulator: system images are in Xcode.app/Contents/Developer/Platforms/ or .simruntime bundles (Xcode 16+)
        let isSystemLibrary = path.contains("/Contents/Developer/Platforms/") || path.contains("simruntime")
        #else
        // Device: user images are in /var/containers/Bundle/Application/, everything else is system
        let isSystemLibrary = !path.contains("/Bundle/Application/")
        #endif
        self.init(
            libraryName: libraryName,
            uuid: uuid,
            architecture: architecture,
            isSystemLibrary: isSystemLibrary,
            loadAddress: String(format: "0x%016llx", loadAddress),
            maxAddress: String(format: "0x%016llx", maxAddress)
        )
    }
}

internal typealias SwiftDemangleFunction = @convention(c) (
    UnsafePointer<CChar>?,
    UInt,
    UnsafeMutablePointer<CChar>?,
    UnsafeMutablePointer<UInt>?,
    UInt32
) -> UnsafeMutablePointer<CChar>?

private enum SwiftDemangleResolver {
    static let function: SwiftDemangleFunction? = {
        guard let handle = dlopen(nil, RTLD_NOW), let symbol = dlsym(handle, "swift_demangle") else {
            return nil
        }
        return unsafeBitCast(symbol, to: SwiftDemangleFunction.self)
    }()
}

/// Turns a raw, dladdr-resolved symbol name into a human-readable one.
///
/// KSCrash resolves each frame's `symbol_name` via `dladdr`, which yields the *mangled* symbol for
/// Swift (e.g. `$s4main3fooyyF`). This demangles Swift symbols to readable form
/// (`main.foo() -> ()`). Non-Swift names (ObjC `-[Class method:]`, plain C symbols) are already
/// readable and are returned unchanged.
internal enum SymbolDemangler {
    static func demangle(_ name: String) -> String {
        return demangle(name, using: SwiftDemangleResolver.function)
    }

    static func demangle(_ name: String, using swiftDemangle: SwiftDemangleFunction?) -> String {
        guard !name.isEmpty else {
            return name
        }
        guard let swiftDemangle else {
            return name
        }
        return name.withCString { cString -> String in
            guard let demangled = swiftDemangle(cString, UInt(strlen(cString)), nil, nil, 0) else {
                return name // not a Swift symbol — keep the original (ObjC/C)
            }
            defer { free(demangled) }
            return String(cString: demangled)
        }
    }
}

extension DatadogCrashReportFilter {
    /// Returns the signal code name for the crash type, e.g. `SEGV_ACCERR`.
    ///
    /// A crash caught by the Mach exception handler is recorded before the kernel turns the exception into a
    /// signal, so KSCrash has no signal code for it yet (`*_NOOP`). On ARM the kernel gives these signals a fixed
    /// code when it delivers them (xnu `bsd/dev/arm/unix_signal.c`, `sendsig`), so report that code: the type then
    /// matches the one of the same crash caught by the signal handler.
    private func signalCodeName(of crash: CrashFieldDictionary, signalName: String, cpuArch: String?) throws -> String {
        let codeName: String = try crash.valueIfPresent(forKey: .error, .signal, .codeName) ?? "#0" // PLCrashReporter defaults to #0

        guard codeName.hasSuffix("_NOOP"), cpuArch?.hasPrefix("arm") == true else {
            return codeName
        }

        switch signalName {
        case "SIGSEGV": return "SEGV_ACCERR"
        case "SIGBUS": return "BUS_ADRALN"
        case "SIGILL": return "ILL_ILLTRP"
        default: return codeName
        }
    }
}
