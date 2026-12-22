/*
* Unless explicitly stated otherwise all files in this repository are licensed under the Apache License Version 2.0.
* This product includes software developed at Datadog (https://www.datadoghq.com/).
* Copyright 2019-Present Datadog, Inc.
*/

// FLASHCAT FORK - the crash beacon: a few hundred bytes sent while a foreground crash takes the
// process down, so the crash is counted even if the app is never opened again.
//
// The crashed thread runs only this file's signal handler, which uses async-signal-safe calls
// alone: it wakes the beacon thread through a pipe and waits for its answer with poll(), bounded
// by the timeout. Building and sending the beacon happens on that ordinary thread, prepared at
// startup. The handler is installed before KSCrash, so KSCrash records it as the previous handler
// and re-raises into it once the crash report is on disk and the other threads run again.
//
// An uncaught NSException or C++ exception ends in SIGABRT only after every crash reporter of the
// app has handled the exception. So its beacon goes earlier, from the uncaught exception handler
// and the C++ terminate handler, also installed before KSCrash's, which call them once the report
// is written.
//
// The beacon also carries the top of the crashed thread's stack. KSCrash calls back, on the crashed
// thread, before it writes the report: the callback copies KSCrash's own stack cursor and keeps the
// return addresses it walks in a buffer allocated at load time, so the beacon thread finds them
// when it wakes. Resolving them to images and symbols happens on that thread. When KSCrash has no
// stack for an uncaught C++ exception, the beacon thread takes the throw site the SDK's terminate
// handler recorded before KSCrash ran, as the crash report of the next launch does.

#ifndef DDCrashBeacon_h
#define DDCrashBeacon_h

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// What became of a beacon, as recorded for the next launch.
typedef enum {
    DDCrashBeaconResultNone = 0,
    DDCrashBeaconResultSent = 1,
    DDCrashBeaconResultTimeout = 2,
    DDCrashBeaconResultFailed = 3,
    DDCrashBeaconResultSkipped = 4,
} DDCrashBeaconResult;

enum {
    /// Length of a lowercase UUID string, the form crash ids take.
    DDCrashBeaconIdLength = 36,
    /// Size of a result record: result (1 byte), duration in ms (int32, little-endian), crash id,
    /// then the `launch_time` the beacon carries (int64 ms, little-endian).
    DDCrashBeaconRecordSize = 1 + 4 + 36 + 8,
    /// The most frames of the crashed thread kept at crash time, in a buffer of fixed size (the crashed thread
    /// cannot allocate, 2 KB). Not the limit of what the beacon carries, which is its body size: this many frames never
    /// fit in it, as the shortest line a frame gets (one in no known image) takes more than 32 bytes.
    DDCrashBeaconMaxStackFrames = 256,
};

/// Creates the pipes and installs the signal handler, the uncaught exception hook and the C++
/// terminate handler. Must run before KSCrash installs. Does nothing, and returns false, when a
/// debugger is attached (KSCrash masks its own signal handler then too) or when called a second
/// time.
///
/// - Parameters:
///   - resultPath: where this process records its result (copied).
///   - crashId: this process's crash id, `DDCrashBeaconIdLength` characters (copied).
bool dd_crash_beacon_install(const char *resultPath, const char *crashId);

/// Runs the beacon for a crash on the crashed thread, if it has not run yet; a later crash waits for
/// that beacon to end, at most the beacon timeout plus 100 ms. For a caller that may keep the signal
/// from reaching the handler `dd_crash_beacon_install` installed. Async-signal-safe.
void dd_crash_beacon_handle_crash(int sigNum);

/// Whether `exceptionType`, a `std::type_info`, is that of an Objective-C exception: the terminate handler leaves those
/// to the uncaught exception handler. Exposed for tests.
bool dd_crash_beacon_is_objc_exception_type(const void *exceptionType);

/// Whether a crash now sends a beacon. Off until the app is ready to send one.
void dd_crash_beacon_set_armed(bool armed);
/// Beacons are only sent for a crash in the foreground.
void dd_crash_beacon_set_foreground(bool foreground);
/// How long the crashed thread waits, clamped to 500...2000 ms.
void dd_crash_beacon_set_timeout_ms(int32_t timeoutMs);
int32_t dd_crash_beacon_timeout_ms(void);
/// The `launch_time` the beacon sends (server-corrected process start, ms since 1970). Kept here so
/// that every result record carries the same value, including the one the crashed thread writes
/// on a timeout, and the late report can hand it back to the intake.
void dd_crash_beacon_set_launch_time_ms(int64_t launchTimeMs);
/// The value set when the crash fired (0 before any crash): later updates do not change it.
int64_t dd_crash_beacon_launch_time_ms(void);

/// Blocks the beacon thread until a crash wakes it. Returns the signal number, or -1.
int dd_crash_beacon_wait_for_wake(void);
/// The name and reason of the uncaught NSException that caused the crash, or empty strings.
const char *dd_crash_beacon_exception_name(void);
const char *dd_crash_beacon_exception_reason(void);
/// Records the beacon's result and releases the crashed thread.
void dd_crash_beacon_finish(DDCrashBeaconResult result, int32_t durationMs);

/// Whether an armed beacon carries the stack of the crashed thread. Off until set.
void dd_crash_beacon_set_records_stack(bool recordsStack);
/// The return addresses of the crashed thread, from the top, as KSCrash walks them for the report:
/// copies at most `DDCrashBeaconMaxStackFrames` into `addresses` and returns how many (0 when KSCrash
/// found none), or -1 when no fatal crash was handed to KSCrash yet. `isTruncated` tells whether the
/// stack goes on past them, `isCppException` whether KSCrash reports the crash as an uncaught C++
/// exception.
int dd_crash_beacon_crash_stack(uintptr_t *addresses, bool *isTruncated, bool *isCppException);

#ifdef __OBJC__
@class NSObject;
/// Sets the callback that records the crashed thread's stack on `configuration`, a
/// `KSCrashConfiguration` (its callback type is not visible to Swift).
void dd_crash_beacon_configure_crash_reporter(NSObject *configuration);
#endif

#ifdef __cplusplus
}
#endif

#endif /* DDCrashBeacon_h */
