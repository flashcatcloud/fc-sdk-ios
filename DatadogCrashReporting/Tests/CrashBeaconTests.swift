/*
 * Unless explicitly stated otherwise all files in this repository are licensed under the Apache License Version 2.0.
 * This product includes software developed at Datadog (https://www.datadoghq.com/).
 * Copyright 2019-Present Datadog, Inc.
 */

import XCTest
import DatadogInternal
import TestUtilities
import KSCrashRecording
@testable import DatadogCrashReporting
// swiftlint:disable duplicate_imports
#if SPM_BUILD
    #if swift(>=6.0)
    internal import DatadogCrashReportingPrivate
    #else
    @_implementationOnly import DatadogCrashReportingPrivate
    #endif
#endif
// swiftlint:enable duplicate_imports

/// How many times the terminate handler the beacon replaced ran, in `CrashBeaconTests`. Global: a C function pointer
/// cannot capture.
private var terminateHandOvers = 0
/// How many times the uncaught exception handler the beacon replaced ran, in `CrashBeaconTests`.
private var exceptionHandOvers = 0

class CrashBeaconTests: XCTestCase {
    private var directory: URL! // swiftlint:disable:this implicitly_unwrapped_optional
    private let crashId = "6f9619ff-8b86-d011-b42d-00c04fc964ff"

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("crash-beacon-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private var results: CrashBeaconResults { CrashBeaconResults(directory: directory) }

    private func writeRecord(result: UInt8, duration: Int32, crashId: String, launchTime: Int64 = 1_762_300_000_123) throws {
        var record = Data([result])
        withUnsafeBytes(of: duration.littleEndian) { record.append(contentsOf: $0) }
        record.append(contentsOf: Array(crashId.utf8))
        withUnsafeBytes(of: launchTime.littleEndian) { record.append(contentsOf: $0) }
        try record.write(to: results.url(forCrashId: crashId))
    }

    func testItReadsTheResultOfACrashUntilItIsRemoved() throws {
        try writeRecord(result: 1, duration: 412, crashId: crashId)

        XCTAssertEqual(results.result(forCrashId: crashId), CrashBeaconResult(status: .sent, duration: 412, launchTime: 1_762_300_000_123))
        XCTAssertNotNil(results.result(forCrashId: crashId), "A report kept for a later launch reads it again")

        results.remove(crashId: crashId)
        XCTAssertNil(results.result(forCrashId: crashId))
    }

    func testItKeepsTheResultsOfTwoCrashesApart() throws {
        let otherId = "00000000-0000-0000-0000-000000000000"
        try writeRecord(result: 1, duration: 100, crashId: crashId)
        try writeRecord(result: 2, duration: 1_000, crashId: otherId)

        XCTAssertEqual(results.result(forCrashId: crashId)?.status, .sent)
        XCTAssertEqual(results.result(forCrashId: otherId)?.status, .timeout)
    }

    func testItMapsEveryRecordedResult() throws {
        let expected: [UInt8: CrashBeaconResult.Status] = [1: .sent, 2: .timeout, 3: .failed, 4: .skipped]
        for (byte, status) in expected {
            try writeRecord(result: byte, duration: 1_000, crashId: crashId)
            XCTAssertEqual(results.result(forCrashId: crashId)?.status, status)
        }
    }

    func testItReadsTheLaunchTimeOfTheBeacon() throws {
        try writeRecord(result: 2, duration: 1_000, crashId: crashId, launchTime: 1_762_300_000_123)

        XCTAssertEqual(results.result(forCrashId: crashId)?.launchTime, 1_762_300_000_123)
    }

    func testItLeavesOutAnUnsetLaunchTime() throws {
        try writeRecord(result: 4, duration: 0, crashId: crashId, launchTime: 0)

        XCTAssertNil(results.result(forCrashId: crashId)?.launchTime, "Skipped before any context: no launch time to match")
    }

    /// Drives the beacon through a whole crash: a first one, an uncaught exception that reaches the handler the beacon
    /// installed, and later fatal signals on other threads. The exception handler hands over to the one it replaced, and
    /// a later exception, once the beacon has fired, keeps the name and reason of the first one, which the beacon thread
    /// may still read.
    ///
    /// The handler keeps the first crash for the life of the process, and can be installed once: this is the only test
    /// that installs it or calls `dd_crash_beacon_handle_crash`, so it does not depend on the order of the others. It
    /// stands for the beacon thread, and records to a FIFO: the first crash then blocks while it records its result,
    /// until this test reads it, which is how it holds a first crash that is not done yet.
    func testAnUncaughtExceptionSendsTheBeaconAndALaterCrashWaitsForItUpToTheLimit() throws {
        let signals = [SIGABRT, SIGBUS, SIGFPE, SIGILL, SIGPIPE, SIGSEGV, SIGSYS, SIGTRAP]
        let previousActions: [sigaction] = signals.map { signal in
            var action = sigaction()
            sigaction(signal, nil, &action)
            return action
        }
        let previousExceptionHandler = NSGetUncaughtExceptionHandler()
        typealias Terminate = @convention(c) () -> Void
        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        let setTerminate = unsafeBitCast(try XCTUnwrap(dlsym(defaultHandle, "_ZSt13set_terminatePFvvE")), to: (@convention(c) (Terminate?) -> Terminate?).self)
        let getTerminate = unsafeBitCast(try XCTUnwrap(dlsym(defaultHandle, "_ZSt13get_terminatev")), to: (@convention(c) () -> Terminate?).self)
        let previousTerminate = getTerminate()
        let fifo = directory.appendingPathComponent("result").path
        XCTAssertEqual(mkfifo(fifo, 0o600), 0)
        var reader: Int32 = -1
        defer {
            // Lets the first crash go if an assertion failed before its result was read.
            if reader < 0 {
                reader = open(fifo, O_RDONLY | O_NONBLOCK)
            }
            close(reader)
            dd_crash_beacon_set_armed(false)
            for (signal, action) in zip(signals, previousActions) {
                var action = action
                sigaction(signal, &action, nil)
            }
            NSSetUncaughtExceptionHandler(previousExceptionHandler)
            _ = setTerminate(previousTerminate)
        }
        // Handlers before the beacon's that do not end the test process: it hands over to them.
        exceptionHandOvers = 0
        NSSetUncaughtExceptionHandler { _ in exceptionHandOvers += 1 }
        terminateHandOvers = 0
        _ = setTerminate { terminateHandOvers += 1 }
        guard dd_crash_beacon_install(fifo, crashId) else {
            throw XCTSkip("The beacon is installed once per process, and not under a debugger")
        }
        dd_crash_beacon_set_timeout_ms(1_000)
        dd_crash_beacon_set_foreground(true)
        dd_crash_beacon_set_armed(true)
        dd_crash_beacon_set_launch_time_ms(1_762_300_000_123)

        let exceptionHandler = try XCTUnwrap(NSGetUncaughtExceptionHandler(), "The beacon hooks uncaught exceptions")
        XCTAssertNotEqual(getTerminate().map { unsafeBitCast($0, to: UInt.self) }, previousTerminate.map { unsafeBitCast($0, to: UInt.self) }, "The beacon hooks uncaught C++ exceptions")

        func crash(_ body: @escaping () -> Void) -> (returned: DispatchSemaphore, duration: () -> TimeInterval) {
            let returned = DispatchSemaphore(value: 0)
            let start = Date()
            var end = start
            Thread.detachNewThread {
                body()
                end = Date()
                returned.signal()
            }
            return (returned, { end.timeIntervalSince(start) })
        }
        func crash(_ signal: Int32) -> (returned: DispatchSemaphore, duration: () -> TimeInterval) {
            crash { dd_crash_beacon_handle_crash(signal) }
        }

        // The first crash, an uncaught exception, wakes the beacon thread from the exception handler, without waiting for
        // the SIGABRT that follows it. The beacon thread never answers: the crash stops waiting at the timeout (1 s), then
        // blocks recording that.
        let first = crash { exceptionHandler(NSException(name: .init("BeaconTestException"), reason: "beacon test", userInfo: nil)) }
        XCTAssertEqual(dd_crash_beacon_wait_for_wake(), SIGABRT)
        XCTAssertEqual(String(cString: dd_crash_beacon_exception_name()), "BeaconTestException")
        XCTAssertEqual(String(cString: dd_crash_beacon_exception_reason()), "beacon test")
        dd_crash_beacon_set_launch_time_ms(1_762_300_009_999)

        // A later crash while the first one is not done: held, but not past the limit (1.1 s).
        let heldToTheLimit = crash(SIGSEGV)
        XCTAssertEqual(heldToTheLimit.returned.wait(timeout: .now() + 3), .success, "A first crash that never ends must not hold a later one for good")
        XCTAssertGreaterThanOrEqual(heldToTheLimit.duration(), 1.0, "It must not go on while the first crash waits for its beacon")
        XCTAssertEqual(first.returned.wait(timeout: .now()), .timedOut, "The first crash is still recording its result")

        // Another one, let go as soon as the first crash is done: well before its own limit.
        let heldUntilDone = crash(SIGBUS)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(heldUntilDone.returned.wait(timeout: .now()), .timedOut, "It must not go on while the first crash records its result")
        reader = open(fifo, O_RDONLY | O_NONBLOCK)
        XCTAssertEqual(first.returned.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(exceptionHandOvers, 1, "The exception handler hands over to the one it replaced")
        XCTAssertEqual(heldUntilDone.returned.wait(timeout: .now() + 3), .success)
        XCTAssertLessThan(heldUntilDone.duration(), 0.9, "It must go on once the first crash is done, not at the limit")

        // The first crash is done: a later one goes on at once.
        let start = Date()
        dd_crash_beacon_handle_crash(SIGSEGV)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)

        // What the first crash recorded: the timeout, with the launch time of the moment of the crash.
        var record = [UInt8](repeating: 0, count: Int(DDCrashBeaconRecordSize))
        XCTAssertEqual(read(reader, &record, record.count), record.count)
        try Data(record).write(to: results.url(forCrashId: crashId))
        XCTAssertEqual(results.result(forCrashId: crashId), CrashBeaconResult(status: .timeout, duration: 1_000, launchTime: 1_762_300_000_123))
        XCTAssertEqual(dd_crash_beacon_launch_time_ms(), 1_762_300_000_123, "A context update while the crash waits must not change it")

        // A later exception, once the beacon has fired: handed over at once, and the first one's name and reason are kept.
        let laterException = crash { exceptionHandler(NSException(name: .init("OtherException"), reason: "other", userInfo: nil)) }
        XCTAssertEqual(laterException.returned.wait(timeout: .now() + 3), .success)
        XCTAssertEqual(String(cString: dd_crash_beacon_exception_name()), "BeaconTestException")
        XCTAssertEqual(String(cString: dd_crash_beacon_exception_reason()), "beacon test")
        XCTAssertEqual(exceptionHandOvers, 2)

        // The terminate handler, with no exception to report (`std::terminate()` called directly), hands over to the
        // one it replaced, which the SIGABRT that follows would report.
        try XCTUnwrap(getTerminate())()
        XCTAssertEqual(terminateHandOvers, 1)
    }

    /// The terminate handler sends the beacon for C++ exceptions only, telling them from Objective-C ones by the name of
    /// their type, as KSCrash does.
    func testItTellsObjectiveCExceptionsFromCppOnesByTheirType() throws {
        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        // The types the runtimes define for `@catch (NSException *)` and for `std::runtime_error`.
        let objcType = try XCTUnwrap(dlsym(defaultHandle, "OBJC_EHTYPE_$_NSException"))
        let cppType = try XCTUnwrap(dlsym(defaultHandle, "_ZTISt13runtime_error"))
        XCTAssertTrue(dd_crash_beacon_is_objc_exception_type(objcType))
        XCTAssertFalse(dd_crash_beacon_is_objc_exception_type(cppType))

        // A `std::type_info` is a vtable pointer, then a pointer to the name, whose top bit libc++ may set on arm64.
        func isObjCException(named name: String, flagged: Bool = false) -> Bool {
            name.withCString { cName in
                let address = UInt(bitPattern: cName) | (flagged ? 1 << 63 : 0)
                let typeInfo: (UInt, UInt) = (0, address)
                return withUnsafePointer(to: typeInfo) { dd_crash_beacon_is_objc_exception_type($0) }
            }
        }
        XCTAssertTrue(isObjCException(named: "NSException"))
        XCTAssertTrue(isObjCException(named: "NSException", flagged: true))
        XCTAssertFalse(isObjCException(named: "MyException"), "A subclass of NSException is taken for a C++ exception")
        XCTAssertFalse(isObjCException(named: "NSExceptionX"))
        XCTAssertFalse(isObjCException(named: "St13runtime_error", flagged: true))
        let unnamed: (UInt, UInt) = (0, 0)
        XCTAssertFalse(withUnsafePointer(to: unnamed) { dd_crash_beacon_is_objc_exception_type($0) })
    }

    func testItIgnoresAMalformedRecord() throws {
        try Data([1, 2, 3]).write(to: results.url(forCrashId: crashId))

        XCTAssertNil(results.result(forCrashId: crashId))
    }

    func testItFindsTheCrashIdOfAResultWrittenAroundACrash() throws {
        try writeRecord(result: 1, duration: 100, crashId: crashId)

        XCTAssertEqual(results.crashId(recordedAround: Date()), crashId)
        XCTAssertNil(results.crashId(recordedAround: Date().addingTimeInterval(-3_600)), "A result of another crash")
    }

    func testItRemovesOnlyExpiredResults() throws {
        try writeRecord(result: 1, duration: 100, crashId: crashId)

        results.removeExpired(now: Date())
        XCTAssertNotNil(results.result(forCrashId: crashId))

        results.removeExpired(now: Date().addingTimeInterval(CrashBeaconResults.retention + 60))
        XCTAssertNil(results.result(forCrashId: crashId))
    }

    func testPayloadUsesTheEngineFieldNames() throws {
        let payload = CrashBeacon.Payload(
            crashId: crashId, applicationId: "app", launchTime: 1_000, date: 2_000,
            crashType: "SIGSEGV", crashMessage: nil, sessionId: "s", sessionSampledForError: nil, viewId: "v", viewUrl: "u", viewName: "n",
            usrAnonymousId: "a", usrId: nil, version: "1.0", buildVersion: "42", env: "prod", service: "svc",
            osName: "iOS", osVersion: "18.0", deviceModel: "iPhone16,1", deviceType: "mobile",
            sdkVersion: "0.8.0", source: "ios", sourceType: "ios", arch: "arm64e",
            crashStack: "0   MyApp 0x0000000000001064 main + 4",
            crashBinaryImages: [.init(name: "MyApp", uuid: "U", arch: "arm64", isSystem: false, loadAddress: "0x1", maxAddress: "0x2")]
        )
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any])

        for key in ["crash_id", "application_id", "launch_time", "date", "crash_type", "session_id", "view_id",
                    "view_url", "view_name", "usr_anonymous_id", "version", "build_version", "env", "service", "os_name",
                    "os_version", "device_model", "device_type", "sdk_version", "source", "source_type", "arch",
                    "crash_stack", "crash_binary_images"] {
            XCTAssertNotNil(json[key], "missing \(key)")
        }
        let image = try XCTUnwrap((json["crash_binary_images"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(image.keys), ["name", "uuid", "arch", "is_system", "load_address", "max_address"], "The fields of `error.binary_images`")
        XCTAssertNil(json["crash_message"], "An absent field is left out, not sent as null")
        XCTAssertNil(json["session_sampled_for_error"], "An absent field is left out, not sent as null")
    }

    func testPayloadTakesTheSourceTypeAndArchitectureOfTheLateReport() throws {
        let beacon = CrashBeacon(crashId: crashId, sender: RequestSenderMock())
        let source = CrashBeaconSource(url: URL(string: "https://intake.example/crash")!, applicationID: "app")

        let native = beacon.payload(signal: SIGSEGV, context: .mockWith(device: .mockWith(architecture: "arm64e")), source: source)
        XCTAssertEqual(native.sourceType, "ios")
        XCTAssertEqual(native.arch, "arm64e")

        let flutter = beacon.payload(signal: SIGSEGV, context: .mockWith(nativeSourceOverride: "flutter"), source: source)
        XCTAssertEqual(flutter.sourceType, "flutter", "As `FatalErrorBuilder` sets `error.source_type`")
    }

    func testPayloadTakesTheBuildVersionOfTheLateReport() throws {
        let beacon = CrashBeacon(crashId: crashId, sender: RequestSenderMock())
        let source = CrashBeaconSource(url: URL(string: "https://intake.example/crash")!, applicationID: "app")

        let payload = beacon.payload(signal: SIGSEGV, context: .mockWith(version: "1.2.0", buildNumber: "1234"), source: source)
        XCTAssertEqual(payload.version, "1.2.0")
        XCTAssertEqual(payload.buildVersion, "1234", "As the late report's `build_version`, the app's build number")
    }

    // MARK: - Crashed thread stack

    private var anyPayload: CrashBeacon.Payload {
        CrashBeacon(crashId: crashId, sender: RequestSenderMock())
            .payload(signal: SIGSEGV, context: .mockAny(), source: CrashBeaconSource(url: URL(string: "https://intake.example/crash")!, applicationID: "app"))
    }

    private func bodyJSON(stack: CrashStack?) throws -> [String: Any] {
        let body = try XCTUnwrap(CrashBeacon.body(anyPayload, stack: stack))
        XCTAssertLessThanOrEqual(body.count, CrashBeacon.maxBodySize)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    private func image(_ index: Int) -> CrashBeacon.Payload.BinaryImage {
        .init(
            name: "Library\(index)", uuid: UUID().uuidString, arch: "arm64", isSystem: true,
            loadAddress: String(format: "0x%016llx", index * 0x10000), maxAddress: String(format: "0x%016llx", index * 0x10000 + 0x8000)
        )
    }

    func testGivenNoStackRecorded_itSendsTheBeaconWithoutStack() throws {
        XCTAssertNil(CrashStack.ofCrashedThread(symbolicateInProcess: true), "No fatal crash in this process")

        let json = try bodyJSON(stack: nil)

        XCTAssertNil(json["crash_stack"])
        XCTAssertNil(json["crash_binary_images"])
        XCTAssertNotNil(json["crash_id"])
    }

    func testGivenAStackThatFits_itSendsItWhole() throws {
        let images = [image(1), image(2)]
        let stack = CrashStack(
            frames: [.init(line: "0 a", image: images[0]), .init(line: "1 b", image: images[1]), .init(line: "2 c", image: images[0]), .init(line: "3 ???", image: nil)],
            isTruncated: false
        )

        let json = try bodyJSON(stack: stack)

        XCTAssertEqual(json["crash_stack"] as? String, "0 a\n1 b\n2 c\n3 ???")
        XCTAssertEqual((json["crash_binary_images"] as? [[String: Any]])?.compactMap { $0["name"] as? String }, ["Library1", "Library2"], "Each image once")
    }

    func testGivenAStackCutShortAtCrashTime_itEndsWithTheTruncationLine() throws {
        let stack = CrashStack(frames: [.init(line: "0 a", image: nil)], isTruncated: true)

        let json = try bodyJSON(stack: stack)

        XCTAssertEqual(json["crash_stack"] as? String, "0 a\n\t... stack truncated")
    }

    func testGivenAStackTooLarge_itDropsFramesFromTheBottomWithTheirImages() throws {
        let frames = (0..<Int(DDCrashBeaconMaxStackFrames)).map { index in
            CrashStack.Frame(line: String(format: "%-4ld %@", index, String(repeating: "x", count: 300)), image: image(index))
        }
        let stack = CrashStack(frames: frames, isTruncated: false)

        let json = try bodyJSON(stack: stack)

        let lines = try XCTUnwrap(json["crash_stack"] as? String).components(separatedBy: "\n")
        XCTAssertEqual(lines.last, "\t... stack truncated")
        let kept = lines.dropLast()
        XCTAssertGreaterThan(kept.count, 0)
        XCTAssertLessThan(kept.count, frames.count)
        XCTAssertEqual(Array(kept), frames.prefix(kept.count).map { $0.line }, "The top frames, in order")
        XCTAssertEqual(
            (json["crash_binary_images"] as? [[String: Any]])?.compactMap { $0["name"] as? String },
            frames.prefix(kept.count).compactMap { $0.image?.name },
            "Only the images of the frames kept"
        )
        var oneMore = anyPayload
        (oneMore.crashStack, oneMore.crashBinaryImages) = stack.trace(keeping: kept.count + 1)
        XCTAssertGreaterThan(try JSONEncoder().encode(oneMore).count, CrashBeacon.maxBodySize, "It keeps as many frames as fit")
    }

    func testTheCrashTimeBufferIsNeverTheLimit_theBodySizeIs() throws {
        // The shortest line a frame gets: one in no known image.
        let shortest = CrashStackFrame.format(index: 0, instructionAddress: 0x0000_0001_04a1_c2f4, image: nil, symbol: nil, telemetry: NOPTelemetry())
        let frames = (0..<Int(DDCrashBeaconMaxStackFrames)).map { _ in CrashStack.Frame(line: shortest, image: nil) }
        let stack = CrashStack(frames: frames, isTruncated: false)

        var whole = anyPayload
        (whole.crashStack, whole.crashBinaryImages) = stack.trace(keeping: frames.count)
        XCTAssertGreaterThan(try JSONEncoder().encode(whole).count, CrashBeacon.maxBodySize, "A full buffer never fits: the body size decides")

        let json = try bodyJSON(stack: stack)
        let lines = try XCTUnwrap(json["crash_stack"] as? String).components(separatedBy: "\n")
        XCTAssertEqual(lines.last, "\t... stack truncated")
        XCTAssertGreaterThan(lines.count - 1, 32, "More than the former fixed count of frames fits")
    }

    func testGivenNoFrameFits_itSendsTheBeaconWithoutStack() throws {
        let stack = CrashStack(frames: [.init(line: String(repeating: "x", count: 10_000), image: nil)], isTruncated: false)

        let json = try bodyJSON(stack: stack)

        XCTAssertNil(json["crash_stack"])
    }

    /// The frames the beacon resolves are the lines and images the crash report shows for the same frames: the
    /// report written from the values KSCrash records for them (`writeBacktrace`, binary images) goes through
    /// `DatadogCrashReportFilter`.
    func testItResolvesFramesAsTheCrashReportShowsThem() throws {
        ksbic_init() // as KSCrash does when it is installed, which a beacon with a stack implies
        let addresses = Thread.callStackReturnAddresses.prefix(Int(DDCrashBeaconMaxStackFrames)).map { $0.uintValue }
        XCTAssertGreaterThan(addresses.count, 3)

        for symbolicateInProcess in [true, false] {
            let stack = CrashStack.resolve(addresses: Array(addresses), isTruncated: false, symbolicateInProcess: symbolicateInProcess)
            let report = try crashReport(of: Array(addresses), symbolicateInProcess: symbolicateInProcess)

            XCTAssertEqual(stack.trace(keeping: stack.frames.count).stack, report.stack)
            let reportImages = report.binaryImages.map {
                CrashBeacon.Payload.BinaryImage(
                    name: $0.libraryName, uuid: $0.uuid, arch: $0.architecture, isSystem: $0.isSystemLibrary,
                    loadAddress: $0.loadAddress, maxAddress: $0.maxAddress
                )
            }
            XCTAssertEqual(stack.trace(keeping: stack.frames.count).images, reportImages)
        }
        let symbolicated = CrashStack.resolve(addresses: Array(addresses), isTruncated: false, symbolicateInProcess: true)
        XCTAssertTrue(symbolicated.frames[0].line.contains("testItResolvesFramesAsTheCrashReportShowsThem"), symbolicated.frames[0].line)
    }

    /// The report KSCrash would write for a crashed thread with these frames, through the filter.
    private func crashReport(of addresses: [UInt], symbolicateInProcess: Bool) throws -> DDCrashReport {
        var images: [[String: Any]] = []
        let frames = addresses.map { address -> [String: Any] in
            var frame: [String: Any] = ["instruction_addr": NSNumber(value: address)]
            var info = Dl_info()
            guard ksdl_dladdr(kssymbolicator_callInstructionAddress(address), &info) else {
                return frame
            }
            if let fileName = info.dli_fname {
                frame["object_name"] = (String(cString: fileName) as NSString).lastPathComponent
                var image = KSBinaryImage()
                if ksdl_binaryImageForHeader(info.dli_fbase, fileName, &image), let uuid = image.uuid,
                   !images.contains(where: { $0["image_addr"] as? NSNumber == NSNumber(value: image.address) }) {
                    images.append([
                        "name": String(cString: fileName),
                        "image_addr": NSNumber(value: image.address),
                        "image_size": NSNumber(value: image.size),
                        "uuid": UUID(uuid: uuid.withMemoryRebound(to: uuid_t.self, capacity: 1) { $0.pointee }).uuidString,
                        "cpu_type": NSNumber(value: image.cpuType),
                        "cpu_subtype": NSNumber(value: image.cpuSubType),
                    ])
                }
            }
            frame["object_addr"] = NSNumber(value: UInt(bitPattern: info.dli_fbase))
            if let symbolName = info.dli_sname {
                frame["symbol_name"] = String(cString: symbolName)
            }
            frame["symbol_addr"] = NSNumber(value: UInt(bitPattern: info.dli_saddr))
            return frame
        }
        let dict: [String: Any] = [
            "report": ["timestamp": "2025-10-22T14:14:12Z", "id": "incident"],
            "system": ["cpu_arch": "arm64"],
            "crash": [
                "error": ["signal": ["name": "SIGSEGV"]],
                "threads": [["index": 0, "crashed": true, "backtrace": ["contents": frames]]],
            ],
            "binary_images": images,
        ]
        // Through JSON, as reports are read from disk.
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: dict)) as? [String: Any])
        var captured: [CrashReport]?
        DatadogCrashReportFilter(symbolicateInProcess: symbolicateInProcess).filterReports([AnyCrashReport(CrashFieldDictionary(from: json))]) { reports, error in
            XCTAssertNil(error)
            captured = reports
        }
        return try XCTUnwrap(captured?.first?.untypedValue as? DDCrashReport)
    }

    // MARK: - Uncaught C++ exception without a stack

    /// Return addresses as a throw site records them: the terminate machinery of the C++ runtime, then
    /// the stack of the code that threw (this test's).
    private func throwSiteAddresses() throws -> [UInt64] {
        func returnAddress(in symbol: String) throws -> UInt64 {
            let address = try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), symbol), symbol)
            return UInt64(UInt(bitPattern: address)) + 8 // after a call in the function
        }
        let runtime = try [returnAddress(in: "_ZSt9terminatev"), returnAddress(in: "__cxa_throw")]
        return runtime + Thread.callStackReturnAddresses.map { UInt64($0.uintValue) }
    }

    func testGivenAThrowSite_itGivesTheStackTheCrashReportGetsFromIt() throws {
        ksbic_init()
        let crashDate = Date()
        let throwSite = try ThrowSiteRecorder.ThrowSite(processID: Int64(getpid()), date: crashDate, addresses: throwSiteAddresses())

        for symbolicateInProcess in [true, false] {
            let stack = try XCTUnwrap(CrashStack.ofThrowSite(throwSite, crashDate: crashDate, symbolicateInProcess: symbolicateInProcess))
            let report = try cppExceptionReport(filledWith: throwSite, crashDate: crashDate, symbolicateInProcess: symbolicateInProcess)

            let reportLines = report.stack.components(separatedBy: "\n")
            let trace = stack.trace(keeping: stack.frames.count)
            XCTAssertEqual(trace.stack, reportLines.prefix(stack.frames.count).joined(separator: "\n") + (stack.isTruncated ? "\n" + CrashStack.truncationLine : ""))
            let reportImages = report.binaryImages.map {
                CrashBeacon.Payload.BinaryImage(
                    name: $0.libraryName, uuid: $0.uuid, arch: $0.architecture, isSystem: $0.isSystemLibrary,
                    loadAddress: $0.loadAddress, maxAddress: $0.maxAddress
                )
            }
            for image in trace.images ?? [] {
                XCTAssertTrue(reportImages.contains(image), "\(image.name) is in the report")
            }
        }
        let symbolicated = try XCTUnwrap(CrashStack.ofThrowSite(throwSite, crashDate: crashDate, symbolicateInProcess: true))
        XCTAssertTrue(symbolicated.frames[0].line.contains("throwSiteAddresses"), "the runtime's frames are dropped: \(symbolicated.frames[0].line)")
        XCTAssertFalse(symbolicated.frames.contains { $0.line.contains("libc++abi") })
    }

    func testGivenALongThrowSite_itKeepsItsTopFrames() throws {
        ksbic_init()
        let addresses = try throwSiteAddresses()
        let long = addresses + Array(repeating: addresses[2], count: Int(DDCrashBeaconMaxStackFrames))
        let throwSite = ThrowSiteRecorder.ThrowSite(processID: Int64(getpid()), date: Date(), addresses: long)

        let stack = try XCTUnwrap(CrashStack.ofThrowSite(throwSite, crashDate: Date(), symbolicateInProcess: true))

        XCTAssertEqual(stack.frames.count, Int(DDCrashBeaconMaxStackFrames))
        XCTAssertTrue(stack.isTruncated)
    }

    func testGivenAThrowSiteTheReportDoesNotTake_itGivesNoStack() throws {
        ksbic_init()
        let addresses = try throwSiteAddresses()
        let date = Date()
        let throwSite = ThrowSiteRecorder.ThrowSite(processID: Int64(getpid()), date: date, addresses: addresses)
        let runtimeOnly = ThrowSiteRecorder.ThrowSite(processID: Int64(getpid()), date: date, addresses: Array(addresses.prefix(2)))

        XCTAssertNil(CrashStack.ofThrowSite(throwSite, crashDate: date.addingTimeInterval(61), symbolicateInProcess: true), "another crash's")
        XCTAssertNil(CrashStack.ofThrowSite(runtimeOnly, crashDate: date, symbolicateInProcess: true), "nothing below the runtime")
    }

    func testTheRecordedThrowSiteIsReadFromMemoryAsTheFileHasIt() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("throw-site-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        ThrowSiteRecorder.prepare(file: file)

        ThrowSiteRecorder.record()

        let recorded = try XCTUnwrap(ThrowSiteRecorder.recorded())
        let written = try XCTUnwrap(ThrowSiteRecorder.read(from: file))
        XCTAssertEqual(recorded.processID, Int64(getpid()))
        XCTAssertEqual(recorded.addresses, written.addresses)
        XCTAssertEqual(recorded.date, written.date)
    }

    /// The report KSCrash writes for an uncaught C++ exception without a stack, through the throw site
    /// filter and the report filter, as at the next launch.
    private func cppExceptionReport(
        filledWith throwSite: ThrowSiteRecorder.ThrowSite,
        crashDate: Date,
        symbolicateInProcess: Bool
    ) throws -> DDCrashReport {
        var images: [[String: Any]] = []
        for index in 0..<_dyld_image_count() {
            guard let header = _dyld_get_image_header(index), let name = _dyld_get_image_name(index) else {
                continue
            }
            var image = KSBinaryImage()
            guard ksdl_binaryImageForHeader(header, name, &image), let uuid = image.uuid else {
                continue
            }
            images.append([
                "name": String(cString: name),
                "image_addr": NSNumber(value: image.address),
                "image_size": NSNumber(value: image.size),
                "uuid": UUID(uuid: uuid.withMemoryRebound(to: uuid_t.self, capacity: 1) { $0.pointee }).uuidString,
                "cpu_type": NSNumber(value: image.cpuType),
                "cpu_subtype": NSNumber(value: image.cpuSubType),
            ])
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let dict: [String: Any] = [
            "report": ["timestamp": formatter.string(from: crashDate), "id": "incident"],
            "system": ["cpu_arch": "arm64", "process_id": NSNumber(value: throwSite.processID)],
            "crash": [
                "error": ["type": "cpp_exception", "cpp_exception": ["name": "std::runtime_error"], "signal": ["name": "SIGABRT"]],
                "threads": [["index": 0, "crashed": true, "backtrace": ["contents": [] as [Any]]]],
            ],
            "binary_images": images,
        ]
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: dict)) as? [String: Any])
        let filled = try XCTUnwrap(
            DatadogCppThrowSiteFilter(throwSiteFile: URL(fileURLWithPath: "/dev/null"))
                .fill(report: CrashFieldDictionary(from: json), with: throwSite, loadedImages: ThrowSiteRecorder.loadedImages())
        )
        var captured: [CrashReport]?
        DatadogCrashReportFilter(symbolicateInProcess: symbolicateInProcess).filterReports([AnyCrashReport(filled)]) { reports, error in
            XCTAssertNil(error)
            captured = reports
        }
        return try XCTUnwrap(captured?.first?.untypedValue as? DDCrashReport)
    }

    func testItStopsResolvingFramesThatCouldNeverBeSent() throws {
        ksbic_init()
        let addresses = Array(Thread.callStackReturnAddresses.map { $0.uintValue })
        let full = (0..<Int(DDCrashBeaconMaxStackFrames)).map { addresses[$0 % addresses.count] }

        let stack = CrashStack.resolve(addresses: full, isTruncated: false, symbolicateInProcess: true)

        XCTAssertLessThan(stack.frames.count, full.count)
        XCTAssertTrue(stack.isTruncated)
        let linesSize = stack.frames.dropLast().reduce(0) { $0 + $1.line.utf8.count + 1 }
        XCTAssertLessThanOrEqual(linesSize, CrashBeacon.maxBodySize, "It resolves one frame past the budget at most")
        let json = try bodyJSON(stack: stack)
        XCTAssertEqual((json["crash_stack"] as? String)?.components(separatedBy: "\n").last, "\t... stack truncated")
    }

    func testTheBeaconThreadResolvesAndEncodesAFullStackQuickly() throws {
        ksbic_init()
        let addresses = Array(Thread.callStackReturnAddresses.map { $0.uintValue })
        let full = (0..<Int(DDCrashBeaconMaxStackFrames)).map { addresses[$0 % addresses.count] }
        let payload = anyPayload

        let iterations = 20
        var resolveTime: TimeInterval = 0
        var encodeTime: TimeInterval = 0
        for _ in 0..<iterations {
            let resolveStart = Date()
            let stack = CrashStack.resolve(addresses: full, isTruncated: true, symbolicateInProcess: true)
            let encodeStart = Date()
            _ = CrashBeacon.body(payload, stack: stack)
            resolveTime += encodeStart.timeIntervalSince(resolveStart)
            encodeTime += Date().timeIntervalSince(encodeStart)
        }
        let resolveMs = resolveTime * 1_000 / Double(iterations)
        let encodeMs = encodeTime * 1_000 / Double(iterations)
        let perBeaconMs = resolveMs + encodeMs
        print(String(format: "⏱ crash beacon stack, %d frames: resolve %.2f ms + encode %.2f ms", full.count, resolveMs, encodeMs))
        // A guard against an order-of-magnitude regression, not a benchmark. ThreadSanitizer instruments every memory
        // access, so its timings say nothing (a Debug build with it takes 90-125 ms on a simulator).
        guard !isRunningUnderThreadSanitizer else {
            return
        }
        XCTAssertLessThan(perBeaconMs, 250)
    }

    /// ThreadSanitizer's runtime is loaded into the process when the tests are built with it.
    private var isRunningUnderThreadSanitizer: Bool {
        return dlsym(UnsafeMutableRawPointer(bitPattern: -2), "__tsan_init") != nil // RTLD_DEFAULT
    }

    // MARK: - Session kept on error

    private final class RequestSenderMock: CrashBeaconRequestSender {
        func sendFromCrashingProcess(request: URLRequest, completion: @escaping (Result<HTTPURLResponse, Error>) -> Void) {}
    }

    private func payloadJSON(sessionState: RUMSessionState?, view: RUMViewEvent? = nil) throws -> [String: Any] {
        let beacon = CrashBeacon(crashId: crashId, sender: RequestSenderMock())
        let context: DatadogContext = .mockWith(
            additionalContext: [RUMFatalErrorContext(sessionState: sessionState, view: view, globalAttributes: nil)]
        )
        let source = CrashBeaconSource(url: URL(string: "https://intake.example/crash")!, applicationID: "app")
        let payload = beacon.payload(signal: SIGSEGV, context: context, source: source)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any])
    }

    func testGivenASessionKeptOnError_itMarksTheBeaconSampledForError() throws {
        let json = try payloadJSON(sessionState: .mockWith(sessionUUID: .mockRandom(), sampledForError: true))

        XCTAssertEqual(json["session_sampled_for_error"] as? Bool, true, "The intake keeps this crash out of the crash-free rate")
    }

    func testGivenASampledSession_itLeavesOutSampledForError() throws {
        for sampledForError in [false, nil] as [Bool?] {
            let json = try payloadJSON(sessionState: .mockWith(sessionUUID: .mockRandom(), sampledForError: sampledForError))

            XCTAssertNil(json["session_sampled_for_error"])
        }
    }

    /// An active view of `sessionID`, marked kept on error or not.
    private func view(sessionID: UUID, sampledForError: Bool) throws -> RUMViewEvent {
        let view = RUMViewEvent.mockRandomWith(sessionID: sessionID, viewIsActive: true)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(view)) as? [String: Any])
        var session = try XCTUnwrap(json["session"] as? [String: Any])
        session["sampled_for_error"] = sampledForError ? true : nil
        json["session"] = session
        return try JSONDecoder().decode(RUMViewEvent.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testGivenAViewOfTheCrashedSessionKeptOnError_itNamesThatViewAndMarksTheBeacon() throws {
        let sessionID: UUID = .mockRandom()
        let view = try view(sessionID: sessionID, sampledForError: true)
        let json = try payloadJSON(sessionState: .mockWith(sessionUUID: sessionID, sampledForError: true), view: view)

        XCTAssertEqual(json["view_id"] as? String, view.view.id)
        XCTAssertEqual(json["session_sampled_for_error"] as? Bool, true)
    }

    func testGivenAStaleViewOfAnOlderSessionKeptOnError_itNamesTheCurrentSessionWithItsOwnFlag() throws {
        let current: UUID = .mockRandom()
        let json = try payloadJSON(
            sessionState: .mockWith(sessionUUID: current, sampledForError: nil),
            view: try view(sessionID: .mockRandom(), sampledForError: true)
        )

        XCTAssertEqual(json["session_id"] as? String, current.uuidString.lowercased())
        XCTAssertNil(json["view_id"], "The view of another session is not the last screen of this one")
        XCTAssertNil(json["session_sampled_for_error"], "The flag of the older session must not be paired with this one")
    }

    func testGivenAStaleViewOfAnOlderSampledSession_itMarksTheCurrentSessionKeptOnError() throws {
        let current: UUID = .mockRandom()
        let json = try payloadJSON(
            sessionState: .mockWith(sessionUUID: current, sampledForError: true),
            view: try view(sessionID: .mockRandom(), sampledForError: false)
        )

        XCTAssertEqual(json["session_id"] as? String, current.uuidString.lowercased())
        XCTAssertEqual(json["session_sampled_for_error"] as? Bool, true)
    }

    func testGivenNoSession_itLeavesOutSampledForError() throws {
        let json = try payloadJSON(sessionState: nil)

        XCTAssertNil(json["session_sampled_for_error"])
    }

    func testSignalNames() {
        XCTAssertEqual(CrashBeacon.signalName(SIGSEGV), "SIGSEGV")
        XCTAssertEqual(CrashBeacon.signalName(SIGTRAP), "SIGTRAP")
        XCTAssertEqual(CrashBeacon.signalName(SIGABRT), "SIGABRT")
    }

    // MARK: - With the crash reporting feature

    private func report(crashId: String?, outcome: CrashReportOutcome, context: CrashContext? = nil) -> (CrashReportingFeature, CrashReportingPluginMock, CrashReportSenderMock) {
        var crashContext = context ?? .mockWith(trackingConsent: .granted)
        crashContext.crashId = crashId
        let plugin = CrashReportingPluginMock()
        plugin.pendingCrashReports = [.mockRandomWith(context: crashContext)]
        let sender = CrashReportSenderMock()
        sender.crashReportOutcome = outcome
        let feature = CrashReportingFeature.mockWith(integration: sender, crashReportingPlugin: plugin, beaconDirectory: directory)
        return (feature, plugin, sender)
    }

    func testGivenAKeptReport_itKeepsItsResultForTheNextRead() throws {
        try writeRecord(result: 1, duration: 412, crashId: crashId)
        let (feature, _, sender) = report(crashId: crashId, outcome: .kept)

        feature.start()
        feature.flush()

        XCTAssertEqual(sender.sentCrashContext?.crashBeaconResult?.status, .sent)
        XCTAssertNotNil(results.result(forCrashId: crashId), "The report is read again on a later launch")
    }

    func testGivenAProcessedReport_itRemovesItsResult() throws {
        try writeRecord(result: 1, duration: 412, crashId: crashId)
        let (feature, _, sender) = report(crashId: crashId, outcome: .processed)

        feature.start()
        feature.flush()

        XCTAssertEqual(sender.sentCrashContext?.crashBeaconResult, CrashBeaconResult(status: .sent, duration: 412, launchTime: 1_762_300_000_123))
        XCTAssertNil(results.result(forCrashId: crashId))
    }

    func testGivenAReportWithoutContext_itTakesTheCrashIdOfTheResultWrittenAroundTheCrash() throws {
        try writeRecord(result: 1, duration: 412, crashId: crashId)
        let plugin = CrashReportingPluginMock()
        plugin.pendingCrashReports = [.mockWith(date: Date(), context: nil)]
        let sender = CrashReportSenderMock()
        let feature = CrashReportingFeature.mockWith(
            integration: sender,
            crashReportingPlugin: plugin,
            crashContextProvider: CrashContextProviderMock(initialCrashContext: .mockWith(trackingConsent: .granted)),
            beaconDirectory: directory
        )

        feature.start()
        feature.flush()

        XCTAssertEqual(sender.sentCrashContext?.crashId, crashId, "Otherwise the beacon and the report count as two crashes")
        XCTAssertEqual(
            sender.sentCrashContext?.crashBeaconResult?.launchTime, 1_762_300_000_123,
            "Without its own launch date, the report takes the beacon's, or it lands on the crash day"
        )
    }

    func testGivenAReportWithoutCrashId_itDoesNotTouchTheResults() throws {
        try writeRecord(result: 1, duration: 412, crashId: crashId)
        let (feature, _, sender) = report(crashId: nil, outcome: .processed)

        feature.start()
        feature.flush()

        XCTAssertNil(sender.sentCrashContext?.crashBeaconResult)
        XCTAssertNotNil(results.result(forCrashId: crashId))
    }
}
