/*
 * Unless explicitly stated otherwise all files in this repository are licensed under the Apache License Version 2.0.
 * This product includes software developed at Datadog (https://www.datadoghq.com/).
 * Copyright 2019-Present Datadog, Inc.
 */

import Foundation
import DatadogInternal

// swiftlint:disable duplicate_imports
#if SPM_BUILD
    #if swift(>=6.0)
    internal import DatadogCrashReportingPrivate
    #else
    @_implementationOnly import DatadogCrashReportingPrivate
    #endif
#endif
#if COCOAPODS
import KSCrash
#elseif swift(>=6.0)
internal import KSCrashRecording
#else
@_implementationOnly import KSCrashRecording
#endif
// swiftlint:enable duplicate_imports

// FLASHCAT FORK - the crash beacon. See `DDCrashBeacon.h` for how the crashed thread hands over to
// the beacon thread; this file is that thread and what it sends.
//
// The thread is created at startup and blocks on a pipe, so on a crash it only has to build a
// small JSON object from what it already holds and send it. It never reads the crash report: the
// report is written by then, but parsing it is work the crashed thread would be waiting on.
internal final class CrashBeacon {
    /// The crash beacon path, next to the RUM intake.
    static let path = "crash"

    /// The single beacon of this process. A second `CrashReporting.enable()` reuses it.
    private static var installed: CrashBeacon?
    private static let installLock = NSLock()

    /// Installs the signal handler, before KSCrash, and starts the beacon thread.
    ///
    /// Returns `nil` when the beacon is off or cannot be installed (a debugger is attached): the
    /// crash is then reported on the next launch only, as before.
    /// - Parameters:
    ///   - recordsStack: whether the beacon carries the top of the crashed thread's stack.
    ///   - symbolicateInProcess: whether its frames name their function, as in the crash report.
    static func install(
        crashId: String,
        enabled: Bool,
        recordsStack: Bool,
        symbolicateInProcess: Bool,
        directory: URL,
        sender: CrashBeaconRequestSender?
    ) -> CrashBeacon? {
        installLock.lock()
        defer { installLock.unlock() }

        if let installed = installed {
            return installed
        }
        guard enabled, let sender = sender else {
            return nil
        }

        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let resultURL = CrashBeaconResults(directory: directory).url(forCrashId: crashId)
        let ok = resultURL.path.withCString { path in
            crashId.withCString { id in dd_crash_beacon_install(path, id) }
        }
        guard ok else {
            return nil
        }

        dd_crash_beacon_set_records_stack(recordsStack)
        let beacon = CrashBeacon(crashId: crashId, sender: sender, symbolicateInProcess: symbolicateInProcess)
        beacon.start()
        installed = beacon
        return beacon
    }

    /// Beside the KSCrash reports, in Caches: a result is only useful until its report is sent.
    static var directory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return caches.appendingPathComponent("com.datadoghq.crash-reporting/beacon", isDirectory: true)
    }

    let crashId: String

    private let lock = NSLock()
    private var context: DatadogContext?

    /// The HTTP client of the uploads, so the beacon can reuse their connection and follows the proxy
    /// configured at initialisation. Retained: the core must not go away under a crash.
    private let sender: CrashBeaconRequestSender

    private let symbolicateInProcess: Bool

    /// Use `install(...)`: this only builds the beacon, without its signal handler or thread.
    internal init(crashId: String, sender: CrashBeaconRequestSender, symbolicateInProcess: Bool = true) {
        self.crashId = crashId
        self.sender = sender
        self.symbolicateInProcess = symbolicateInProcess
    }

    private func start() {
        let thread = Thread { [weak self] in
            let signal = dd_crash_beacon_wait_for_wake()
            guard signal > 0, let self = self else {
                return
            }
            self.send(signal: signal)
        }
        thread.name = "com.flashcat.crash-beacon"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    // MARK: - State

    /// Keeps the context for the beacon thread and hands the current settings to the signal handler,
    /// which reads them without locking.
    func update(context: DatadogContext) {
        // The signal handler keeps the value of the moment of the crash, so the beacon and its result
        // record carry the same one.
        dd_crash_beacon_set_launch_time_ms(Self.launchTime(in: context))

        lock.lock()
        self.context = context
        lock.unlock()

        let rates = context.additionalContext(ofType: RemoteSamplingRates.self)
        let source = context.additionalContext(ofType: CrashBeaconSource.self)
        let rum = context.additionalContext(ofType: RUMFatalErrorContext.self)
        // Only a crash in a session RUM tracks: the late report is sent for those alone, and a
        // beacon without one would count a crash that never reaches the crash list or the rate.
        let isSessionTracked = rum?.sessionState.map { $0.sessionUUID != .dd.nullUUID } ?? false

        dd_crash_beacon_set_timeout_ms(Int32(rates?.crashBeaconTimeoutMs ?? Self.defaultTimeoutMs))
        dd_crash_beacon_set_foreground(context.applicationStateHistory.currentState.isRunningInForeground)
        dd_crash_beacon_set_armed(
            rates?.crashBeaconEnabled != false
                && context.trackingConsent == .granted
                && source != nil
                && isSessionTracked
        )
    }

    static let defaultTimeoutMs: Int = 1_000

    // MARK: - Sending (beacon thread)

    private func send(signal: Int32) {
        let start = Date()

        lock.lock()
        let context = self.context
        lock.unlock()

        guard let context = context,
              let source = context.additionalContext(ofType: CrashBeaconSource.self),
              let body = Self.body(
                payload(signal: signal, context: context, source: source, launchTime: dd_crash_beacon_launch_time_ms()),
                stack: CrashStack.ofCrashedThread(symbolicateInProcess: symbolicateInProcess)
              ) else {
            dd_crash_beacon_finish(DDCrashBeaconResultFailed, 0)
            return
        }

        // Finish a little before the crashed thread stops waiting, so the result is on disk first.
        let timeout = max(0.1, Double(dd_crash_beacon_timeout_ms() - 100) / 1_000)
        var request = URLRequest(url: source.url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let done = DispatchSemaphore(value: 0)
        var result = DDCrashBeaconResultFailed
        sender.sendFromCrashingProcess(request: request) { outcome in
            switch outcome {
            case .success(let response) where (200..<300).contains(response.statusCode):
                result = DDCrashBeaconResultSent
            case .failure(let error as URLError) where error.code == .timedOut:
                result = DDCrashBeaconResultTimeout
            default:
                break
            }
            done.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            result = DDCrashBeaconResultTimeout
        }

        dd_crash_beacon_finish(result, Int32(Date().timeIntervalSince(start) * 1_000))
    }

    /// The process start corrected to server time, in ms: the beacon's `launch_time`, which the
    /// intake files the crash under. The late report hands the same value back.
    static func launchTime(in context: DatadogContext) -> Int64 {
        context.launchInfo.processLaunchDate
            .addingTimeInterval(context.serverTimeOffset)
            .timeIntervalSince1970.dd.toInt64Milliseconds
    }

    /// - Parameter launchTime: the value result records carry, when one is set.
    internal func payload(signal: Int32, context: DatadogContext, source: CrashBeaconSource, launchTime: Int64 = 0) -> Payload {
        let rum = context.additionalContext(ofType: RUMFatalErrorContext.self)
        let lastView = Self.lastViewSeen(in: rum, context: context)
        let now = Date().addingTimeInterval(context.serverTimeOffset)
        let exceptionName = String(cString: dd_crash_beacon_exception_name())
        let exceptionReason = String(cString: dd_crash_beacon_exception_reason())

        return Payload(
            crashId: crashId,
            applicationId: source.applicationID,
            launchTime: launchTime > 0 ? launchTime : Self.launchTime(in: context),
            date: now.timeIntervalSince1970.dd.toInt64Milliseconds,
            crashType: exceptionName.isEmpty ? Self.signalName(signal) : exceptionName,
            crashMessage: exceptionReason.isEmpty ? nil : String(exceptionReason.prefix(256)),
            sessionId: lastView?.session.id ?? rum?.sessionState?.sessionUUID.uuidString.lowercased(),
            sessionSampledForError: Self.isSampledForError(lastView: lastView, sessionState: rum?.sessionState) ? true : nil,
            viewId: lastView?.view.id,
            viewUrl: lastView?.view.url,
            viewName: lastView?.view.name,
            usrAnonymousId: context.userInfo?.anonymousId,
            usrId: context.userInfo?.id,
            version: context.version,
            buildVersion: context.buildNumber,
            env: context.env,
            service: context.service,
            osName: lastView?.os?.name,
            osVersion: lastView?.os?.version,
            deviceModel: lastView?.device?.model,
            deviceType: lastView?.device?.type?.rawValue,
            sdkVersion: context.sdkVersion,
            source: context.source,
            sourceType: context.nativeSourceOverride ?? "ios",
            arch: context.device.architecture
        )
    }

    /// The largest beacon body the intake takes, uncompressed, as the Android SDK's `MAX_BEACON_BYTES`. It is the only
    /// limit of how much stack the beacon carries.
    static let maxBodySize = 8 * 1_024

    /// The payload, encoded with as much of the stack as fits in `maxBodySize`: frames are dropped from
    /// the bottom, with the images only they referenced. The longest stack that fits is searched by halves,
    /// so a long stack is encoded a handful of times only.
    static func body(_ payload: Payload, stack: CrashStack?) -> Data? {
        let encoder = JSONEncoder()
        func encoded(keeping count: Int) -> Data? {
            var candidate = payload
            if let stack = stack, count > 0 {
                (candidate.crashStack, candidate.crashBinaryImages) = stack.trace(keeping: count)
            }
            guard let body = try? encoder.encode(candidate), body.count <= maxBodySize else {
                return nil
            }
            return body
        }
        let total = stack?.frames.count ?? 0
        if let whole = encoded(keeping: total) {
            return whole
        }
        var best: Data?
        var low = 1
        var high = total - 1
        while low <= high {
            let middle = (low + high) / 2
            if let body = encoded(keeping: middle) {
                best = body
                low = middle + 1
            } else {
                high = middle - 1
            }
        }
        return best ?? encoded(keeping: 0)
    }

    /// The view the late report will link this crash to, by the rule of RUM's `CrashReportReceiver`:
    /// only a view of the crashed session, and a view that stopped still counts in foreground, as
    /// the last screen the user saw, but not in background.
    private static func lastViewSeen(in rum: RUMFatalErrorContext?, context: DatadogContext) -> RUMViewEvent? {
        guard let view = rum?.view else {
            return nil
        }
        // A view of another session (e.g. a late update of a stopped or expired one) is never the
        // last screen of the crashed session.
        if let sessionState = rum?.sessionState, UUID(uuidString: view.session.id) != sessionState.sessionUUID {
            return nil
        }
        let isStoppedView = view.view.isActive == false
        let isInForeground = context.applicationStateHistory.currentState.isRunningInForeground
        return isStoppedView && !isInForeground ? nil : view
    }

    /// Whether the session the beacon names is kept on error, read from the same source as its id:
    /// the view when there is one, the session state otherwise.
    private static func isSampledForError(lastView: RUMViewEvent?, sessionState: RUMSessionState?) -> Bool {
        if let lastView = lastView {
            return lastView.session.sampledForError == true
        }
        return sessionState?.sampledForError == true
    }

    static func signalName(_ signal: Int32) -> String {
        switch signal {
        case SIGABRT: return "SIGABRT"
        case SIGBUS: return "SIGBUS"
        case SIGFPE: return "SIGFPE"
        case SIGILL: return "SIGILL"
        case SIGPIPE: return "SIGPIPE"
        case SIGSEGV: return "SIGSEGV"
        case SIGSYS: return "SIGSYS"
        case SIGTRAP: return "SIGTRAP"
        default: return "SIGNAL \(signal)"
        }
    }

    /// The body of `POST <intake>/crash`, as the engine reads it.
    internal struct Payload: Encodable, Equatable {
        let crashId: String
        let applicationId: String
        let launchTime: Int64
        let date: Int64
        let crashType: String
        let crashMessage: String?
        let sessionId: String?
        /// `true` when the session is collected only because it reports an error (`sessionOnError`),
        /// left out otherwise. Such a session stands for itself, not for `100 / rate` sessions, so
        /// the intake keeps its crash out of the crash-free rate even when no late report follows.
        let sessionSampledForError: Bool?
        let viewId: String?
        let viewUrl: String?
        let viewName: String?
        let usrAnonymousId: String?
        let usrId: String?
        let version: String
        /// `build_version` of the late report's events: the app's build number (`CFBundleVersion`).
        let buildVersion: String
        let env: String
        let service: String
        let osName: String?
        let osVersion: String?
        let deviceModel: String?
        let deviceType: String?
        let sdkVersion: String
        let source: String
        /// `source_type` of the late report's error (`ios`, or the cross-platform framework's).
        let sourceType: String
        let arch: String
        /// The top of the crashed thread's stack, in the lines of the late report's `error.stack`.
        var crashStack: String? = nil
        /// The images `crashStack` names, in the form of the late report's `error.binary_images`.
        var crashBinaryImages: [BinaryImage]? = nil

        /// An image of `crash_binary_images`.
        struct BinaryImage: Encodable, Equatable {
            let name: String
            let uuid: String
            let arch: String
            let isSystem: Bool
            let loadAddress: String
            let maxAddress: String

            enum CodingKeys: String, CodingKey {
                case name
                case uuid
                case arch
                case isSystem = "is_system"
                case loadAddress = "load_address"
                case maxAddress = "max_address"
            }
        }

        enum CodingKeys: String, CodingKey {
            case crashId = "crash_id"
            case applicationId = "application_id"
            case launchTime = "launch_time"
            case date
            case crashType = "crash_type"
            case crashMessage = "crash_message"
            case sessionId = "session_id"
            case sessionSampledForError = "session_sampled_for_error"
            case viewId = "view_id"
            case viewUrl = "view_url"
            case viewName = "view_name"
            case usrAnonymousId = "usr_anonymous_id"
            case usrId = "usr_id"
            case version
            case buildVersion = "build_version"
            case env
            case service
            case osName = "os_name"
            case osVersion = "os_version"
            case deviceModel = "device_model"
            case deviceType = "device_type"
            case sdkVersion = "sdk_version"
            case source
            case sourceType = "source_type"
            case arch
            case crashStack = "crash_stack"
            case crashBinaryImages = "crash_binary_images"
        }
    }
}

// MARK: - Crashed thread stack

/// The top of the crashed thread's stack, as the beacon thread resolves it.
internal struct CrashStack: Equatable {
    struct Frame: Equatable {
        /// The line of the frame, as in the crash report.
        let line: String
        /// The image the frame is in, when it is known.
        let image: CrashBeacon.Payload.BinaryImage?
    }

    let frames: [Frame]
    /// Whether the crashed thread's stack went on past `frames`.
    let isTruncated: Bool

    static let truncationLine = "\t... stack truncated"

    /// The stack the crash report gives the crashed thread, or `nil` when there is none to tell (no fatal
    /// crash handed to KSCrash yet, or the beacon does not carry stacks): the beacon never waits for one.
    ///
    /// That is the stack KSCrash recorded, or, when it recorded none for an uncaught C++ exception, the
    /// throw site `DatadogCppThrowSiteFilter` puts into the report at the next launch.
    static func ofCrashedThread(symbolicateInProcess: Bool) -> CrashStack? {
        var addresses = [UInt](repeating: 0, count: Int(DDCrashBeaconMaxStackFrames))
        var isTruncated = false
        var isCppException = false
        let count = Int(dd_crash_beacon_crash_stack(&addresses, &isTruncated, &isCppException))
        if count > 0 {
            return resolve(addresses: Array(addresses.prefix(count)), isTruncated: isTruncated, symbolicateInProcess: symbolicateInProcess)
        }
        guard count == 0, isCppException, let throwSite = ThrowSiteRecorder.recorded() else {
            return nil
        }
        return ofThrowSite(throwSite, crashDate: Date(), symbolicateInProcess: symbolicateInProcess)
    }

    /// The stack `DatadogCppThrowSiteFilter` gives the crash report from a throw site of the current
    /// process, cut to `DDCrashBeaconMaxStackFrames`, or `nil` when the filter leaves the report without
    /// one. The filter takes images and symbols from the report and the next process; both are those
    /// of the current process here.
    static func ofThrowSite(_ throwSite: ThrowSiteRecorder.ThrowSite, crashDate: Date, symbolicateInProcess: Bool) -> CrashStack? {
        guard abs(crashDate.timeIntervalSince(throwSite.date)) <= DatadogCppThrowSiteFilter.maxTimeDifference else {
            return nil
        }
        var images: [UInt: CrashBeacon.Payload.BinaryImage?] = [:]
        let resolved = throwSite.addresses.map { throwSiteFrame(at: $0, images: &images) }
        let kept = Array(resolved.dropFirst(ThrowSiteRecorder.throwSiteIndex(in: resolved.map { $0.fields })))
        guard !kept.isEmpty else {
            return nil
        }
        let frames = kept.prefix(Int(DDCrashBeaconMaxStackFrames)).enumerated().map { index, frame -> Frame in
            let fields = frame.fields
            let instructionAddress = fields["instruction_addr"] as? Int64 ?? 0
            guard let objectName = fields["object_name"] as? String, let objectAddress = fields["object_addr"] as? Int64 else {
                let line = CrashStackFrame.format(index: index, instructionAddress: instructionAddress, image: nil, symbol: nil, telemetry: NOPTelemetry())
                return Frame(line: line, image: frame.image)
            }
            var symbol: CrashStackFrame.Symbol?
            if symbolicateInProcess, let name = fields["symbol_name"] as? String, let address = fields["symbol_addr"] as? Int64 {
                symbol = (name: name, address: address)
            }
            let line = CrashStackFrame.format(
                index: index,
                instructionAddress: instructionAddress,
                image: (name: objectName as NSString, address: objectAddress),
                symbol: symbol,
                telemetry: NOPTelemetry()
            )
            return Frame(line: line, image: frame.image)
        }
        return CrashStack(frames: frames, isTruncated: kept.count > frames.count)
    }

    /// A frame with the keys `DatadogCppThrowSiteFilter.frame(at:images:loadedImages:)` gives it, and its
    /// image: the image of the report that contains the address, and the symbol of the call before it.
    private static func throwSiteFrame(
        at address: UInt64,
        images: inout [UInt: CrashBeacon.Payload.BinaryImage?]
    ) -> (fields: [String: Any], image: CrashBeacon.Payload.BinaryImage?) {
        var fields: [String: Any] = ["instruction_addr": Int64(bitPattern: address)]
        var info = Dl_info()
        var image = KSBinaryImage()
        // `ksdl_dladdr` looks in the images KSCrash writes to the report (dyld is not one of them).
        guard
            let pointer = UnsafeRawPointer(bitPattern: UInt(address)),
            ksdl_dladdr(UInt(address), &info),
            let header = info.dli_fbase,
            let fileName = info.dli_fname,
            ksdl_binaryImageForHeader(header, fileName, &image),
            address >= image.address, address - image.address < image.size
        else {
            return (fields, nil)
        }
        let path = String(cString: image.name ?? fileName) as NSString
        fields["object_addr"] = Int64(bitPattern: image.address)
        fields["object_name"] = path.lastPathComponent
        let base = UInt(image.address)
        if images[base] == nil {
            images[base] = binaryImage(image, path: path)
        }
        // The report symbolicates through an image with the same UUID.
        if image.uuid != nil, dladdr(pointer - 1, &info) != 0, let symbolAddress = info.dli_saddr, let symbolName = info.dli_sname {
            fields["symbol_addr"] = Int64(bitPattern: UInt64(UInt(bitPattern: symbolAddress)))
            fields["symbol_name"] = String(cString: symbolName)
        }
        return (fields, images[base] ?? nil)
    }

    /// Resolves return addresses to frames as KSCrash does when it writes the report: the image and symbol
    /// of the call instruction, from `ksdl_dladdr`.
    ///
    /// Stops once the lines resolved so far take more than `CrashBeacon.maxBodySize` together: the frames after them
    /// could never be sent, and resolving them would only make the crashed thread wait longer.
    static func resolve(addresses: [UInt], isTruncated: Bool, symbolicateInProcess: Bool) -> CrashStack {
        var images: [UInt: CrashBeacon.Payload.BinaryImage?] = [:]
        var frames: [Frame] = []
        var linesSize = 0
        for (index, address) in addresses.enumerated() {
            guard linesSize <= CrashBeacon.maxBodySize else {
                return CrashStack(frames: frames, isTruncated: true)
            }
            let frame = resolveFrame(index: index, address: address, images: &images, symbolicateInProcess: symbolicateInProcess)
            linesSize += frame.line.utf8.count + 1
            frames.append(frame)
        }
        return CrashStack(frames: frames, isTruncated: isTruncated)
    }

    private static func resolveFrame(
        index: Int,
        address: UInt,
        images: inout [UInt: CrashBeacon.Payload.BinaryImage?],
        symbolicateInProcess: Bool
    ) -> Frame {
        let instructionAddress = Int64(bitPattern: UInt64(address))
        var info = Dl_info()
        guard ksdl_dladdr(kssymbolicator_callInstructionAddress(address), &info), let fileName = info.dli_fname else {
            let line = CrashStackFrame.format(index: index, instructionAddress: instructionAddress, image: nil, symbol: nil, telemetry: NOPTelemetry())
            return Frame(line: line, image: nil)
        }
        let base = UInt(bitPattern: info.dli_fbase)
        let path = String(cString: fileName) as NSString
        let symbolAddress = Int64(bitPattern: UInt64(UInt(bitPattern: info.dli_saddr)))
        let symbol = symbolicateInProcess ? info.dli_sname.map { (name: String(cString: $0), address: symbolAddress) } : nil
        let line = CrashStackFrame.format(
            index: index,
            instructionAddress: instructionAddress,
            image: (name: path.lastPathComponent as NSString, address: Int64(bitPattern: UInt64(base))),
            symbol: symbol,
            telemetry: NOPTelemetry()
        )
        if images[base] == nil {
            var image = KSBinaryImage()
            images[base] = info.dli_fbase.flatMap { header in
                ksdl_binaryImageForHeader(header, fileName, &image) ? binaryImage(image, path: path) : nil
            }
        }
        return Frame(line: line, image: images[base] ?? nil)
    }

    private static func binaryImage(_ image: KSBinaryImage, path: NSString) -> CrashBeacon.Payload.BinaryImage? {
        guard let uuid = image.uuid else {
            return nil
        }
        let shared = BinaryImage(
            libraryName: path.lastPathComponent,
            uuid: UUID(uuid: uuid.withMemoryRebound(to: uuid_t.self, capacity: 1) { $0.pointee }).uuidString,
            architecture: String(cString: kscpu_archForCPU(cpu_type_t(image.cpuType), cpu_subtype_t(image.cpuSubType))),
            path: path,
            loadAddress: image.address,
            maxAddress: image.address + image.size
        )
        return CrashBeacon.Payload.BinaryImage(
            name: shared.libraryName,
            uuid: shared.uuid,
            arch: shared.architecture,
            isSystem: shared.isSystemLibrary,
            loadAddress: shared.loadAddress,
            maxAddress: shared.maxAddress
        )
    }

    /// The first `count` frames as the payload carries them, with the images they name, once each. A
    /// stack cut short ends with `truncationLine`.
    func trace(keeping count: Int) -> (stack: String, images: [CrashBeacon.Payload.BinaryImage]?) {
        let kept = frames.prefix(count)
        var lines = kept.map { $0.line }
        if isTruncated || count < frames.count {
            lines.append(Self.truncationLine)
        }
        var images: [CrashBeacon.Payload.BinaryImage] = []
        for image in kept.compactMap({ $0.image }) where !images.contains(image) {
            images.append(image)
        }
        return (lines.joined(separator: "\n"), images.isEmpty ? nil : images)
    }
}

extension CrashBeacon: FeatureMessageReceiver {
    func receive(message: FeatureMessage, from core: DatadogCoreProtocol) -> Bool {
        if case .context(let context) = message {
            update(context: context)
        }
        // Never claims a message: the crash context provider handles the same ones.
        return false
    }
}

// MARK: - Results

/// What crashed processes recorded about their beacons, one file per crash id: a crash report can be
/// kept across launches, and another crash can happen in the meantime.
internal struct CrashBeaconResults {
    /// How long a result waits for its report. The intake drops events older than a day.
    static let retention: TimeInterval = 7 * 24 * 60 * 60
    /// How far from the crash a result is written: the beacon wait and a margin.
    static let matchWindow: TimeInterval = 10

    let directory: URL

    func url(forCrashId crashId: String) -> URL {
        directory.appendingPathComponent(crashId)
    }

    /// The result recorded for this crash, left on disk until its report is processed.
    func result(forCrashId crashId: String) -> CrashBeaconResult? {
        guard let data = try? Data(contentsOf: url(forCrashId: crashId)), data.count == Int(DDCrashBeaconRecordSize) else {
            return nil
        }
        let bytes = [UInt8](data)
        let duration = Int64(Int32(bitPattern: UInt32(bytes[1]) | UInt32(bytes[2]) << 8 | UInt32(bytes[3]) << 16 | UInt32(bytes[4]) << 24))
        let launchTimeOffset = 1 + 4 + Int(DDCrashBeaconIdLength)
        let launchTime = Int64(bitPattern: (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[launchTimeOffset + $1]) << (8 * UInt64($1)) })

        let status: CrashBeaconResult.Status
        switch bytes[0] {
        case UInt8(DDCrashBeaconResultSent.rawValue): status = .sent
        case UInt8(DDCrashBeaconResultTimeout.rawValue): status = .timeout
        case UInt8(DDCrashBeaconResultFailed.rawValue): status = .failed
        case UInt8(DDCrashBeaconResultSkipped.rawValue): status = .skipped
        default: return nil
        }
        return CrashBeaconResult(status: status, duration: duration, launchTime: launchTime > 0 ? launchTime : nil)
    }

    func remove(crashId: String) {
        try? FileManager.default.removeItem(at: url(forCrashId: crashId))
    }

    /// The crash id of the result written closest to `date`, for a report that lost its context.
    func crashId(recordedAround date: Date) -> String? {
        files()
            .map { (crashId: $0.url.lastPathComponent, distance: abs($0.modifiedAt.timeIntervalSince(date))) }
            .filter { $0.distance <= Self.matchWindow }
            .min { $0.distance < $1.distance }?
            .crashId
    }

    /// Removes the results no report came for.
    func removeExpired(now: Date = Date()) {
        for file in files() where now.timeIntervalSince(file.modifiedAt) > Self.retention {
            try? FileManager.default.removeItem(at: file.url)
        }
    }

    private func files() -> [(url: URL, modifiedAt: Date)] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return urls.compactMap { url in
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).flatMap { $0.map { (url, $0) } }
        }
    }
}
