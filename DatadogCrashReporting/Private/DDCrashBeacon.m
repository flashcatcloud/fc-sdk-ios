/*
* Unless explicitly stated otherwise all files in this repository are licensed under the Apache License Version 2.0.
* This product includes software developed at Datadog (https://www.datadoghq.com/).
* Copyright 2019-Present Datadog, Inc.
*/

#import <Foundation/Foundation.h>
#import "DDCrashBeacon.h"

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <poll.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

// FLASHCAT FORK - KSCrash's report-writing callback and the stack cursor it hands over.
#if __has_include(<KSCrash/KSCrashConfiguration.h>)
#import <KSCrash/KSCrashConfiguration.h>
#import <KSCrash/KSCrashMonitorContext.h>
#import <KSCrash/KSStackCursor.h>
#else
#import "KSCrashConfiguration.h"
#import "KSCrashMonitorContext.h"
#import "KSStackCursor.h"
#endif

// The fatal signals KSCrash 2.5 handles, minus SIGTERM: a SIGTERM is the system ending the process,
// not a crash, and KSCrash writes no report for it.
static const int kSignals[] = { SIGABRT, SIGBUS, SIGFPE, SIGILL, SIGPIPE, SIGSEGV, SIGSYS, SIGTRAP };
#define SIGNAL_COUNT ((int)(sizeof(kSignals) / sizeof(kSignals[0])))

static struct sigaction g_previous[SIGNAL_COUNT];
static bool g_installedOn[SIGNAL_COUNT];
static atomic_flag g_installed = ATOMIC_FLAG_INIT;

static int g_wakePipe[2] = { -1, -1 };
static int g_ackPipe[2] = { -1, -1 };

static atomic_bool g_armed = false;
static atomic_bool g_foreground = false;
static atomic_int g_timeoutMs = 1000;
static _Atomic int64_t g_launchTimeMs = 0;
// `g_launchTimeMs` as it was when the crash fired: the context keeps updating on other threads while
// the crashed thread waits, so the beacon and every result record take this copy.
static _Atomic int64_t g_crashLaunchTimeMs = 0;
static atomic_bool g_fired = false;
// Set once the first fatal signal is done waiting for its beacon.
static atomic_bool g_firstCrashSettled = false;

static char g_resultPath[1024];
static char g_crashId[DDCrashBeaconIdLength + 1];

static NSUncaughtExceptionHandler *g_previousExceptionHandler;
static char g_exceptionName[128];
static char g_exceptionReason[256];

typedef void (*TerminateHandler)(void);
static TerminateHandler g_previousTerminate;
/// libc++abi's `__cxa_current_exception_type`, looked up at install: this file is not C++.
static const void *(*g_currentExceptionType)(void);

static int64_t elapsedMs(uint64_t since)
{
    // Read on first use: a crash can get here without the beacon ever being installed (the handler
    // takeover calls `dd_crash_beacon_handle_crash`). Threads racing to fill it write the same values.
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) {
        mach_timebase_info(&tb);
    }
    return (int64_t)((mach_absolute_time() - since) * tb.numer / tb.denom / 1000000);
}

/// Async-signal-safe: open, write and close only.
static void recordResult(DDCrashBeaconResult result, int32_t durationMs)
{
    if (g_resultPath[0] == '\0') {
        return;
    }
    unsigned char record[DDCrashBeaconRecordSize] = { 0 };
    record[0] = (unsigned char)result;
    record[1] = (unsigned char)(durationMs & 0xff);
    record[2] = (unsigned char)((durationMs >> 8) & 0xff);
    record[3] = (unsigned char)((durationMs >> 16) & 0xff);
    record[4] = (unsigned char)((durationMs >> 24) & 0xff);
    memcpy(record + 5, g_crashId, DDCrashBeaconIdLength);
    const int64_t launchTimeMs = atomic_load(&g_crashLaunchTimeMs);
    for (int i = 0; i < 8; i++) {
        record[5 + DDCrashBeaconIdLength + i] = (unsigned char)(((uint64_t)launchTimeMs >> (8 * i)) & 0xff);
    }

    int fd = open(g_resultPath, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        return;
    }
    write(fd, record, sizeof(record));
    close(fd);
}

static void waitForBeacon(int sigNum)
{
    if (!atomic_load(&g_armed) || !atomic_load(&g_foreground)) {
        recordResult(DDCrashBeaconResultSkipped, 0);
        return;
    }

    unsigned char byte = (unsigned char)sigNum;
    if (write(g_wakePipe[1], &byte, 1) != 1) {
        recordResult(DDCrashBeaconResultFailed, 0);
        return;
    }

    const int32_t timeoutMs = atomic_load(&g_timeoutMs);
    const uint64_t start = mach_absolute_time();
    struct pollfd ack = { .fd = g_ackPipe[0], .events = POLLIN, .revents = 0 };
    for (;;) {
        int64_t remaining = timeoutMs - elapsedMs(start);
        int ready = remaining > 0 ? poll(&ack, 1, (int)remaining) : 0;
        if (ready < 0 && errno == EINTR) {
            continue;
        }
        if (ready == 0) {
            // The beacon thread did not answer in time: a slow network, or a lock this thread
            // holds (malloc, dyld). It cannot record anything itself, so record it here.
            recordResult(DDCrashBeaconResultTimeout, timeoutMs);
        }
        return;
    }
}

/// Holds a later fatal signal until the first one is done waiting for its beacon. Async-signal-safe.
///
/// Bounded by the beacon timeout plus the time to record a result, for the cases where the first one
/// cannot settle while this waits:
/// - a second crash on the thread of the first one runs on top of its wait, so it waits the full limit;
/// - when the beacon thread itself crashes, nothing answers the first one, which records a timeout.
static void waitForFirstCrash(void)
{
    const int32_t limitMs = atomic_load(&g_timeoutMs) + 100;
    const uint64_t start = mach_absolute_time();
    while (!atomic_load(&g_firstCrashSettled) && elapsedMs(start) < limitMs) {
        poll(NULL, 0, 5);
    }
}

void dd_crash_beacon_handle_crash(int sigNum)
{
    // Only the first fatal signal sends the beacon.
    if (!atomic_exchange(&g_fired, true)) {
        atomic_store(&g_crashLaunchTimeMs, atomic_load(&g_launchTimeMs));
        waitForBeacon(sigNum);
        atomic_store(&g_firstCrashSettled, true);
        return;
    }
    // Another one (a second thread, or the beacon thread crashing itself) would end the process
    // under the first one's wait, cutting the beacon and its result record short.
    waitForFirstCrash();
}

static void handleSignal(int sigNum, siginfo_t *info, void *userContext)
{
    (void)info;
    (void)userContext;
    int savedErrno = errno;

    dd_crash_beacon_handle_crash(sigNum);

    for (int i = 0; i < SIGNAL_COUNT; i++) {
        if (kSignals[i] == sigNum && g_installedOn[i]) {
            sigaction(sigNum, &g_previous[i], NULL);
            break;
        }
    }
    errno = savedErrno;
    raise(sigNum);
}

/// Called by KSCrash's own hook once the crash report is written, in ordinary code. Sends the beacon
/// here rather than on the SIGABRT that follows: until that signal, the other crash reporters of the
/// app handle the exception in turn, and one can end the process or change the signal handlers on
/// the way (e.g. reinstall its own, which then ends the process on a further signal). The signal
/// then finds the beacon settled.
static void handleUncaughtException(NSException *exception)
{
    // An exception object of another class than `NSException` reaches here only after the terminate
    // handler sent the beacon (see `dd_crash_beacon_is_objc_exception_type`): the beacon thread may
    // still read these then.
    if (!atomic_load(&g_fired)) {
        strlcpy(g_exceptionName, exception.name.UTF8String ?: "", sizeof(g_exceptionName));
        strlcpy(g_exceptionReason, exception.reason.UTF8String ?: "", sizeof(g_exceptionReason));
    }
    dd_crash_beacon_handle_crash(SIGABRT);
    if (g_previousExceptionHandler != NULL) {
        g_previousExceptionHandler(exception);
    }
}

/// Whether the exception terminating the process is an Objective-C one, from its `std::type_info`:
/// KSCrash's own check (the type name), which leaves those to the uncaught exception handler. Like
/// KSCrash, it takes an object of a subclass of `NSException` (whose class name the type name is)
/// for a C++ exception: its beacon then carries the signal only, as the report does. On
/// arm64, libc++ sets the top bit of the name pointer of a type that may have several `type_info`s;
/// `std::type_info::name()` clears it, as here.
bool dd_crash_beacon_is_objc_exception_type(const void *exceptionType)
{
    uintptr_t name = *(const uintptr_t *)((const char *)exceptionType + sizeof(void *)) & ~((uintptr_t)1 << 63);
    return name != 0 && strcmp((const char *)name, "NSException") == 0;
}

/// Called by KSCrash's terminate handler once the report of an uncaught C++ exception is written,
/// for the same reason as `handleUncaughtException`. Hands over to the previous terminate handler
/// with a tail call, so that no frame of this file is on the stack other crash reporters record.
static void handleTerminate(void)
{
    const void *exceptionType = g_currentExceptionType();
    if (exceptionType != NULL && !dd_crash_beacon_is_objc_exception_type(exceptionType)) {
        dd_crash_beacon_handle_crash(SIGABRT);
    }
    TerminateHandler next = g_previousTerminate;
    if (next == NULL) {
        abort();
    }
    __attribute__((musttail)) return next();
}

static bool isBeingTraced(void)
{
    struct kinfo_proc info;
    size_t size = sizeof(info);
    int mib[] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid() };
    if (sysctl(mib, sizeof(mib) / sizeof(*mib), &info, &size, NULL, 0) != 0) {
        return false;
    }
    return (info.kp_proc.p_flag & P_TRACED) != 0;
}

bool dd_crash_beacon_install(const char *resultPath, const char *crashId)
{
    if (isBeingTraced() || atomic_flag_test_and_set(&g_installed)) {
        return false;
    }

    strlcpy(g_resultPath, resultPath ?: "", sizeof(g_resultPath));
    strlcpy(g_crashId, crashId ?: "", sizeof(g_crashId));

    if (pipe(g_wakePipe) != 0 || pipe(g_ackPipe) != 0) {
        return false;
    }
    // Writers never block: the crashed thread must not wait on a full pipe.
    fcntl(g_wakePipe[1], F_SETFL, O_NONBLOCK);
    fcntl(g_ackPipe[1], F_SETFL, O_NONBLOCK);

    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_flags = SA_SIGINFO | SA_ONSTACK;
#if defined(__LP64__)
    action.sa_flags |= SA_64REGSET;
#endif
    sigemptyset(&action.sa_mask);
    action.sa_sigaction = &handleSignal;

    for (int i = 0; i < SIGNAL_COUNT; i++) {
        struct sigaction current;
        if (sigaction(kSignals[i], NULL, &current) != 0) {
            continue;
        }
        // Leave an ignored signal ignored (apps commonly ignore SIGPIPE).
        if (!(current.sa_flags & SA_SIGINFO) && current.sa_handler == SIG_IGN) {
            continue;
        }
        if (sigaction(kSignals[i], &action, &g_previous[i]) == 0) {
            g_installedOn[i] = true;
        }
    }

    g_previousExceptionHandler = NSGetUncaughtExceptionHandler();
    NSSetUncaughtExceptionHandler(&handleUncaughtException);

    TerminateHandler (*setTerminate)(TerminateHandler) = dlsym(RTLD_DEFAULT, "_ZSt13set_terminatePFvvE");
    g_currentExceptionType = dlsym(RTLD_DEFAULT, "__cxa_current_exception_type");
    if (setTerminate != NULL && g_currentExceptionType != NULL) {
        g_previousTerminate = setTerminate(&handleTerminate);
    }
    return true;
}

void dd_crash_beacon_set_armed(bool armed) { atomic_store(&g_armed, armed); }

void dd_crash_beacon_set_foreground(bool foreground) { atomic_store(&g_foreground, foreground); }

void dd_crash_beacon_set_timeout_ms(int32_t timeoutMs)
{
    if (timeoutMs < 500) {
        timeoutMs = 500;
    }
    if (timeoutMs > 2000) {
        timeoutMs = 2000;
    }
    atomic_store(&g_timeoutMs, timeoutMs);
}

int32_t dd_crash_beacon_timeout_ms(void) { return atomic_load(&g_timeoutMs); }

void dd_crash_beacon_set_launch_time_ms(int64_t launchTimeMs) { atomic_store(&g_launchTimeMs, launchTimeMs); }

int64_t dd_crash_beacon_launch_time_ms(void) { return atomic_load(&g_crashLaunchTimeMs); }

int dd_crash_beacon_wait_for_wake(void)
{
    unsigned char byte = 0;
    for (;;) {
        ssize_t n = read(g_wakePipe[0], &byte, 1);
        if (n == 1) {
            return byte;
        }
        if (n < 0 && errno == EINTR) {
            continue;
        }
        return -1;
    }
}

const char *dd_crash_beacon_exception_name(void) { return g_exceptionName; }

const char *dd_crash_beacon_exception_reason(void) { return g_exceptionReason; }

void dd_crash_beacon_finish(DDCrashBeaconResult result, int32_t durationMs)
{
    recordResult(result, durationMs);
    unsigned char byte = 1;
    write(g_ackPipe[1], &byte, 1);
}

// MARK: - Crashed thread stack

static atomic_bool g_recordsStack = false;
static atomic_flag g_stackTaken = ATOMIC_FLAG_INIT;
static atomic_bool g_stackReady = false;
static uintptr_t g_stack[DDCrashBeaconMaxStackFrames];
static int g_stackCount = 0;
static bool g_stackTruncated = false;
/// The id of the KSCrash monitor that caught the crash: a string constant of KSCrash.
static const char *g_stackMonitorId = NULL;

/// Runs on the thread that handles the crash, before KSCrash writes the report: async-signal-safe.
/// It reads the stack through a copy of KSCrash's cursor only, which reads memory safely; nothing
/// here allocates, locks or dereferences a pointer of its own.
static void willWriteReport(KSCrash_ExceptionHandlingPlan *const plan, const struct KSCrash_MonitorContext *context)
{
    if (!plan->isFatal || plan->crashedDuringExceptionHandling || context->stackCursor == NULL) {
        return;
    }
    if (!atomic_load(&g_recordsStack) || !atomic_load(&g_armed)) {
        return;
    }
    // Only the first fatal crash: its beacon is the one sent.
    if (atomic_flag_test_and_set(&g_stackTaken)) {
        return;
    }

    // The report writer walks its own copy of the same cursor, so it gets the same frames.
    KSStackCursor cursor = *(const KSStackCursor *)context->stackCursor;
    cursor.resetCursor(&cursor);
    int count = 0;
    while (count < DDCrashBeaconMaxStackFrames && cursor.advanceCursor(&cursor)) {
        g_stack[count++] = cursor.stackEntry.address;
    }
    g_stackCount = count;
    // A stack overflow is cut short by the cursor too.
    g_stackTruncated = context->isStackOverflow || (count == DDCrashBeaconMaxStackFrames && cursor.advanceCursor(&cursor));
    g_stackMonitorId = context->monitorId;
    atomic_store(&g_stackReady, true);
}

void dd_crash_beacon_set_records_stack(bool recordsStack) { atomic_store(&g_recordsStack, recordsStack); }

int dd_crash_beacon_crash_stack(uintptr_t *addresses, bool *isTruncated, bool *isCppException)
{
    *isTruncated = false;
    *isCppException = false;
    if (!atomic_load(&g_stackReady)) {
        return -1;
    }
    memcpy(addresses, g_stack, sizeof(uintptr_t) * (size_t)g_stackCount);
    *isTruncated = g_stackTruncated;
    // The monitor id the report's `cpp_exception` type comes from.
    *isCppException = g_stackMonitorId != NULL && strcmp(g_stackMonitorId, "CPPException") == 0;
    return g_stackCount;
}

void dd_crash_beacon_configure_crash_reporter(NSObject *configuration)
{
    ((KSCrashConfiguration *)configuration).willWriteReportCallback = &willWriteReport;
}
