# Flashcat iOS SDK - Changelog

> Flashcat SDK 基于 [Datadog iOS SDK](https://github.com/DataDog/dd-sdk-ios) 构建，采用独立版本号体系。  
> 每个版本对应的 upstream Datadog 版本见各版本说明。
> Flashcat SDK is built on [Datadog iOS SDK](https://github.com/DataDog/dd-sdk-ios) with independent versioning.  
> Each version corresponds to an upstream Datadog version as noted in the release description.

---

## [Unreleased]

---

## [0.11.1] - 2026-12-31

**Based on Datadog iOS SDK 3.6.0** (same upstream as 0.11.0, no upstream sync)

### Fixed

- A fatal App Hang (the app was killed while its main thread was hanging) is reported again on the next launch. In 0.11.0 it was dropped.

---

## [0.11.0] - 2026-12-28

**Based on Datadog iOS SDK 3.6.0** (same upstream as 0.10.0, no upstream sync)

### Breaking Changes

- The no-op Session Replay is removed: the SPM library `FlashcatSessionReplay-NoOp` and the `FlashcatSessionReplay-NoOp` podspec. Depend on `FlashcatSessionReplay` instead. An existing `SessionReplay.enable(with:)` call, which did nothing so far, then starts recording, for every sampled RUM session unless `replaySampleRate` is set (default 100).

### Changed

- A RUM resource whose request spans a period with the app in the background (including one started while the app is in the background) is reported without `resource.duration`: a response that arrives while the app is suspended is only processed once the app resumes, so the measured time includes the suspended time. Everything else on the resource (URL, method, status code, size, timing phases, trace ids) is unchanged; `inactive` counts as foreground, as for the Time-to-Network-Settled metric, and so does the time before the first foreground when the user launches the app.

### Added

- Session Replay: the `FlashcatSessionReplay` library (SPM) and pod (CocoaPods) record the screens of a RUM session as wireframes. Nothing is recorded until the app calls `SessionReplay.enable(with:)`; by default all text and images are masked and touches are not recorded.
- The crash beacon carries the top of the crashed thread's stack (`CrashReporting.Configuration(crashBeaconStackEnabled:)`, default `true`, only used with `crashBeaconEnabled`; Objective-C: `enable(symbolicateInProcess:handlesMachExceptions:takesOverCrashHandlers:crashBeaconEnabled:crashBeaconStackEnabled:)`), so a crash whose late report never arrives still shows where it happened.
  - `crash_stack` holds as many frames as fit in the beacon's 8 KB, in the lines of the late report's `error.stack` (with function names when `symbolicateInProcess` is on), and `crash_binary_images` the images they are in, in the form of `error.binary_images`. The beacon also carries `source_type` and `arch`, as the late report's error does.
  - The stack is the one KSCrash walks for the report: on the crashed thread, before the report is written, a callback copies KSCrash's stack cursor and keeps the return addresses in a buffer allocated at startup, without allocating, locking or running Objective-C or Swift. The beacon thread resolves them to images and symbols; a beacon never waits for a stack.
  - When KSCrash has no stack for an uncaught C++ exception (one thrown on the thread KSCrash was installed on), the beacon carries the throw site the SDK's terminate handler recorded, as the late report does.
  - The beacon stays under 8 KB: frames are dropped from the bottom with the images only they referenced, and a stack that was cut short ends with a `\t... stack truncated` line.
  - KSCrash is now pinned to 2.5.1 in `Package.swift` too, as the callback reads KSCrash's crash context.
- The crash beacon carries `build_version`, the app's build number (`CFBundleVersion`), as the late report's events do.

### Fixed

- SwiftUI automatic view tracking names a view after the page type it shows: modifiers (`ModifiedContent`), lazy and optional destinations, sheets and generic pages resolve to the page, and nested types keep their outer type (`Outer.Inner`). Before, such a view could be named after its first modifier, its generic argument or a SwiftUI container. Views are renamed on upgrade, so dashboards or monitors that filter on the old names need updating.
- A SwiftUI page already tracked with `.trackRUMView(name:)` is no longer also tracked automatically.
- `view.url` of an automatically tracked SwiftUI view is the view name, not the hosting controller's class name, unless the predicate sets a `path`.
- Crash beacon: an uncaught `NSException` or C++ exception now sends its beacon once the crash report is written, from the uncaught exception handler and the C++ terminate handler, instead of on the `SIGABRT` that follows. Until that signal, the other crash reporters of the app handle the exception in turn, and the process could end on the way: such crashes then sent no beacon, and their report carried no `error.beacon`.
- `DDRUMConfiguration.beforeSampling` (Objective-C) now leaves the incoming rate in place when the block returns an object that is not an `NSNumber`. Objective-C does not check the declared return type, so such a block crashed session creation (for example an `NSArray`) or, for an `NSString`, was read as its numeric value, `@"abc"` as 0, which stopped collection.
- The first events after `RUM.enable` now carry `usr.anonymous_id`. The stored identifier was read in the background, so a view that ended before the read completed, typically the `ApplicationLaunch` view of an app whose first screen starts right after the SDK (as in React Native), had no anonymous id, and neither did the session it started. `RUM.enable` now waits for that read, at most 0.1 seconds.
- A session kept only because it reports an error (`sessionOnError`) keeps at most the 20 newest actions with the same target name (after the action event mapper, case-sensitive) of the minute before the error, so an action repeated over and over no longer pushes the rest of that minute out. Actions without a name are not limited.
- A crash reported more than 23 hours after it happened, when the app is first opened again a day or more later, is no longer refused by the intake: its error and view are dated when they are reported, and the error carries the time of the crash, on the device clock, in `crash.crashed_at_ms`. The crash is reported in a session of its own, with a single closed view (`session.is_active` and `view.is_active` false, `view.time_spent` 0, as the time was spent in the session the crash happened in) that counts the crash and keeps the name, URL and sampling of the view it happened on, and that view is sent whatever the delay.
- A crash reported in a session of its own (one with no session, or reported late) is reported in a session and view whose ids are derived from the crash id, so a crash processed again lands in the same session and view, and that session is reported as no longer active (`session.is_active: false`). A crash with a session but no view is reported in a view whose id is derived the same way. A crash without a crash id (it happened before its context was saved, or was recorded by an earlier SDK version) is identified by its report's incident identifier instead, which also becomes its `error.id` (or an id derived from it when it is not a UUID).
- A crash now reports whether the app was in the foreground when it happened (`view.in_foreground` on its error), from the app state saved with the crash. A crash in the background is often linked to the last view the user saw, which did not tell it apart, so it could be counted as a foreground crash. When the crash's saved context could not be read, the error leaves it out rather than report the state of the launch that sent it.

---

## [0.10.0] - 2026-11-11

**Based on Datadog iOS SDK 3.6.0** (same upstream as 0.9.1, no upstream sync)

### Added

- Crash beacon (`CrashReporting.Configuration(crashBeaconEnabled:)`, default `false`; Objective-C: `enable(symbolicateInProcess:handlesMachExceptions:takesOverCrashHandlers:crashBeaconEnabled:)`): when the app crashes in the foreground, a beacon of a few hundred bytes, without stack, is sent while the crash ends the process, so the crash is counted even if the app is never opened again. The full report still follows on the next launch, with the same id as `error.id`, and carries what became of the beacon in `error.beacon`.
  - The crashed thread waits for the beacon at most 1 second, so a foreground crash keeps the process up to 1 second longer (a crash on the main thread shows as a short freeze). Remote configuration can set the wait between 0.5 and 2 seconds (`rum.crashBeaconTimeoutMs`) or turn beacons off (`rum.crashBeaconEnabled`), but cannot turn them on.
  - The beacon carries the name and reason of an uncaught `NSException`. Other crashes, C++ exceptions included, are reported in the beacon by their signal only (e.g. `SIGABRT`).
  - `error.beacon.launch_time` repeats the beacon's `launch_time`, so the intake files the beacon and the late report under the same launch.
  - A beacon for a session kept only because it reports an error (`sessionOnError`) carries `session_sampled_for_error: true`, so the intake can keep that crash out of rates computed over sampled sessions even when the late report never arrives.
  - Sent only in foreground, with tracking consent granted, for a session RUM tracks, and never while a debugger is attached. It goes to `<RUM intake>/crash` (the RUM custom endpoint, when set) on the HTTP client of the uploads.
  - The crashed thread only runs async-signal-safe code (a pipe write and a bounded `poll()`); the beacon is built and sent by a thread prepared at startup. It also runs when `takesOverCrashHandlers` is enabled.
  - Only the first fatal signal sends a beacon. A fatal signal on another thread while it waits (two threads crashing at the same time, also with `handlesMachExceptions` enabled) waits for that beacon to end, at most the beacon timeout plus 100 ms, before it ends the process, so the beacon is not cut short. When the beacon's own thread crashes while sending, the wait times out and the result is recorded as `timeout`.
- `RUM.Configuration.trackActiveDevices` (default `true`, also `DDRUMConfiguration.trackActiveDevices`): the SDK sends one small request to `{intake}/api/v2/rum/active` when the app is in use, at most once per local day, device and user, so a session too short to upload its events (they are only sent on the next launch) still counts the device as active that day. Sent straight away, not with the event batches, only while the app is active in the foreground with tracking consent granted, and regardless of session sampling; it carries the app, OS and device fields with the anonymous and user ids. One that cannot be delivered is kept and sent later with its age, up to 72 hours after the app was used. Withdrawing consent or turning the option off deletes what was kept.

### Fixed

- A crash with no session of its own (it happened before the first session started, or its crash context was lost) is no longer dropped when session-on-error is in force and the sample rate misses the new session it is reported in. That session is drawn like any other new session (remote configuration, then `beforeSampling`), and when the rate misses it the crash is reported in a session kept on error (`session.sampled_for_error = true`, session sample rate 0).
- CPU usage stays accurate around app activity changes: it no longer freezes when the CPU time cannot be read as the app becomes active, a failed read as the app resigns active starts the inactive period at the last successful read, and a repeated resign-active notification is ignored. Values are now reported for views whose samples are at least 0.9 seconds apart (previously more than 1 second), so views shown for about 1 second get a value.
- With `handlesMachExceptions` enabled and `takesOverCrashHandlers` disabled, the crash reporter no longer lists the process's threads at install; the list is only needed by the takeover.
- The SDK's C++ terminate handler no longer stays on the stack of an uncaught C++ exception: it hands over to KSCrash's with a tail call. Since 0.9.0 its frames sat between the crash handler and the C++ runtime, so another crash reporter in the app that groups crashes by their top frames left out the throw site, grouped C++ crashes thrown at different places together, and showed them as coming from this SDK.

---

## [0.9.1] - 2026-11-06

**Based on Datadog iOS SDK 3.6.0** (same upstream as 0.9.0, no upstream sync)

### Fixed

- An uncaught C++ exception thrown on the thread that enabled crash reporting (usually the main thread) is reported with the stack of its throw site when KSCrash's `__cxa_throw` interception does not take effect, as seen on some devices; it was reported with an empty stack. The throw site is now recorded at terminate time with every configuration, not only with `takesOverCrashHandlers`, and taken with `backtrace()`.

---

## [0.9.0] - 2026-11-03

**Based on Datadog iOS SDK 3.6.0** (same upstream as 0.8.0, no upstream sync)

### Added

- `CrashReporting.Configuration(takesOverCrashHandlers:)` (default `false`): keep the crash handlers in place once crash reporting is enabled. Code in the app's own images (the app and its embedded frameworks), such as another crash reporter that installs its handlers later or re-installs them periodically, can no longer replace or reset the crash signal handlers, the uncaught `NSException` handler or the C++ terminate handler: its calls to `sigaction`, `signal`, `NSSetUncaughtExceptionHandler` and `std::set_terminate` are recorded instead of applied, and it is told its handler is installed. Crashes raised by the process itself (`abort()`, uncaught `NSException` and C++ exceptions) are then always recorded first; together with `handlesMachExceptions`, hardware exceptions are too. Also available to Objective-C as `+[DDCrashReporter enableWithSymbolicateInProcess:handlesMachExceptions:takesOverCrashHandlers:]`.
  - Each crash is still passed on, once recorded, to the handler installed before crash reporting was enabled or, for a crash signal, to the one another library installed since: another crash reporter still receives crashes, after this one. Uncaught `NSException`s are passed on to the handler installed before crash reporting was enabled and then to the one another library installed since. Uncaught C++ exceptions are passed on to the terminate handler installed before crash reporting was enabled only: a terminate handler installed since is not called.
  - A library that already rewrote the app's calls to these functions (for example to wrap `sigaction`) keeps receiving the calls that are let through, from the images loaded before crash reporting is enabled.
  - Uncaught C++ exceptions are reported with the stack of their throw site when the crash reporter could not capture it at throw time (for example because another library linked into the app defines its own `__cxa_throw`). `std::terminate()` called without an exception is reported as an abort with its stack.
  - `SIGPIPE` is not affected. Calls made by system frameworks are not affected.
  - Limitations: Mach exception ports are not guarded, so a library that calls `task_set_exception_ports` can still handle hardware exceptions before this one when `handlesMachExceptions` is enabled. In arm64e images, calls made through authenticated symbol pointers are not rewritten. When a handler is replaced through a path that is not guarded, it is reported through telemetry. The takeover is skipped when the Address Sanitizer or the Thread Sanitizer is loaded.
  - It does not remove a known hang in KSCrash: its crash handler formats text with `snprintf`, which takes a libc lock, so a crash while another thread holds that lock can still make the app hang until the system ends it, and that crash is lost.
  - Do not enable it in an app that installs its own handler for crash signals after crash reporting is enabled and relies on it at runtime (for example a runtime that recovers from invalid memory accesses): that handler is no longer installed.
- Recommended setup for the most complete crash reporting: call `CrashReporting.enable()` first, before any other crash reporter is started and before `RUM.enable()`.
- RUM view events report CPU usage as percentages, comparable across devices with different core counts: `view.cpu_usage_average` / `view.cpu_usage_max` for the app process (percentage of all cores) and `view.main_thread_cpu_usage_average` / `view.main_thread_cpu_usage_max` for the main thread (percentage of one core). Time spent while the app is inactive is not counted, and nothing is reported for views shorter than 1 second in foreground.

### Fixed

- A crash is attributed to the RUM session and view it happened in when `CrashReporting.enable()` is called after `RUM.enable()`. RUM passed its session state, last view and global attributes to crash reporting as one-off messages, which a crash reporter enabled later never received: the crash context lacked the session state until the next session started (and the view until the next view update), so a crash in between was reported in a new session, after a new sampling draw, even when the session it happened in was sampled out. RUM now shares this state through the SDK context, which crash reporting reads whenever it is enabled; it is also included in the crash context written before `enable()` returns. The order in which the two features are enabled no longer matters. Crash reports written by earlier versions are read as before.
- A crash is no longer dropped because no RUM view was active when it happened.
  - In foreground, a crash after the last tracked view stopped (for example while a view controller that the views predicate does not track is presented over it) is linked to that view, the last screen the user saw. Previously it was dropped. Fatal App Hangs in this situation are linked to that view as well.
  - In background, a crash with no active view is reported in a "Background" view of its session whether or not `trackBackgroundEvents` is enabled. Previously it was dropped when `trackBackgroundEvents` was disabled. The option still applies to every other background event. Sessions that crash in background are now counted, so session counts can rise and crash-free session rates can fall after upgrading, without any change in the app.
  - Crashes in a session that was not sampled are still not reported, and a crash is never linked to a view of an earlier session. A crash after `stopSession()` and before the next session starts is still not reported in foreground.
- A crash at launch while pending crash reports were being read no longer hangs the app. Reading a report takes a libc lock that KSCrash's crash handler also needs, so a crash at that moment made the handler wait forever: the app froze until the system killed it, and that crash was lost. Pending crash reports are now read 5 seconds after `CrashReporting.enable()`, outside the window in which a crash loop at launch crashes. Whether the previous launch crashed is still known right away, from the report IDs and without reading any report, so Watchdog Termination tracking is unaffected; a report kept from an earlier launch no longer counts as a crash of the last launch.
- A crash during the sending of pending crash reports no longer loses them. Reports were deleted as soon as they were handed to RUM, before RUM had written them. Each report is now read, sent and deleted one at a time, and deleted only once RUM has written its error to disk (a failed update of the view written with it does not send the error again); a report whose write is not confirmed within 10 seconds, or that no feature receives (RUM not enabled in that launch), is kept and sent again at a later launch. A report whose error fails to be written is kept for 3 reads at most, and one whose error can never be written (it cannot be encoded or is too large) is deleted; both are reported through telemetry.
- Pending crash reports are no longer lost when every launch ends within the 5 seconds before they are read (a crash loop, or a process the system ends right away). After two launches in a row that ended before reading them, they are read as soon as `CrashReporting.enable()` is called, and again 5 seconds later if that first read could not send them (for example because `RUM.enable()` was not called yet). This is a trade-off: in a crash loop, pending reports are read early, and a crash during that read can, in rare cases, make the app hang until the system terminates it, losing that crash; without it, every report of the loop would be lost.
- Whether the previous launch crashed no longer depends on the order of report IDs, which derive from the clock: a crash recorded after the clock moved backwards is detected.
- The throw site of an uncaught C++ exception is recorded without allocating, taking locks, looking up symbols or encoding JSON on the crashing thread, which could hang the crash: the stack is read by following frame pointers. It is symbolicated at the next launch. Uncaught `NSException`s are no longer recorded this way: they have their own stack.
- A crash recorded while tracking consent was `.pending` is kept until consent is resolved, instead of being written under the consent of the next launch (and discarded if consent was still pending when the app was next started). It is sent as soon as consent is granted, in that launch or a later one, and deleted if consent is declined. Nothing is sent before consent is granted. Such reports count towards the 5 kept reports; KSCrash drops the oldest ones. Crashes recorded with `.granted` or `.notGranted` consent are handled as before.
- A crash is no longer dropped because its crash context is missing or cannot be read (for example a crash before the first crash context reached the crash reporter on a busy device). It is reported in a session of its own and written under the current consent, never bypassing it. The OS is the crashed process's, from the crash report, and so are the app version and build unless the current version is not the app bundle's (set by a cross-platform framework or as a custom version), in which case the current one is kept; the rest comes from the current launch, without the current session's view and attributes. It carries no user or account information: the user of the current launch may not be the one who crashed.
- A crash in the CPU vital when the system CPU tick counter wraps around (from upstream [DataDog/dd-sdk-ios#2968](https://github.com/DataDog/dd-sdk-ios/pull/2968)).

### Breaking Changes

- `RUMPayloadMessages.viewReset` is removed. RUM no longer sends it: the fatal error context it shares through the core context (`RUMFatalErrorContext`) carries no view when there is none.
- `Crash` carries a `completion(CrashReportOutcome)` closure, which the receiver of a `Crash` message must call once it has written the crash (`.processed`), decided not to write it (`.processed`), or could not write it (`.writeFailed`, the report is kept for a limited number of reads). A receiver that handles `Crash` without calling it makes the report wait 10 seconds and be sent again at the next launch.
- `CrashReportingPlugin` gains `unreadLaunches` and `resetUnreadLaunches()`, with default implementations returning 0 and doing nothing. `DDCrashReport` gains `system`, set to `nil` by default.
- `CrashReportingPlugin` requires `crashedLastLaunch` (whether the previous run of the app crashed, answered without reading crash reports), and `readPendingCrashReports(completion:)` is replaced by `readPendingCrashReports(process:)`, which passes the pending reports one at a time, oldest first: the plugin deletes a report once `process` returns `.processed`, keeps it when it returns `.kept`, and keeps it for at most 3 reads when it returns `.writeFailed`. Custom `CrashReportingPlugin` implementations must adopt both; apps using the built-in crash reporting are unaffected.

---

## [0.8.0] - 2026-10-26

**Based on Datadog iOS SDK 3.6.0** (same upstream as 0.7.1, no upstream sync)

### Added

- `CrashReporting.Configuration(handlesMachExceptions:)` (default `false`): also catch crashes through a Mach exception handler. The kernel delivers hardware exceptions (segmentation faults, bus errors, Swift runtime traps) to Mach exception handlers before turning them into signals, so these crashes are recorded first even when another library has installed its own signal handler on top of the SDK's and does not pass the signal on. Crashes the process raises itself (`abort()`, uncaught `NSException` or C++ exception) are unchanged. Not active while a debugger is attached. Also available to Objective-C as `+[DDCrashReporter enableWithSymbolicateInProcess:handlesMachExceptions:]`.
  - On ARM, a crash caught this way reports the same type as when it is caught by the signal handler: the kernel gives `SIGSEGV`, `SIGBUS` and `SIGILL` a fixed code (`SEGV_ACCERR`, `BUS_ADRALN`, `ILL_ILLTRP`), which the report uses instead of KSCrash's `*_NOOP`. Other architectures keep KSCrash's code.
  - Do not enable it in an app that recovers from hardware exceptions at runtime (for example a Go core built with gomobile, or Mono / .NET, which turn invalid memory accesses into catchable errors): such an exception is recorded as a crash although the app keeps running, and crash reporting stops for the rest of the process.

### Fixed

- A crash in the first seconds after `CrashReporting.enable()` is no longer dropped. The crash context reached the crash reporter only after several asynchronous hops, which can take seconds at launch; a crash in between was recorded without it and discarded at the next launch. The context known at `enable()` is now written before `enable()` returns (waiting at most 100 ms for it).
- Crash reporting keeps up to 5 crash reports and sends every pending one at the next launch, oldest first, each with the context of the process that crashed. Previously only one report was kept, so when the app crashed again before the previous crash was sent (for example a crash loop at launch), the earlier crashes were lost. A report that cannot be read is dropped without affecting the others.
- A crash recorded while tracking consent was `.pending` is no longer discarded. It is processed at the next launch and written under the consent in force at that point, like any other event collected while consent is pending: uploaded if the user grants consent during that launch, discarded if they decline or if consent is still pending when the app is next started (pending data does not outlive the launch that collected it). Nothing is sent before consent is granted. A crash recorded with `.notGranted` consent is still discarded.

### Breaking Changes

- `CrashReportingPlugin.readPendingCrashReport(completion:)` is replaced by `readPendingCrashReports(completion:)`, which passes every pending report at once, oldest first (an empty array when there is none). Custom `CrashReportingPlugin` implementations must adopt the new requirement; apps using the built-in crash reporting are unaffected.

---

## [0.7.1] - 2026-10-25

**Based on Datadog iOS SDK 3.6.0** (same upstream as 0.7.0, no upstream sync)

### Fixed

- Network instrumentation reads a task's response in the completion callback instead of later on its own queue. Reading it after the callback returned could touch an object the system (or a custom `URLProtocol`) had already released, and crash.
- Network instrumentation replaces a task's `currentRequest` only when it actually changed the request (tracing headers injected). Requests it leaves untouched are no longer written back into the task.
- Crash reporting passes the crash context to KSCrash as a NUL-terminated string. The raw bytes had no terminator, so KSCrash could read past the end of the buffer while copying it.
- Uncaught C++ exception crashes now carry the exception type and its `what()` reason: `Terminating app due to uncaught C++ exception '<type>', reason: '<reason>'.` They were previously reported only as `Application crash: SIGABRT (Abort trap)`. The error type stays `SIGABRT (#0)`, as for `NSException`.

### Changed

- KSCrash is updated from 2.5.0 to 2.5.1, a bug-fix release (memory safety fixes, including a crash in the C++ exception handler for throws on background threads). Swift Package Manager now resolves KSCrash within 2.5.x only.

---

## [0.7.0] - 2026-10-09

**Based on Datadog iOS SDK 3.6.0** (same upstream as 0.6.0, no upstream sync)

### Added

- `RUM.Configuration(sessionOnError:)`: a session the sample rate leaves out is still collected in memory, keeping about the last minute of events. If it reports an error, those events are sent (views first, then errors, then the rest) and the session continues as an ordinary one; if it ends without an error, everything is thrown away and the backend never hears of it. The switch can also be set from the console through remote configuration (`rum.sessionOnError`) when `remoteConfigurationEnabled` is on, and the console value wins.
  - Events of such a session carry `session_sample_rate = 0`, and its views carry `session.sampled_for_error = true`.
  - `setForcedSession()` and a crash release a held session at once; going to the background sends a release already queued.
  - Until its events are released, `currentSessionID` returns `nil` and `onSessionStart` reports the session as discarded.
  - Withdrawing tracking consent throws the held events away; they never follow a later error out.
- `sessionReplayOnError` does the same for Session Replay. The Session Replay module is not published to CocoaPods.

---

## [0.6.2] - 2026-09-14

**Based on Datadog iOS SDK 3.6.0** (same upstream as 0.6.0, no upstream sync)

0.6.1 was tagged, but its release job stopped at the unit tests before publishing, so it was never published to CocoaPods and should not be used from Swift Package Manager either. 0.6.2 carries the same fix.

### Fixed

- The remote sampling configuration request sends the running SDK's name in `sdk` instead of the literal `ios` (the change described under 0.6.1).

---

## [0.6.1] - 2026-09-14 (not published)

**Based on Datadog iOS SDK 3.6.0** (same upstream as 0.6.0, no upstream sync)

### Fixed

- The remote sampling configuration request now sends the running SDK's name in `sdk` instead of the literal `ios`. A cross-platform wrapper sets `context.source` to its own name (`react-native`, `flutter`, ...) and the native SDK already stamps that value on every event it sends; the configuration request was the one place that disagreed, so a configuration rule targeting the wrapper never matched the app running it. The same request already reported the wrapper's `sdk_version`, which made a single request describe itself as two different SDKs. A native app is unaffected — `source` falls back to `ios` when no wrapper sets it.
  - **Rollout note:** an app embedding a wrapper now sends the wrapper's name, so a rule written against `sdk=ios` to reach such an app stops matching and has to be retargeted.

---

## [0.6.0] - 2026-09-06

**Based on Datadog iOS SDK 3.6.0** (same upstream as 0.5.0, no upstream sync)

### Added

- **Remote sampling configuration for RUM**: `RUM.Configuration.remoteConfigurationEnabled` (default `false`). When enabled, the SDK asks the RUM intake for the session sample rate at SDK initialisation and again whenever a session is created, so the rate can be changed from the console without shipping a release. When it is off, no extra request is made and behaviour is unchanged.
  - The request is `GET {intake}/config`, derived the same way as the event intake (`customEndpoint ?? site.endpoint + api/v2/rum`), so an application behind a proxy does not end up with one going through it and the other not.
  - The request goes out when `RUM.enable()` is called and is **not gated on `TrackingConsent`**. It carries the client token, `env`, the application version and the SDK version, and no user data.
  - A failed, timed-out, unreadable or unsupported response leaves the values already in force untouched — they are never cleared. Failures are retried after 5s and 60s and then wait for the next session; a session starting mid-backoff asks straight away rather than waiting the retry out. The request gives up after 10s.
  - Only a response carrying the endpoint's own envelope — `schema_version`, a whole `version`, a boolean `enabled`, and `rum` as an object — is read as a configuration. Anything else is treated as a request that did not arrive, because `version` is a floor that only ever moves forward: a stray number taken from some other 200 would refuse every genuine answer beneath it, the console's own repair included.
  - Inside a valid envelope, a knob this SDK cannot use (wrong type, or a rate outside `0...100`) is dropped on its own and the rest of the configuration still applies.
  - The values the console provided are persisted in the application's own container, so the first session after a cold start already draws under them.
- **`RUM.Configuration.beforeSampling`**: the host application's last word on each session draw. It receives the rate that would apply and the console's custom values, and returns a rate to override it or `nil` to leave it alone. A returned value outside `0...100` is ignored and the incoming rate applies.
- **`RUMMonitorProtocol.setForcedSession()`**: collects the visitor's session regardless of the sample rates, for the lifetime of the process.
- **`RUMMonitorProtocol.getRemoteConfig()`**: reads the custom values the console delivered, decoded.
- All of the above are available to Objective-C: `DDRUMConfiguration.remoteConfigurationEnabled`, `DDRUMConfiguration.beforeSampling` (with `DDRUMBeforeSamplingContext`), `-[DDRUMMonitor setForcedSession]` and `-[DDRUMMonitor getRemoteConfig]`. The `beforeSampling` block returns `NSNumber *` rather than `float`, because "no opinion" has to be expressible as `nil` and `0` is a rate somebody may well mean.

### Changed

- `_dd.configuration.session_sample_rate` on RUM events now reports **the rate that actually decided the session** — the console's value, the value passed to `init`, or whatever `beforeSampling` returned — where it previously always reported the value passed to `init`. With remote configuration off and no `beforeSampling` hook, the reported value is unchanged.
- View events carry `_dd.configuration.rc_version`, naming the console configuration the session was drawn under. It is absent when no remote configuration was in effect.
- A crash that arrives with no session of its own to speak for it is drawn and reported at the rate the console set, not at the value passed to `init`, so the console's rate — zero included — governs that path too.
- Ending a session so the next one can be drawn under changed rates (or under `setForcedSession()`) is no longer recorded as the application having stopped collection. It previously suppressed the handling of events arriving with no active view, which meant raising a rate off zero while the app sat in the background switched off the very background events the change was meant to start collecting.
- An `NSException` raised by an Objective-C `beforeSampling` block is caught and read as "no opinion", leaving the incoming rate in place. It runs inside session creation, and a mistake about which sessions to keep must not be fatal to the host application.

### Breaking Changes

- `RUMMonitorProtocol` gained two required methods, `setForcedSession()` and `getRemoteConfig()`. Code that implements this protocol itself — a test double, most likely — must add them to compile. Integrating through `RUMMonitor.shared()` is unaffected.

---

## [0.5.0] - 2026-06-11

**Based on Datadog iOS SDK 3.6.0**（与 0.4.0 同上游，无上游同步）

### Added

- Crash Reporting **进程内符号化**（in-process symbolication）：新增 `CrashReporting.Configuration(symbolicateInProcess:)`（默认 `true`），崩溃栈在设备端直接由 KSCrash `dladdr` 解析的符号生成，并对 Swift 符号做 `swift_demangle` 还原为可读形式（对标 Bugly），无需上传 dSYM。新增 `CrashReporting.enable(with:)` 与 `CrashReporting.enable(symbolicateInProcess:)` 重载；ObjC / C 符号原样透传，未解析帧回退为 `??? 0xADDR 0x0 + 0`。
- Logs 与 Session Replay 的独立 **No-Op pods**：`FlashcatLogs-NoOp`、`FlashcatSessionReplay-NoOp`，便于在不引入完整实现时满足依赖。

### Changed

- Release workflow 与 CI 校验矩阵纳入新的 No-Op 模块。
- README 修正各模块的 Swift module import 名。

### Flashcat Specific

- SDK 版本号更新为 `0.5.0`，所有 `Flashcat*.podspec` 与 `DatadogCore/Sources/Versioning.swift` 的 `__sdkVersion` 同步为 `0.5.0`。

### Breaking Changes

- 无。本版本所有公共 API 变更均为新增（additive），向后兼容 0.4.0。

---

## [0.4.0] - 2026-02-02

**Based on Datadog iOS SDK 3.6.0**

### Added

- Device 硬件信息采集：上报 CPU 逻辑核心数 (`logical_cpu_count`) 和总内存 (`total_ram`)。
- Trace Sampling Decision 机制，支持 manual keep / drop，并在 Datadog、B3、W3C trace headers 中传播采样决策。
- CrossPlatformExtension 与 SharedContext 支持，用于跨平台 SDK 读取 Core 上下文。
- RUM App Launch 指标：新增 TTID（Time To Initial Display）和 TTFD（Time To Full Display），并区分 cold / warm / prewarmed startup。
- RUM Alert、Confirmation Dialog、Action Sheet 自动埋点及对应集成测试。
- Session Replay 的 screen-change based recording 相关内部实现，包括 `ScreenChangeMonitor`、`ScreenChangeScheduler` 和 CALayer 变化聚合。

### Changed

- 同步上游 Datadog iOS SDK 从 3.3.0 到 3.6.0。
- Crash Reporting 默认插件从 PLCrashReporter 迁移到 KSCrash，CocoaPods 依赖更新为 `KSCrash/Recording` 和 `KSCrash/Filters` 2.5.0。
- OpenTelemetryApi 升级到 2.3.0，SPM 改为依赖 `opentelemetry-swift-core`。
- 默认开启 Slow Frames（View Hitches）追踪。
- RUM session、watchdog termination、app hangs、resource tracking 相关内部状态管理随上游重构。
- 公共 API surface、Xcode 工程、SmokeTests、IntegrationTests、BenchmarkTests 随上游 3.6.0 同步更新。

### Fixed

- 修复 Xcode 项目中 `TraceCoreContext.swift` 和 `TraceID.swift` 的重复引用警告。
- 修复 App Hangs backtrace 生成时的崩溃问题。
- 修复 Trace URLSession instrumentation 中 active span 获取和传播状态保存的问题。
- 修复 KSCrash user-info 同步、符号信息解析和 xcframework 校验相关问题。

### Flashcat Specific

- SDK 版本号更新为 `0.4.0`，所有 `Flashcat*.podspec` 使用 `0.4.0`。
- README 和 CHANGELOG 调整为 Flashcat 独立版本体系，并将完整上游变更移到 `CHANGELOG-UPSTREAM.md`。
- SPM products 和 CocoaPods pod 名称保持 `Flashcat*` 命名，Swift module import 仍使用 `Datadog*`。
- Flashcat 发行继续禁用 `DatadogLogs`、`DatadogSessionReplay`、`DatadogFlags`、`DatadogProfiling`，并新增 `disabled/DatadogProfiling.podspec`。

### Breaking Changes

- `DatadogSite` 更名为 `FlashcatSite`，默认 endpoint 使用 Flashcat Cloud。
- Crash Reporting 的默认实现切换到 KSCrash；如接入方自定义 crash plugin，需要关注 `CrashReporting.enable(with:)` 的初始化错误处理变化。

---

## [0.3.0] - 2026-01-26

**Based on Datadog iOS SDK 3.3.0**

### Added

- 初始 Fork 自 Datadog iOS SDK
- FlashcatSite 配置，支持中国区 endpoint
- Flashcat 品牌命名（FlashcatCore, FlashcatTrace, FlashcatRUM 等）
- GitHub Actions Release 工作流

### Changed

- 所有 podspec 重命名为 `Flashcat*.podspec` 格式
- SPM Package 名称改为 `Flashcat`
- 默认 Site 设为 `.cn`
- Initial fork from Datadog iOS SDK
- FlashcatSite configuration for China region endpoints
- Flashcat branding (FlashcatCore, FlashcatTrace, FlashcatRUM, etc.)
- GitHub Actions Release workflow

### Changed

- All podspecs renamed to `Flashcat*.podspec` format
- SPM Package name changed to `Flashcat`
- Default site set to `.cn`

### Disabled Modules

- DatadogLogs
- DatadogSessionReplay

---

## Version Mapping

| Flashcat Version | Datadog Version | Release Date |
| ---------------- | --------------- | ------------ |
| 0.5.0            | 3.6.0           | 2026-06-11   |
| 0.4.0            | 3.6.0           | 2026-02-02   |
| 0.3.0            | 3.3.0           | 2026-01-26   |

---

## Upstream Changelog

完整的 Datadog iOS SDK 变更历史请参见 [CHANGELOG-UPSTREAM.md](./CHANGELOG-UPSTREAM.md)。
For complete Datadog iOS SDK changelog, see [CHANGELOG-UPSTREAM.md](./CHANGELOG-UPSTREAM.md).

---

## Links

- [Flashcat SDK Repository](https://github.com/flashcatcloud/fc-sdk-ios)
- [Datadog iOS SDK (Upstream)](https://github.com/DataDog/dd-sdk-ios)
- [Migration Guide](./MIGRATION.md)
