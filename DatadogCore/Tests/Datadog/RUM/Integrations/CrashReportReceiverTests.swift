/*
 * Unless explicitly stated otherwise all files in this repository are licensed under the Apache License Version 2.0.
 * This product includes software developed at Datadog (https://www.datadoghq.com/).
 * Copyright 2019-Present Datadog, Inc.
 */

import XCTest
import DatadogInternal
@testable import DatadogRUM
@testable import DatadogCrashReporting
@testable import TestUtilities

class CrashReportReceiverTests: XCTestCase {
    private let featureScope = FeatureScopeMock()

    func testReceiveCrashEvent() throws {
        // Given
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope)

        // When
        let message: FeatureMessage = .payload(
            Crash(
                report: DDCrashReport.mockAny(),
                context: CrashContext.mockWith(lastRUMViewEvent: nil)
            )
        )
        let result = receiver.receive(message: message, from: NOPDatadogCore())

        // Then
        XCTAssertTrue(result, "It must accept the message")
        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMErrorEvent.self).count, 1, "It should send error event")
    }

    // MARK: - FLASHCAT FORK - crash beacon

    func testGivenCrashContextWithCrashId_whenSending_itIsTheErrorId() throws {
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope)
        var context: CrashContext = .mockWith(lastRUMViewEvent: .mockRandomWith(crashCount: 0))
        context.crashId = "6f9619ff-8b86-d011-b42d-00c04fc964ff"
        context.crashBeaconResult = CrashBeaconResult(status: .timeout, duration: 1_000, launchTime: 1_762_300_000_123)

        XCTAssertTrue(receiver.receive(message: .payload(Crash(report: .mockWith(date: Date()), context: context)), from: NOPDatadogCore()))

        let error = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMErrorEvent.self).first)
        XCTAssertEqual(error.error.id, "6f9619ff-8b86-d011-b42d-00c04fc964ff", "The late report must carry the beacon's crash id")
        XCTAssertEqual(error.error.beacon?.status, "timeout")
        XCTAssertEqual(error.error.beacon?.duration, 1_000)
        XCTAssertEqual(error.error.beacon?.launchTime, 1_762_300_000_123, "The intake files the report under the beacon's launch")
    }

    func testGivenCrashContextWithoutCrashId_whenSending_itDrawsARandomErrorIdAndNoBeacon() throws {
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope)
        let context: CrashContext = .mockWith(lastRUMViewEvent: .mockRandomWith(crashCount: 0))

        XCTAssertTrue(receiver.receive(message: .payload(Crash(report: .mockWith(date: Date()), context: context)), from: NOPDatadogCore()))

        let error = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMErrorEvent.self).first)
        XCTAssertNotNil(error.error.id.flatMap { UUID(uuidString: $0) })
        XCTAssertNil(error.error.beacon)
    }

    // MARK: - FLASHCAT FORK - app state of the crash

    /// The error of a crash linked to a view, sent with or without that view, for an app in the given state.
    private func crashError(linkedToAViewSentAfter delay: TimeInterval, inForeground: Bool) throws -> RUMErrorEvent {
        let now: Date = .mockDecember15th2019At10AMUTC()
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope, dateProvider: RelativeDateProvider(using: now))
        let context: CrashContext = .mockWith(
            trackingConsent: .granted,
            lastRUMViewEvent: .mockRandomWith(viewIsActive: true, crashCount: 0),
            lastIsAppInForeground: inForeground
        )

        XCTAssertTrue(receiver.receive(message: .payload(Crash(report: .mockWith(date: now.addingTimeInterval(-delay)), context: context)), from: NOPDatadogCore()))
        return try XCTUnwrap(featureScope.eventsWritten(ofType: RUMErrorEvent.self).first)
    }

    func testGivenACrashInTheForeground_itsErrorIsInTheForeground() throws {
        let error = try crashError(linkedToAViewSentAfter: 60, inForeground: true)
        XCTAssertEqual(error.view.inForeground, true)
    }

    func testGivenACrashInTheBackgroundOnTheLastViewTheUserSaw_itsErrorIsInTheBackground() throws {
        let error = try crashError(linkedToAViewSentAfter: 60, inForeground: false)
        XCTAssertNotEqual(error.view.name, RUMOffViewEventsHandlingRule.Constants.backgroundViewName, "Linked to the last view, not a Background view")
        XCTAssertEqual(error.view.inForeground, false, "The view does not tell a background crash apart: the error must")
        let view = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMViewEvent.self).first)
        XCTAssertEqual(view.view.id, error.view.id)
    }

    func testGivenACrashSentWithoutItsView_itsErrorKeepsTheAppState() throws {
        let error = try crashError(linkedToAViewSentAfter: 5 * 60 * 60, inForeground: false)
        XCTAssertTrue(featureScope.eventsWritten(ofType: RUMViewEvent.self).isEmpty, "The last view is stale: only the error is sent")
        XCTAssertEqual(error.view.inForeground, false)
    }

    func testGivenACrashWhoseContextWasMadeOnALaterLaunch_itsErrorDoesNotSayWhetherItWasInTheForeground() throws {
        let now: Date = .mockDecember15th2019At10AMUTC()
        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: now),
            sessionSampler: .mockKeepAll()
        )
        var context: CrashContext = .mockWith(trackingConsent: .granted, lastRUMViewEvent: nil, lastRUMSessionState: nil, lastIsAppInForeground: true)
        context.isMadeOnLaterLaunch = true

        XCTAssertTrue(receiver.receive(message: .payload(Crash(report: .mockWith(date: now.secondsAgo(60)), context: context)), from: NOPDatadogCore()))

        let error = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMErrorEvent.self).first)
        XCTAssertNil(error.view.inForeground, "The later launch's app state is not the crash's")
    }

    func testGivenACrashInTheBackgroundWithoutSession_itsErrorIsInTheBackground() throws {
        let now: Date = .mockDecember15th2019At10AMUTC()
        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: now),
            sessionSampler: .mockKeepAll()
        )
        let context: CrashContext = .mockWith(trackingConsent: .granted, lastRUMViewEvent: nil, lastRUMSessionState: nil, lastIsAppInForeground: false)

        XCTAssertTrue(receiver.receive(message: .payload(Crash(report: .mockWith(date: now.secondsAgo(60)), context: context)), from: NOPDatadogCore()))

        let error = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMErrorEvent.self).first)
        XCTAssertEqual(error.view.name, RUMOffViewEventsHandlingRule.Constants.backgroundViewName)
        XCTAssertEqual(error.view.inForeground, false)
    }

    func testReceiveCrashAndViewEvent() throws {
        // Given
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope)
        let lastRUMViewEvent: RUMViewEvent = .mockRandomWith(viewIsActive: true)

        // When
        let message: FeatureMessage = .payload(
            Crash(
                report: DDCrashReport.mockWith(date: Date()),
                context: CrashContext.mockWith(
                    lastRUMViewEvent: lastRUMViewEvent
                )
            )
        )
        let result = receiver.receive(message: message, from: NOPDatadogCore())

        // Then
        XCTAssertTrue(result, "It must accept the message")
        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMErrorEvent.self).count, 1, "It should send error event")
        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMViewEvent.self).count, 1, "It should send view event")
    }

    // MARK: - Testing Conditional Uploads

    func testGivenCrashDuringRUMSessionWithActiveViewCollectedLessThan4HoursAgo_whenSending_itSendsBothRUMErrorAndRUMViewEvent() throws {
        let secondsIn4Hours: TimeInterval = 4 * 60 * 60

        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let crashDate: Date = currentDate.secondsAgo(.random(in: 0..<secondsIn4Hours))
        let activeRUMView: RUMViewEvent = .mockRandomWith(viewIsActive: true, crashCount: 0)

        let crashReport: DDCrashReport = .mockWith(date: crashDate)
        let crashContext: CrashContext = .mockWith(
            trackingConsent: .granted,
            lastRUMViewEvent: activeRUMView // means there was a RUM session and it was sampled
        )

        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: currentDate),
            sessionSampler: Bool.random() ? .mockKeepAll() : .mockRejectAll() // no matter sampling (as previous session was sampled)
        )

        // When
        XCTAssertTrue(
            receiver.receive(message: .payload(
                Crash(report: crashReport, context: crashContext)
            ), from: NOPDatadogCore())
        )

        // Then
        XCTAssertEqual(featureScope.eventsWritten.count, 2, "It must send both RUM error and RUM view")
        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMErrorEvent.self).count, 1)
        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMViewEvent.self).count, 1)
    }

    // MARK: - Reporting The Crash Processed

    /// Receives the crash and records how many events were written each time its completion is called.
    private func receive(_ crashReport: DDCrashReport, with crashContext: CrashContext, by receiver: CrashReportReceiver) -> (handled: Bool, eventsWrittenAtCompletion: [Int], processed: [CrashReportOutcome]) {
        var eventsWrittenAtCompletion: [Int] = []
        var processed: [CrashReportOutcome] = []
        let handled = receiver.receive(
            message: .payload(Crash(report: crashReport, context: crashContext, completion: {
                eventsWrittenAtCompletion.append(self.featureScope.eventsWritten.count)
                processed.append($0)
            })),
            from: NOPDatadogCore()
        )
        return (handled, eventsWrittenAtCompletion, processed)
    }

    func testWhenTheCrashEventsCannotBeWritten_itCompletesUnprocessed() {
        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope, dateProvider: RelativeDateProvider(using: currentDate))
        featureScope.writeOutcome = { _ in .failedTransiently }

        // When
        let result = receive(
            .mockWith(date: currentDate.secondsAgo(60)),
            with: .mockWith(trackingConsent: .granted, lastRUMViewEvent: .mockRandomWith(crashCount: 0)),
            by: receiver
        )

        // Then
        XCTAssertTrue(result.handled)
        XCTAssertEqual(result.processed, [.writeFailed], "A failed write must not let the crash report be deleted")
    }

    func testWhenTheCrashEventsAreWritten_itCompletesProcessed() {
        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope, dateProvider: RelativeDateProvider(using: currentDate))

        // When
        let result = receive(
            .mockWith(date: currentDate.secondsAgo(60)),
            with: .mockWith(trackingConsent: .granted, lastRUMViewEvent: .mockRandomWith(crashCount: 0)),
            by: receiver
        )

        // Then
        XCTAssertEqual(result.processed, [.processed])
    }

    func testWhenTheCrashIsWrittenWithItsView_itCompletesOnceBothEventsAreWritten() {
        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope, dateProvider: RelativeDateProvider(using: currentDate))

        // When
        let result = receive(
            .mockWith(date: currentDate.secondsAgo(60)),
            with: .mockWith(trackingConsent: .granted, lastRUMViewEvent: .mockRandomWith(crashCount: 0)),
            by: receiver
        )

        // Then
        XCTAssertTrue(result.handled)
        XCTAssertEqual(result.eventsWrittenAtCompletion, [2], "It must complete once, after the RUM error and the RUM view are written")
    }

    func testWhenTheErrorIsWrittenButNotItsView_itCompletesProcessed() {
        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope, dateProvider: RelativeDateProvider(using: currentDate))
        featureScope.writeOutcome = { $0 is RUMViewEvent ? .failedTransiently : .written }

        // When
        let result = receive(
            .mockWith(date: currentDate.secondsAgo(60)),
            with: .mockWith(trackingConsent: .granted, lastRUMViewEvent: .mockRandomWith(crashCount: 0)),
            by: receiver
        )

        // Then
        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMErrorEvent.self).count, 1)
        XCTAssertEqual(result.processed, [.processed], "Writing the crash again would report its error twice")
    }

    func testWhenTheErrorCanNeverBeWritten_itCompletesProcessedAndReportsIt() {
        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope, dateProvider: RelativeDateProvider(using: currentDate))
        featureScope.writeOutcome = { $0 is RUMErrorEvent ? .failedPermanently : .written }

        // When
        let result = receive(
            .mockWith(date: currentDate.secondsAgo(60)),
            with: .mockWith(trackingConsent: .granted, lastRUMViewEvent: .mockRandomWith(crashCount: 0)),
            by: receiver
        )

        // Then
        XCTAssertEqual(result.processed, [.processed], "Reading it again would fail again")
        XCTAssertEqual(featureScope.telemetryMock.messages.firstError()?.message, "[RUM] A crash cannot be written and is dropped")
    }

    func testWhenOnlyTheErrorIsWritten_itCompletesOnceItIsWritten() {
        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope, dateProvider: RelativeDateProvider(using: currentDate))

        // When
        let result = receive(
            .mockWith(date: currentDate.secondsAgo(5 * 60 * 60)), // the last view is stale: only the error is sent
            with: .mockWith(trackingConsent: .granted, lastRUMViewEvent: .mockRandomWith(crashCount: 0), lastIsAppInForeground: true),
            by: receiver
        )

        // Then
        XCTAssertTrue(result.handled)
        XCTAssertEqual(result.eventsWrittenAtCompletion, [1])
    }

    func testWhenTheCrashIsWrittenToANewSession_itCompletesOnceBothEventsAreWritten() {
        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: currentDate),
            sessionSampler: .mockKeepAll()
        )

        // When
        let result = receive(
            .mockWith(date: currentDate.secondsAgo(60)),
            with: .mockWith(trackingConsent: .granted, lastRUMViewEvent: nil, lastRUMSessionState: nil, lastIsAppInForeground: true),
            by: receiver
        )

        // Then
        XCTAssertTrue(result.handled)
        XCTAssertEqual(result.eventsWrittenAtCompletion, [2])
    }

    func testWhenTheCrashIsHandledWithoutWritingEvents_itCompletes() {
        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: currentDate)
        )
        let sampledOutSession: RUMSessionState = .mockWith(sessionUUID: .dd.nullUUID, isInitialSession: true, hasTrackedAnyView: false)

        // When
        let result = receive(
            .mockWith(date: currentDate.secondsAgo(60)),
            with: .mockWith(trackingConsent: .granted, lastRUMViewEvent: nil, lastRUMSessionState: sampledOutSession, lastIsAppInForeground: .mockRandom()),
            by: receiver
        )

        // Then
        XCTAssertTrue(result.handled)
        XCTAssertEqual(result.eventsWrittenAtCompletion, [0], "A crash in a sampled-out session is processed without events")
    }

    func testWhenTheCrashIsSampledOut_itCompletesProcessedWithoutEvents() {
        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: currentDate),
            sessionSampler: .mockRejectAll()
        )

        // When
        let result = receive(
            .mockWith(date: currentDate.secondsAgo(60)),
            with: .mockWith(trackingConsent: .granted, lastRUMViewEvent: nil, lastRUMSessionState: nil),
            by: receiver
        )

        // Then
        XCTAssertTrue(result.handled, "Declining a crash on purpose must not look like a missing receiver")
        XCTAssertEqual(result.eventsWrittenAtCompletion, [0])
        XCTAssertEqual(result.processed, [.processed], "A sampled-out crash is deleted")
    }

    // MARK: - Tracking Consent At Crash Time

    func testGivenCrashRecordedWithGrantedConsent_whenSending_itBypassesCurrentConsent() throws {
        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let crashReport: DDCrashReport = .mockWith(date: currentDate.secondsAgo(60))
        let crashContext: CrashContext = .mockWith(
            trackingConsent: .granted,
            lastRUMViewEvent: .mockRandomWith(viewIsActive: true, crashCount: 0)
        )
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope, dateProvider: RelativeDateProvider(using: currentDate))

        // When
        XCTAssertTrue(receiver.receive(message: .payload(Crash(report: crashReport, context: crashContext)), from: NOPDatadogCore()))

        // Then
        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMErrorEvent.self, withBypassConsent: true).count, 1)
        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMViewEvent.self, withBypassConsent: true).count, 1)
    }

    func testGivenCrashRecordedWithPendingConsent_whenSendingToLastView_itWritesUnderCurrentConsent() throws {
        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let crashReport: DDCrashReport = .mockWith(date: currentDate.secondsAgo(60))
        let crashContext: CrashContext = .mockWith(
            trackingConsent: .pending,
            lastRUMViewEvent: .mockRandomWith(viewIsActive: true, crashCount: 0)
        )
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope, dateProvider: RelativeDateProvider(using: currentDate))

        // When
        XCTAssertTrue(receiver.receive(message: .payload(Crash(report: crashReport, context: crashContext)), from: NOPDatadogCore()))

        // Then
        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMErrorEvent.self, withBypassConsent: false).count, 1)
        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMViewEvent.self, withBypassConsent: false).count, 1)
        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMErrorEvent.self, withBypassConsent: true).count + featureScope.eventsWritten(ofType: RUMViewEvent.self, withBypassConsent: true).count, 0, "A pending crash must not bypass the current consent")
    }

    func testGivenCrashRecordedWithPendingConsent_whenLastViewIsStale_itWritesErrorUnderCurrentConsent() throws {
        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let crashReport: DDCrashReport = .mockWith(date: currentDate.secondsAgo(5 * 60 * 60))
        let crashContext: CrashContext = .mockWith(
            trackingConsent: .pending,
            lastRUMViewEvent: .mockRandomWith(viewIsActive: true, crashCount: 0)
        )
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope, dateProvider: RelativeDateProvider(using: currentDate))

        // When
        XCTAssertTrue(receiver.receive(message: .payload(Crash(report: crashReport, context: crashContext)), from: NOPDatadogCore()))

        // Then
        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMErrorEvent.self, withBypassConsent: false).count, 1)
        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMErrorEvent.self, withBypassConsent: true).count + featureScope.eventsWritten(ofType: RUMViewEvent.self, withBypassConsent: true).count, 0, "A pending crash must not bypass the current consent")
    }

    func testGivenCrashRecordedWithPendingConsent_whenThereWasNoSession_itWritesUnderCurrentConsent() throws {
        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let crashReport: DDCrashReport = .mockWith(date: currentDate.secondsAgo(60))
        let crashContext: CrashContext = .mockWith(
            trackingConsent: .pending,
            lastRUMViewEvent: nil,
            lastRUMSessionState: nil,
            lastIsAppInForeground: true
        )
        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: currentDate),
            sessionSampler: .mockKeepAll()
        )

        // When
        XCTAssertTrue(receiver.receive(message: .payload(Crash(report: crashReport, context: crashContext)), from: NOPDatadogCore()))

        // Then
        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMErrorEvent.self, withBypassConsent: false).count, 1)
        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMErrorEvent.self, withBypassConsent: true).count + featureScope.eventsWritten(ofType: RUMViewEvent.self, withBypassConsent: true).count, 0, "A pending crash must not bypass the current consent")
    }

    func testGivenCrashDuringRUMSessionWithActiveViewCollectedLessThan4HoursAgoWithPreviousCrash_whenSending_itSendsNothing() throws {
        let secondsIn4Hours: TimeInterval = 4 * 60 * 60

        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let crashDate: Date = currentDate.secondsAgo(.random(in: 0..<secondsIn4Hours))
        let activeRUMView: RUMViewEvent = .mockRandomWith(viewIsActive: true, crashCount: 1)

        let crashReport: DDCrashReport = .mockWith(date: crashDate)
        let crashContext: CrashContext = .mockWith(
            trackingConsent: .granted,
            lastRUMViewEvent: activeRUMView // means there was a RUM session and it was sampled
        )

        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: currentDate),
            sessionSampler: Bool.random() ? .mockKeepAll() : .mockRejectAll() // no matter sampling (as previous session was sampled)
        )

        // When
        let result = receive(crashReport, with: crashContext, by: receiver)

        // Then
        XCTAssertTrue(result.handled)
        XCTAssertEqual(result.processed, [.processed], "A crash ignored for an earlier crash in the same view is deleted")
        XCTAssertEqual(featureScope.eventsWritten.count, 0, "It must send no message")
    }

    func testGivenCrashesFromSeveralProcesses_whenSendingThemInSequence_eachIsLinkedToItsOwnView() throws {
        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let firstView: RUMViewEvent = .mockRandomWith(viewIsActive: true, crashCount: 0)
        let secondView: RUMViewEvent = .mockRandomWith(viewIsActive: true, crashCount: 0)
        let crashes = [firstView, secondView].map { view in
            Crash(
                report: .mockWith(date: currentDate.secondsAgo(60)),
                context: .mockWith(trackingConsent: .granted, lastRUMViewEvent: view)
            )
        }

        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: currentDate)
        )

        // When
        for crash in crashes {
            XCTAssertTrue(receiver.receive(message: .payload(crash), from: NOPDatadogCore()))
        }

        // Then
        let errors = featureScope.eventsWritten(ofType: RUMErrorEvent.self)
        let views = featureScope.eventsWritten(ofType: RUMViewEvent.self)
        XCTAssertEqual(errors.map { $0.view.id }, [firstView.view.id, secondView.view.id])
        XCTAssertEqual(views.map { $0.view.id }, [firstView.view.id, secondView.view.id])
        XCTAssertEqual(views.map { $0.view.crash?.count }, [1, 1], "Each view should count only its own crash")
    }

    func testGivenCrashDuringRUMSessionWithActiveViewCollectedMoreThan4HoursAgo_whenSending_itSendsOnlyRUMError() throws {
        let secondsIn4Hours: TimeInterval = 4 * 60 * 60

        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        // Past 23 hours, the crash is reported late instead, see the late crash tests.
        let crashDate: Date = currentDate.secondsAgo(.random(in: secondsIn4Hours...FatalErrorBuilder.Constants.maxEventAge))
        let activeRUMView: RUMViewEvent = .mockRandomWith(viewIsActive: true, crashCount: 0)

        let crashReport: DDCrashReport = .mockWith(date: crashDate)
        let crashContext: CrashContext = .mockWith(
            trackingConsent: .granted,
            lastRUMViewEvent: activeRUMView // means there was a RUM session and it was sampled
        )

        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: currentDate),
            sessionSampler: Bool.random() ? .mockKeepAll() : .mockRejectAll() // no matter sampling (as previous session was sampled)
        )

        // When
        XCTAssertTrue(
            receiver.receive(message: .payload(
                Crash(report: crashReport, context: crashContext)
            ), from: NOPDatadogCore())
        )

        // Then
        XCTAssertEqual(featureScope.eventsWritten.count, 1, "It must send only RUM error")
        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMErrorEvent.self).count, 1)
    }

    func testGivenCrashDuringBackgroundRUMSessionWithNoActiveView_whenSending_itSendsBothRUMErrorAndRUMViewEvent() throws {
        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let crashDate: Date = currentDate.secondsAgo(.random(in: 10..<1_000))
        let activeRUMSessionState: RUMSessionState = .mockRandom()

        let crashReport: DDCrashReport = .mockWith(date: crashDate)
        let crashContext: CrashContext = .mockWith(
            trackingConsent: .granted,
            lastRUMViewEvent: nil, // means there was no active view in this RUM session
            lastRUMSessionState: activeRUMSessionState, // means there was RUM session (sampled)
            lastIsAppInForeground: false // app in background
        )

        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: currentDate),
            sessionSampler: Bool.random() ? .mockKeepAll() : .mockRejectAll() // no matter sampling (as previous session was sampled)
        )

        // When
        XCTAssertTrue(
            receiver.receive(message: .payload(
                Crash(report: crashReport, context: crashContext)
            ), from: NOPDatadogCore())
        )

        // Then
        XCTAssertEqual(featureScope.eventsWritten.count, 2, "It must send both RUM error and RUM view")
        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMErrorEvent.self).count, 1)
        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMViewEvent.self).count, 1)
    }

    func testGivenCrashDuringApplicationLaunch_whenSending_itSendsBothRUMErrorAndRUMViewEvent() throws {
        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let crashDate: Date = currentDate.secondsAgo(.random(in: 10..<1_000))
        let activeRUMSessionState = Bool.random() ?
            nil : RUMSessionState.mockWith(isInitialSession: true, hasTrackedAnyView: false)

        let crashReport: DDCrashReport = .mockWith(date: crashDate)
        let crashContext: CrashContext = .mockWith(
            trackingConsent: .granted,
            lastRUMViewEvent: nil, // means there was no active view
            lastRUMSessionState: activeRUMSessionState, // there was no RUM session OR it was just started w/o yet tracking first view
            lastIsAppInForeground: .mockRandom() // no matter if crashed in foreground or in background
        )

        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: currentDate)
        )

        // When
        XCTAssertTrue(
            receiver.receive(message: .payload(
                Crash(report: crashReport, context: crashContext)
            ), from: NOPDatadogCore())
        )

        // Then
        XCTAssertEqual(featureScope.eventsWritten.count, 2, "It must send both RUM error and RUM view")
        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMErrorEvent.self).count, 1)
        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMViewEvent.self).count, 1)
    }

    func testGivenCrashDuringAppLaunchAndNoSampling_whenSending_itIsDropped() throws {
        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let crashDate: Date = currentDate.secondsAgo(.random(in: 10..<1_000))

        let crashReport: DDCrashReport = .mockWith(date: crashDate)
        let crashContext: CrashContext = .mockWith(
            trackingConsent: .granted,
            lastRUMViewEvent: nil, // means there was no RUM session
            lastRUMSessionState: nil, // means there was no RUM session
            lastIsAppInForeground: .mockRandom() // no matter if crashed in foreground or in background
        )

        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: currentDate),
            sessionSampler: .mockRejectAll() // no sampling (no session should be sent)
        )

        // When
        let result = receive(crashReport, with: crashContext, by: receiver)

        // Then
        XCTAssertTrue(result.handled)
        XCTAssertEqual(result.processed, [.processed], "A sampled-out crash is deleted")
        XCTAssertEqual(featureScope.eventsWritten.count, 0, "Crash must not be send as it is rejected by sampler")
    }

    func testGivenCrashDuringAppLaunchInBackground_whenSending_itIsSentInBackgroundViewOfNewSession() throws {
        // Given
        let crashDate: Date = .mockDecember15th2019At10AMUTC()
        let crashReport: DDCrashReport = .mockWith(date: crashDate)
        let dateCorrectionOffset: TimeInterval = .mockRandom()
        let crashContext: CrashContext = .mockWith(
            serverTimeOffset: dateCorrectionOffset,
            trackingConsent: .granted,
            lastRUMViewEvent: nil, // means there was no RUM session (it crashed during app launch)
            lastRUMSessionState: nil, // means there was no RUM session (it crashed during app launch)
            lastIsAppInForeground: false // app was in background
        )

        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: crashDate)
        )

        // When
        XCTAssertTrue(
            receiver.receive(message: .payload(
                Crash(report: crashReport, context: crashContext)
            ), from: NOPDatadogCore())
        )

        // Then (whether or not Background Events Tracking is enabled)
        let view = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMViewEvent.self).first, "A crash in background must be sent")
        let error = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMErrorEvent.self).first)
        XCTAssertEqual(view.view.name, RUMOffViewEventsHandlingRule.Constants.backgroundViewName)
        XCTAssertEqual(view.view.url, RUMOffViewEventsHandlingRule.Constants.backgroundViewURL)
        XCTAssertEqual(view.view.crash?.count, 1)
        XCTAssertEqual(error.view.id, view.view.id)
        XCTAssertEqual(error.session.id, view.session.id)
    }

    func testGivenCrashDuringSampledRUMSession_whenSending_itIsDropped() throws {
        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let crashDate: Date = currentDate.secondsAgo(.random(in: 10..<1_000))
        let activeRUMSessionState: RUMSessionState = .mockWith(
            sessionUUID: .dd.nullUUID, // there was RUM session but it was not sampled
            isInitialSession: .mockRandom(),
            hasTrackedAnyView: false // as it was not sampled, it couldn't track any view
        )

        let crashReport: DDCrashReport = .mockWith(date: crashDate)
        let crashContext: CrashContext = .mockWith(
            trackingConsent: .granted,
            lastRUMViewEvent: nil, // means there was no active view
            lastRUMSessionState: activeRUMSessionState,
            lastIsAppInForeground: .mockRandom() // no matter if crashed in foreground or in background
        )

        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: currentDate),
            sessionSampler: .mockRandom() // no matter current session sampling
        )

        // When
        XCTAssertTrue(
            receiver.receive(message: .payload(
                Crash(report: crashReport, context: crashContext)
            ), from: NOPDatadogCore())
        )

        // Then
        XCTAssertEqual(featureScope.eventsWritten.count, 0, "Crash must not be send as it the session was rejected by sampler")
    }

    // MARK: - FLASHCAT FORK - stable ids, and crashes reported later than the intake accepts their date

    private let crashId = "6f9619ff-8b86-d011-b42d-00c04fc964ff"
    private let lateCrashDate: Date = .mockDecember15th2019At10AMUTC()
    private var lateReportDate: Date { lateCrashDate.addingTimeInterval(FatalErrorBuilder.Constants.maxEventAge + 60) }

    private func derived(_ kind: CrashReportReceiver.DerivedIDKind, of identity: String? = nil) -> String {
        CrashReportReceiver.derivedID(identity: identity ?? crashId, kind: kind).toRUMDataFormat
    }

    /// The events written for a crash, processed by a receiver of its own.
    private func eventsForCrash(
        reportedAt now: Date,
        crashId: String?,
        incidentIdentifier: String? = nil,
        lastView: RUMViewEvent? = nil,
        sessionState: RUMSessionState? = nil,
        isAppInForeground: Bool = .mockRandom(),
        serverTimeOffset: TimeInterval = 0
    ) throws -> (view: RUMViewEvent, error: RUMErrorEvent) {
        let featureScope = FeatureScopeMock()
        var context: CrashContext = .mockWith(
            serverTimeOffset: serverTimeOffset,
            trackingConsent: .granted,
            lastRUMViewEvent: lastView,
            lastRUMSessionState: sessionState,
            lastIsAppInForeground: isAppInForeground
        )
        context.crashId = crashId
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope, dateProvider: RelativeDateProvider(using: now))

        let report: DDCrashReport = .mockWith(date: lateCrashDate, meta: .mockWith(incidentIdentifier: incidentIdentifier))
        XCTAssertTrue(receiver.receive(message: .payload(Crash(report: report, context: context)), from: NOPDatadogCore()))

        XCTAssertEqual(featureScope.eventsWritten.count, 2)
        return (
            try XCTUnwrap(featureScope.eventsWritten(ofType: RUMViewEvent.self).first),
            try XCTUnwrap(featureScope.eventsWritten(ofType: RUMErrorEvent.self).first)
        )
    }

    private func assertStandsAlone(_ view: RUMViewEvent, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(view.session.isActive, false, file: file, line: line)
        XCTAssertEqual(view.view.isActive, false, file: file, line: line)
        XCTAssertEqual(view.dd.documentVersion, 1, file: file, line: line)
        XCTAssertEqual(view.view.action.count, 0, file: file, line: line)
        XCTAssertEqual(view.view.resource.count, 0, file: file, line: line)
        XCTAssertEqual(view.view.crash?.count, 1, file: file, line: line)
        XCTAssertEqual(view.view.error.count, 1, file: file, line: line)
        XCTAssertEqual(view.view.timeSpent, 0, "its time was spent in the session the crash happened in", file: file, line: line)
    }

    func testDerivedIDsAreStable_andDifferPerKindAndCrash() {
        XCTAssertEqual(derived(.session), derived(.session))
        XCTAssertEqual(derived(.view), derived(.view))
        XCTAssertNotEqual(derived(.session), derived(.view))
        XCTAssertNotEqual(derived(.session), derived(.session, of: "7f9619ff-8b86-d011-b42d-00c04fc964ff"))
        XCTAssertNotEqual(derived(.session), crashId)
        let session = derived(.session)
        XCTAssertNotNil(UUID(uuidString: session))
        XCTAssertEqual(Array(session)[14], "5", "a name-based UUID")
    }

    func testALateCrashWithAView_isReportedNow_inAClosedSessionOfItsOwn() throws {
        let lastView: RUMViewEvent = .mockRandomWith(viewIsActive: true, crashCount: 0)

        let (view, error) = try eventsForCrash(reportedAt: lateReportDate, crashId: crashId, lastView: lastView, serverTimeOffset: 5)

        let reportedAt = lateReportDate.addingTimeInterval(5).timeIntervalSince1970.dd.toInt64Milliseconds
        XCTAssertEqual(error.date, reportedAt, "the intake refuses the crash date")
        XCTAssertEqual(view.date, reportedAt - 1)
        XCTAssertEqual(error.crash?.crashedAtMs, lateCrashDate.timeIntervalSince1970.dd.toInt64Milliseconds, "the device time of the crash")
        XCTAssertEqual(error.error.id, crashId)

        XCTAssertEqual(view.session.id, derived(.session))
        XCTAssertEqual(view.view.id, derived(.view))
        XCTAssertEqual(error.session.id, derived(.session))
        XCTAssertEqual(error.view.id, derived(.view))
        assertStandsAlone(view)

        XCTAssertEqual(view.view.name, lastView.view.name)
        XCTAssertEqual(view.view.url, lastView.view.url)
        XCTAssertEqual(view.dd.configuration?.sessionSampleRate, lastView.dd.configuration?.sessionSampleRate, "age does not change the sampling")
        XCTAssertEqual(view.session.sampledForError, lastView.session.sampledForError)
    }

    func testALateCrashCarriesWhenItHappened_inTheIntakeFormat() throws {
        let (_, error) = try eventsForCrash(reportedAt: lateReportDate, crashId: crashId, lastView: .mockRandomWith(viewIsActive: true, crashCount: 0))

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(error)) as? [String: Any])
        let crash = try XCTUnwrap(json["crash"] as? [String: Any])
        XCTAssertEqual(crash["crashed_at_ms"] as? Int64, lateCrashDate.timeIntervalSince1970.dd.toInt64Milliseconds)
    }

    func testALateCrashOfASessionKeptOnError_keepsItsSampling() throws {
        let lastView = edited(RUMViewEvent.mockRandomWith(viewIsActive: true, crashCount: 0)) {
            var session = $0["session"] as! [String: Any]
            session["sampled_for_error"] = true
            $0["session"] = session
        }

        let (view, error) = try eventsForCrash(reportedAt: lateReportDate, crashId: crashId, lastView: lastView)

        XCTAssertEqual(view.session.sampledForError, true)
        XCTAssertEqual(error.dd.configuration?.sessionSampleRate, lastView.dd.configuration?.sessionSampleRate)
    }

    func testALateCrashWithASessionButNoView_isReportedNow_inASessionOfItsOwn() throws {
        let sessionState: RUMSessionState = .mockWith(sessionUUID: .mockRandom(), isInitialSession: false, hasTrackedAnyView: true)

        let (view, error) = try eventsForCrash(reportedAt: lateReportDate, crashId: crashId, sessionState: sessionState, isAppInForeground: false)

        XCTAssertEqual(error.date, lateReportDate.timeIntervalSince1970.dd.toInt64Milliseconds)
        XCTAssertNotNil(error.crash)
        XCTAssertEqual(view.session.id, derived(.session))
        XCTAssertEqual(view.view.id, derived(.view))
        XCTAssertEqual(error.session.id, derived(.session))
        XCTAssertEqual(view.view.name, RUMOffViewEventsHandlingRule.Constants.backgroundViewName)
        assertStandsAlone(view)
    }

    func testALateCrashWithNoSession_isReportedNow_inASessionOfItsOwn() throws {
        let (view, error) = try eventsForCrash(reportedAt: lateReportDate, crashId: crashId)

        XCTAssertEqual(error.date, lateReportDate.timeIntervalSince1970.dd.toInt64Milliseconds)
        XCTAssertNotNil(error.crash)
        XCTAssertEqual(view.session.id, derived(.session))
        XCTAssertEqual(view.view.id, derived(.view))
        assertStandsAlone(view)
    }

    func testACrashWithNoSession_isAClosedSessionOfItsOwn_withStableIDs() throws {
        let reportedAt = lateCrashDate.addingTimeInterval(60)

        let first = try eventsForCrash(reportedAt: reportedAt, crashId: crashId)
        let second = try eventsForCrash(reportedAt: reportedAt, crashId: crashId)

        XCTAssertEqual(first.view.session.id, derived(.session))
        XCTAssertEqual(first.view.view.id, derived(.view))
        XCTAssertEqual(second.view.session.id, first.view.session.id, "a crash processed again reports the same session")
        XCTAssertEqual(second.view.view.id, first.view.view.id)
        XCTAssertEqual(second.error.session.id, first.error.session.id)
        assertStandsAlone(first.view)
        XCTAssertEqual(first.error.date, lateCrashDate.timeIntervalSince1970.dd.toInt64Milliseconds)
        XCTAssertNil(first.error.crash)
    }

    func testACrashWithASessionButNoView_keepsItsSession_inAViewWithAStableID() throws {
        let sessionState: RUMSessionState = .mockWith(sessionUUID: .mockRandom(), isInitialSession: false, hasTrackedAnyView: true)

        let first = try eventsForCrash(reportedAt: lateCrashDate.addingTimeInterval(60), crashId: crashId, sessionState: sessionState, isAppInForeground: false)
        let second = try eventsForCrash(reportedAt: lateCrashDate.addingTimeInterval(60), crashId: crashId, sessionState: sessionState, isAppInForeground: false)

        XCTAssertEqual(first.view.session.id, sessionState.sessionUUID.uuidString.lowercased())
        XCTAssertEqual(first.view.view.id, derived(.view))
        XCTAssertEqual(second.view.view.id, first.view.view.id)
        XCTAssertEqual(first.view.session.isActive, true, "unchanged")
        XCTAssertNil(first.error.crash)
    }

    func testALateCrashProcessedAgain_isReportedInTheSameSessionAndView() throws {
        let lastView: RUMViewEvent = .mockRandomWith(viewIsActive: true, crashCount: 0)

        let first = try eventsForCrash(reportedAt: lateReportDate, crashId: crashId, lastView: lastView)
        let second = try eventsForCrash(reportedAt: lateReportDate.addingTimeInterval(3_600), crashId: crashId, lastView: lastView)

        XCTAssertEqual(second.view.session.id, first.view.session.id)
        XCTAssertEqual(second.view.view.id, first.view.view.id)
        XCTAssertEqual(second.error.error.id, first.error.error.id)
    }

    func testACrashWithoutCrashId_isIdentifiedByItsReport() throws {
        // A crash that came before its context was saved has no crash id: its report's own identifier stands in.
        let incident = "0E9D6A3C-5B1F-4C2D-9A7E-3F8B2C1D4E5A"

        let first = try eventsForCrash(reportedAt: lateCrashDate.addingTimeInterval(60), crashId: nil, incidentIdentifier: incident)
        let second = try eventsForCrash(reportedAt: lateCrashDate.addingTimeInterval(60), crashId: nil, incidentIdentifier: incident)

        XCTAssertEqual(first.error.error.id, incident.lowercased())
        XCTAssertEqual(first.view.session.id, derived(.session, of: incident))
        XCTAssertEqual(first.view.view.id, derived(.view, of: incident))
        XCTAssertEqual(second.error.error.id, first.error.error.id, "a report processed again reports the same error")
        XCTAssertEqual(second.view.session.id, first.view.session.id)
        XCTAssertEqual(second.view.view.id, first.view.view.id)
    }

    func testACrashWithoutCrashId_whoseReportIdentifierIsNotAUUID_getsTheSameErrorIdEveryTime() throws {
        let incident = "not-a-uuid-incident"

        let first = try eventsForCrash(reportedAt: lateReportDate, crashId: nil, incidentIdentifier: incident)
        let second = try eventsForCrash(reportedAt: lateReportDate, crashId: nil, incidentIdentifier: incident)

        XCTAssertEqual(first.error.error.id, derived(.error, of: incident))
        XCTAssertEqual(second.error.error.id, first.error.error.id, "a report processed again reports the same error")
        XCTAssertEqual(first.view.session.id, derived(.session, of: incident))
    }

    func testACrashWithoutCrashId_withAnEmptyReportIdentifier_isNotIdentifiedByIt() throws {
        let first = try eventsForCrash(reportedAt: lateReportDate, crashId: nil, incidentIdentifier: "")
        let second = try eventsForCrash(reportedAt: lateReportDate, crashId: nil, incidentIdentifier: "")

        XCTAssertNotEqual(first.view.session.id, second.view.session.id, "an empty identifier must not put every such crash in one session")
        XCTAssertNotEqual(first.view.session.id, derived(.session, of: ""))
    }

    func testACrashBetweenFourAnd23HoursOld_isReportedAsBefore_asAnErrorOfItsSession() throws {
        let featureScope = FeatureScopeMock()
        let lastView: RUMViewEvent = .mockRandomWith(viewIsActive: true, crashCount: 0)
        var context: CrashContext = .mockWith(trackingConsent: .granted, lastRUMViewEvent: lastView, lastIsAppInForeground: true)
        context.crashId = crashId
        let now = lateCrashDate.addingTimeInterval(FatalErrorBuilder.Constants.maxEventAge - 60)
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope, dateProvider: RelativeDateProvider(using: now))

        let report: DDCrashReport = .mockWith(date: lateCrashDate)
        XCTAssertTrue(receiver.receive(message: .payload(Crash(report: report, context: context)), from: NOPDatadogCore()))

        XCTAssertTrue(featureScope.eventsWritten(ofType: RUMViewEvent.self).isEmpty, "The view is stale: only the error is sent")
        let error = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMErrorEvent.self).first)
        XCTAssertEqual(error.date, lateCrashDate.timeIntervalSince1970.dd.toInt64Milliseconds, "Dated when it happened")
        XCTAssertNil(error.crash, "Not reported late")
        XCTAssertEqual(error.session.id, lastView.session.id, "In the session it happened in")
        XCTAssertEqual(error.view.id, lastView.view.id)
        XCTAssertEqual(error.error.id, crashId)
    }

    func testCrashesWithoutCrashId_ofDifferentReports_getDifferentIDs() throws {
        let first = try eventsForCrash(reportedAt: lateReportDate, crashId: nil, incidentIdentifier: "0E9D6A3C-5B1F-4C2D-9A7E-3F8B2C1D4E5A")
        let second = try eventsForCrash(reportedAt: lateReportDate, crashId: nil, incidentIdentifier: "1F0E7B4D-6C2A-4D3E-8B9F-4A9C3D2E5F6B")

        XCTAssertNotEqual(first.error.error.id, second.error.error.id)
        XCTAssertNotEqual(first.view.session.id, second.view.session.id)
        XCTAssertNotEqual(first.view.view.id, second.view.view.id)
    }

    func testACrashWithACrashId_isIdentifiedByItsCrashId_notItsReport() throws {
        let (view, error) = try eventsForCrash(reportedAt: lateReportDate, crashId: crashId, incidentIdentifier: "0E9D6A3C-5B1F-4C2D-9A7E-3F8B2C1D4E5A")

        XCTAssertEqual(error.error.id, crashId)
        XCTAssertEqual(view.session.id, derived(.session))
        XCTAssertEqual(view.view.id, derived(.view))
    }

    func testALateCrashWithNoIdentifierAtAll_isReportedInARandomSessionOfItsOwn() throws {
        let lastView: RUMViewEvent = .mockRandomWith(viewIsActive: true, crashCount: 0)

        let first = try eventsForCrash(reportedAt: lateReportDate, crashId: nil, incidentIdentifier: nil, lastView: lastView)
        let second = try eventsForCrash(reportedAt: lateReportDate, crashId: nil, incidentIdentifier: nil, lastView: lastView)

        XCTAssertNotNil(UUID(uuidString: first.view.session.id))
        XCTAssertNotEqual(first.view.session.id, lastView.session.id)
        XCTAssertNotEqual(first.view.view.id, lastView.view.id)
        XCTAssertNotEqual(first.view.session.id, second.view.session.id, "nothing to derive it from")
        assertStandsAlone(first.view)
    }

    func testControl_aCrashWithAViewNotLate_isReportedAsBefore() throws {
        let lastView: RUMViewEvent = .mockRandomWith(viewIsActive: true, crashCount: 0)

        let (view, error) = try eventsForCrash(reportedAt: lateCrashDate.addingTimeInterval(60), crashId: crashId, lastView: lastView)

        XCTAssertEqual(error.date, lateCrashDate.timeIntervalSince1970.dd.toInt64Milliseconds)
        XCTAssertNil(error.crash)
        XCTAssertEqual(view.session.id, lastView.session.id)
        XCTAssertEqual(view.view.id, lastView.view.id)
        XCTAssertEqual(view.dd.documentVersion, lastView.dd.documentVersion + 1)
        XCTAssertEqual(view.view.action.count, lastView.view.action.count)
        XCTAssertEqual(view.view.error.count, lastView.view.error.count + 1)
        XCTAssertEqual(view.view.timeSpent, lastView.view.timeSpent)
    }

    // MARK: - Crashes With No Active View

    func testGivenCrashInForegroundAfterTheLastViewStopped_whenSending_itIsLinkedToThatView() throws {
        // Given (an untracked screen was presented on top of the last tracked view)
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let sessionUUID: UUID = .mockRandom()
        let lastView: RUMViewEvent = .mockRandomWith(sessionID: sessionUUID, viewIsActive: false, crashCount: 0)
        let crashContext: CrashContext = .mockWith(
            trackingConsent: .granted,
            lastRUMViewEvent: lastView,
            lastRUMSessionState: .mockWith(sessionUUID: sessionUUID, isInitialSession: .mockRandom(), hasTrackedAnyView: true),
            lastIsAppInForeground: true
        )
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope, dateProvider: RelativeDateProvider(using: currentDate))

        // When
        XCTAssertTrue(
            receiver.receive(message: .payload(
                Crash(report: .mockWith(date: currentDate.secondsAgo(10)), context: crashContext)
            ), from: NOPDatadogCore())
        )

        // Then
        let view = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMViewEvent.self).first)
        let error = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMErrorEvent.self).first)
        XCTAssertEqual(view.view.id, lastView.view.id, "The crash must be linked to the last view the user saw")
        XCTAssertEqual(view.view.crash?.count, 1)
        XCTAssertEqual(view.dd.documentVersion, lastView.dd.documentVersion + 1)
        XCTAssertEqual(error.view.id, lastView.view.id)
        XCTAssertEqual(error.session.id, lastView.session.id)
    }

    func testGivenCrashInBackgroundAfterTheLastViewStopped_whenSending_itIsSentInBackgroundViewOfThatSession() throws {
        // Given (the view stopped because the app went to background)
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let sessionUUID: UUID = .mockRandom()
        let lastView: RUMViewEvent = .mockRandomWith(sessionID: sessionUUID, viewIsActive: false, crashCount: 0)
        let crashContext: CrashContext = .mockWith(
            trackingConsent: .granted,
            lastRUMViewEvent: lastView,
            lastRUMSessionState: .mockWith(sessionUUID: sessionUUID, isInitialSession: .mockRandom(), hasTrackedAnyView: true),
            lastIsAppInForeground: false
        )
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope, dateProvider: RelativeDateProvider(using: currentDate))

        // When
        XCTAssertTrue(
            receiver.receive(message: .payload(
                Crash(report: .mockWith(date: currentDate.secondsAgo(10)), context: crashContext)
            ), from: NOPDatadogCore())
        )

        // Then
        let view = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMViewEvent.self).first)
        let error = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMErrorEvent.self).first)
        XCTAssertEqual(view.view.name, RUMOffViewEventsHandlingRule.Constants.backgroundViewName)
        XCTAssertNotEqual(view.view.id, lastView.view.id, "The user had left the last view")
        XCTAssertEqual(view.session.id, RUMUUID(rawValue: sessionUUID).toRUMDataFormat, "It must stay in the session the crash happened in")
        XCTAssertEqual(error.view.id, view.view.id)
    }

    func testGivenCrashInBackgroundOfSessionWithNoActiveView_whenSending_itIsSentInBackgroundViewWhateverTheBETOption() throws {
        // Given
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let sessionUUID: UUID = .mockRandom()
        let crashContext: CrashContext = .mockWith(
            trackingConsent: .granted,
            lastRUMViewEvent: nil,
            lastRUMSessionState: .mockWith(sessionUUID: sessionUUID, isInitialSession: .mockRandom(), hasTrackedAnyView: .mockRandom()),
            lastIsAppInForeground: false
        )
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope, dateProvider: RelativeDateProvider(using: currentDate))

        // When
        XCTAssertTrue(
            receiver.receive(message: .payload(
                Crash(report: .mockWith(date: currentDate.secondsAgo(10)), context: crashContext)
            ), from: NOPDatadogCore())
        )

        // Then
        let view = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMViewEvent.self).first, "A crash in background must be sent")
        XCTAssertEqual(view.view.name, RUMOffViewEventsHandlingRule.Constants.backgroundViewName)
        XCTAssertEqual(view.session.id, RUMUUID(rawValue: sessionUUID).toRUMDataFormat)
        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMErrorEvent.self).count, 1)
    }

    func testControl_givenCrashInForegroundAfterTheSessionWasStopped_whenSending_itIsDropped() throws {
        // Given (`stopSession()` clears the last view, and no new session started yet)
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let crashContext: CrashContext = .mockWith(
            trackingConsent: .granted,
            lastRUMViewEvent: nil,
            lastRUMSessionState: .mockWith(sessionUUID: .mockRandom(), isInitialSession: .mockRandom(), hasTrackedAnyView: true),
            lastIsAppInForeground: true
        )
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope, dateProvider: RelativeDateProvider(using: currentDate))

        // When
        XCTAssertTrue(
            receiver.receive(message: .payload(
                Crash(report: .mockWith(date: currentDate.secondsAgo(10)), context: crashContext)
            ), from: NOPDatadogCore())
        )

        // Then
        XCTAssertEqual(featureScope.eventsWritten.count, 0)
    }

    // MARK: - Testing Uploaded Data - Crashes During RUM Session With Active View

    func testGivenCrashDuringRUMSessionWithActiveView_whenSendingRUMViewEvent_itIsLinkedToPreviousRUMSessionAndIncludesErrorInformation() throws {
        let lastRUMViewEvent: RUMViewEvent = .mockRandomWith(viewIsActive: true, crashCount: 0)

        // Given
        let crashDate: Date = .mockDecember15th2019At10AMUTC()
        let dateCorrectionOffset: TimeInterval = .mockRandom()
        let crashReport: DDCrashReport = .mockWith(date: crashDate)
        let crashContext: CrashContext = .mockWith(
            serverTimeOffset: dateCorrectionOffset,
            trackingConsent: .granted,
            lastRUMViewEvent: lastRUMViewEvent // means there was a RUM session and it was sampled
        )

        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: crashDate),
            sessionSampler: Bool.random() ? .mockKeepAll() : .mockRejectAll() // no matter sampling (as previous session was sampled)
        )

        // When
        XCTAssertTrue(
            receiver.receive(message: .payload(
                Crash(report: crashReport, context: crashContext)
            ), from: NOPDatadogCore())
        )

        // Then
        let sendRUMViewEvent = featureScope.eventsWritten(ofType: RUMViewEvent.self)[0]

        XCTAssertTrue(
            sendRUMViewEvent.application.id == lastRUMViewEvent.application.id
            && sendRUMViewEvent.session.id == lastRUMViewEvent.session.id
            && sendRUMViewEvent.view.id == lastRUMViewEvent.view.id,
            "The `RUMViewEvent` sent must be linked to the same RUM Session as the last `RUMViewEvent`."
        )
        DDAssertJSONEqual(sendRUMViewEvent.connectivity, lastRUMViewEvent.connectivity)
        DDAssertJSONEqual(sendRUMViewEvent.usr, crashContext.userInfo.flatMap { RUMUser(nonEmpty: $0) })
        XCTAssertEqual(
            sendRUMViewEvent.view.crash?.count, 1, "The `RUMViewEvent` must include incremented crash count."
        )
        XCTAssertEqual(
            sendRUMViewEvent.dd.documentVersion,
            lastRUMViewEvent.dd.documentVersion + 1,
            "The `RUMViewEvent` sent must contain incremented document version."
        )
        XCTAssertTrue(
            sendRUMViewEvent.view.isActive == false, "The `RUMViewEvent` must be marked as inactive."
        )

        XCTAssertEqual(sendRUMViewEvent.service, lastRUMViewEvent.service)
        XCTAssertEqual(sendRUMViewEvent.version, lastRUMViewEvent.version)
        XCTAssertEqual(sendRUMViewEvent.buildVersion, lastRUMViewEvent.buildVersion)
        XCTAssertEqual(sendRUMViewEvent.view.name, lastRUMViewEvent.view.name)
        XCTAssertEqual(sendRUMViewEvent.view.url, lastRUMViewEvent.view.url)
        XCTAssertEqual(sendRUMViewEvent.view.error.count, lastRUMViewEvent.view.error.count + 1)
        XCTAssertEqual(sendRUMViewEvent.view.resource.count, lastRUMViewEvent.view.resource.count)
        XCTAssertEqual(sendRUMViewEvent.view.action.count, lastRUMViewEvent.view.action.count)
        XCTAssertEqual(
            sendRUMViewEvent.date,
            crashDate.addingTimeInterval(dateCorrectionOffset).timeIntervalSince1970.dd.toInt64Milliseconds - 1,
            "The `RUMViewEvent` sent must include crash date corrected by current correction offset and shifted back by 1ms."
        )
        XCTAssertEqual(sendRUMViewEvent.dd.session?.plan, .plan1, "All RUM events should use RUM Lite plan")
        DDAssertReflectionEqual(sendRUMViewEvent.device, lastRUMViewEvent.device)
        DDAssertReflectionEqual(sendRUMViewEvent.os, lastRUMViewEvent.os)
    }

    func testGivenCrashDuringRUMSessionWithActiveView_whenSendingRUMErrorEvent_itIsLinkedToPreviousRUMSessionAndIncludesCrashInformation() throws {
        let lastRUMViewEvent: RUMViewEvent = .mockRandomWith(viewIsActive: true, crashCount: 0)

        // Given
        let crashDate: Date = .mockDecember15th2019At10AMUTC()
        let crashReport: DDCrashReport = .mockWith(
            date: crashDate,
            type: "SIG_CODE (SIG_NAME)",
            message: "Signal details",
            stack: """
            0: stack-trace line 0
            1: stack-trace line 1
            2: stack-trace line 2
            """,
            threads: [
                .init(name: "Thread 0", stack: "thread 0 stack", crashed: true, state: nil),
                .init(name: "Thread 1", stack: "thread 1 stack", crashed: false, state: nil),
                .init(name: "Thread 2", stack: "thread 2 stack", crashed: false, state: nil),
            ],
            binaryImages: [
                .init(libraryName: "library1", uuid: "uuid1", architecture: "arch", isSystemLibrary: true, loadAddress: "0xLoad1", maxAddress: "0xMax1"),
                .init(libraryName: "library2", uuid: "uuid2", architecture: "arch", isSystemLibrary: true, loadAddress: "0xLoad2", maxAddress: "0xMax2"),
                .init(libraryName: "library3", uuid: "uuid3", architecture: "arch", isSystemLibrary: false, loadAddress: "0xLoad3", maxAddress: "0xMax3"),
            ],
            meta: .init(
                incidentIdentifier: "incident-identifier",
                process: "process [1]",
                parentProcess: "parent-process [0]",
                path: "process/path",
                codeType: "arch",
                exceptionType: "EXCEPTION_TYPE",
                exceptionCodes: "EXCEPTION_CODES"
            )
        )

        let dateCorrectionOffset: TimeInterval = .mockRandom(min: 1, max: 5)
        let crashContext: CrashContext = .mockWith(
            serverTimeOffset: dateCorrectionOffset,
            trackingConsent: .granted,
            lastRUMViewEvent: lastRUMViewEvent // means there was a RUM session and it was sampled
        )

        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(
                using: crashDate.addingTimeInterval(
                    .mockRandom(min: 10, max: 2 * FatalErrorBuilder.Constants.viewEventAvailabilityThreshold) // simulate restarting app from 10s to 8h later
                )
            ),
            sessionSampler: Bool.random() ? .mockKeepAll() : .mockRejectAll() // no matter sampling (as previous session was sampled)
        )

        // When
        XCTAssertTrue(
            receiver.receive(message: .payload(
                Crash(report: crashReport, context: crashContext)
            ), from: NOPDatadogCore())
        )

        // Then
        let sendRUMErrorEvent = featureScope.eventsWritten(ofType: RUMErrorEvent.self)[0]

        XCTAssertTrue(
            sendRUMErrorEvent.application.id == lastRUMViewEvent.application.id
            && sendRUMErrorEvent.session.id == lastRUMViewEvent.session.id
            && sendRUMErrorEvent.view.id == lastRUMViewEvent.view.id,
            "The `RUMErrorEvent` sent must be linked to the same RUM Session as the last `RUMViewEvent`."
        )

        XCTAssertEqual(sendRUMErrorEvent.view.name, lastRUMViewEvent.view.name, "It must include view attributes")
        XCTAssertEqual(sendRUMErrorEvent.view.referrer, lastRUMViewEvent.view.referrer, "It must include view attributes")
        XCTAssertEqual(sendRUMErrorEvent.view.url, lastRUMViewEvent.view.url, "It must include view attributes")

        XCTAssertNotNil(sendRUMErrorEvent.context, "It must contain context details")
        XCTAssertNotNil(lastRUMViewEvent.context, "It must contain context details")

        DDAssertJSONEqual(
            AnyEncodable(sendRUMErrorEvent.context?.contextInfo),
            AnyEncodable(lastRUMViewEvent.context?.contextInfo),
            "The `RUMErrorEvent` sent must be include the context of the last `RUMViewEvent`."
        )

        XCTAssertTrue(
            sendRUMErrorEvent.error.isCrash == true, "The `RUMErrorEvent` sent must be marked as crash."
        )
        XCTAssertEqual(
            sendRUMErrorEvent.date,
            crashDate.addingTimeInterval(dateCorrectionOffset).timeIntervalSince1970.dd.toInt64Milliseconds,
            "The `RUMErrorEvent` sent must include crash date corrected by current correction offset."
        )
        XCTAssertEqual(
            sendRUMErrorEvent.error.type,
            "SIG_CODE (SIG_NAME)"
        )
        XCTAssertEqual(
            sendRUMErrorEvent.error.message,
            "Signal details"
        )
        XCTAssertEqual(
            sendRUMErrorEvent.error.stack,
            """
            0: stack-trace line 0
            1: stack-trace line 1
            2: stack-trace line 2
            """
        )
        XCTAssertEqual(sendRUMErrorEvent.dd.session?.plan, .plan1, "All RUM events should use RUM Lite plan")
        DDAssertJSONEqual(sendRUMErrorEvent.error.threads, crashReport.threads)
        DDAssertJSONEqual(sendRUMErrorEvent.error.binaryImages, crashReport.binaryImages)
        DDAssertJSONEqual(sendRUMErrorEvent.error.meta, crashReport.meta)
        DDAssertJSONEqual(sendRUMErrorEvent.error.wasTruncated, crashReport.wasTruncated)
    }

    func testGivenCrashDuringRUMSessionWithActiveViewAndOverriddenSourceType_whenSendingRUMViewEvent_itSendsOverrideSourceType() throws {
        featureScope.contextMock = .mockWith(nativeSourceOverride: "ios+il2cpp")
        let lastRUMViewEvent: RUMViewEvent = .mockRandomWith(viewIsActive: true, crashCount: 0)

        // Given
        let crashDate: Date = .mockDecember15th2019At10AMUTC()
        let dateCorrectionOffset: TimeInterval = .mockRandom()
        let crashReport: DDCrashReport = .mockWith(date: crashDate)
        let crashContext: CrashContext = .mockWith(
            serverTimeOffset: dateCorrectionOffset,
            trackingConsent: .granted,
            lastRUMViewEvent: lastRUMViewEvent // means there was a RUM session and it was sampled
        )

        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: crashDate),
            sessionSampler: Bool.random() ? .mockKeepAll() : .mockRejectAll() // no matter sampling (as previous session was sampled)
        )

        // When
        XCTAssertTrue(
            receiver.receive(message: .payload(
                Crash(report: crashReport, context: crashContext)
            ), from: NOPDatadogCore())
        )

        // Then
        let sendRUMErrorEvent = featureScope.eventsWritten(ofType: RUMErrorEvent.self)[0]
        XCTAssertEqual(sendRUMErrorEvent.error.sourceType, .iosIl2cpp, "Must send overridden sourceType")
    }

    func testGivenCrashDuringRUMSessionWithActiveViewAndEventMapper_whenSendingRUMViewEvent_itSendsMappedEvents() throws {
        // Given
        let lastRUMViewEvent: RUMViewEvent = .mockRandomWith(viewIsActive: true, crashCount: 0)
        let crashDate: Date = .mockDecember15th2019At10AMUTC()
        let dateCorrectionOffset: TimeInterval = .mockRandom()
        let crashReport: DDCrashReport = .mockWith(date: crashDate)
        let crashContext: CrashContext = .mockWith(
            serverTimeOffset: dateCorrectionOffset,
            trackingConsent: .granted,
            lastRUMViewEvent: lastRUMViewEvent // means there was a RUM session and it was sampled
        )

        let modifiedViewName = String.mockRandom()
        let errorFingerprint = String.mockRandom()
        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: crashDate),
            sessionSampler: Bool.random() ? .mockKeepAll() : .mockRejectAll(), // no matter sampling (as previous session was sampled)
            eventsMapper: .mockWith(
                viewEventMapper: { event in
                    var event = event
                    event.view.name = modifiedViewName
                    return event
                },
                errorEventMapper: { event in
                    var event = event
                    event.error.fingerprint = errorFingerprint
                    return event
                }
            )
        )

        // When
        XCTAssertTrue(
            receiver.receive(message: .payload(
                Crash(report: crashReport, context: crashContext)
            ), from: NOPDatadogCore())
        )

        // Then
        let sendRUMViewEvent = featureScope.eventsWritten(ofType: RUMViewEvent.self).last
        XCTAssertEqual(sendRUMViewEvent?.view.name, modifiedViewName, "Must send event mapper modified view event")

        let sendRUMErrorEvent = featureScope.eventsWritten(ofType: RUMErrorEvent.self)[0]
        XCTAssertEqual(sendRUMErrorEvent.error.fingerprint, errorFingerprint, "Must send event mapper modified error event")
    }

    func testGivenCrashDuringRUMSessionWithActiveView_whenErrorMapperReturnsNull_itSendOriginalError() throws {
        let lastRUMViewEvent: RUMViewEvent = .mockRandomWith(viewIsActive: true, crashCount: 0)

        // Given
        let crashDate: Date = .mockDecember15th2019At10AMUTC()
        let crashReport: DDCrashReport = .mockWith(
            date: crashDate,
            type: "SIG_CODE (SIG_NAME)",
            message: "Signal details",
            stack: """
            0: stack-trace line 0
            1: stack-trace line 1
            2: stack-trace line 2
            """,
            threads: [
                .init(name: "Thread 0", stack: "thread 0 stack", crashed: true, state: nil),
                .init(name: "Thread 1", stack: "thread 1 stack", crashed: false, state: nil),
                .init(name: "Thread 2", stack: "thread 2 stack", crashed: false, state: nil),
            ],
            binaryImages: [
                .init(libraryName: "library1", uuid: "uuid1", architecture: "arch", isSystemLibrary: true, loadAddress: "0xLoad1", maxAddress: "0xMax1"),
                .init(libraryName: "library2", uuid: "uuid2", architecture: "arch", isSystemLibrary: true, loadAddress: "0xLoad2", maxAddress: "0xMax2"),
                .init(libraryName: "library3", uuid: "uuid3", architecture: "arch", isSystemLibrary: false, loadAddress: "0xLoad3", maxAddress: "0xMax3"),
            ],
            meta: .init(
                incidentIdentifier: "incident-identifier",
                process: "process [1]",
                parentProcess: "parent-process [0]",
                path: "process/path",
                codeType: "arch",
                exceptionType: "EXCEPTION_TYPE",
                exceptionCodes: "EXCEPTION_CODES"
            )
        )

        let dateCorrectionOffset: TimeInterval = .mockRandom(min: 1, max: 5)
        let crashContext: CrashContext = .mockWith(
            serverTimeOffset: dateCorrectionOffset,
            trackingConsent: .granted,
            lastRUMViewEvent: lastRUMViewEvent // means there was a RUM session and it was sampled
        )

        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(
                using: crashDate.addingTimeInterval(
                    .mockRandom(min: 10, max: 2 * FatalErrorBuilder.Constants.viewEventAvailabilityThreshold) // simulate restarting app from 10s to 8h later
                )
            ),
            sessionSampler: Bool.random() ? .mockKeepAll() : .mockRejectAll(), // no matter sampling (as previous session was sampled)
            eventsMapper: .mockWith(
                errorEventMapper: { _ in
                    return nil
                }
            )
        )

        // When
        XCTAssertTrue(
            receiver.receive(message: .payload(
                Crash(report: crashReport, context: crashContext)
            ), from: NOPDatadogCore())
        )

        // Then
        let sendRUMErrorEvent = featureScope.eventsWritten(ofType: RUMErrorEvent.self)[0]

        XCTAssertTrue(
            sendRUMErrorEvent.application.id == lastRUMViewEvent.application.id
            && sendRUMErrorEvent.session.id == lastRUMViewEvent.session.id
            && sendRUMErrorEvent.view.id == lastRUMViewEvent.view.id,
            "The `RUMErrorEvent` sent must be linked to the same RUM Session as the last `RUMViewEvent`."
        )

        XCTAssertEqual(sendRUMErrorEvent.view.name, lastRUMViewEvent.view.name, "It must include view attributes")
        XCTAssertEqual(sendRUMErrorEvent.view.referrer, lastRUMViewEvent.view.referrer, "It must include view attributes")
        XCTAssertEqual(sendRUMErrorEvent.view.url, lastRUMViewEvent.view.url, "It must include view attributes")

        XCTAssertNotNil(sendRUMErrorEvent.context, "It must contain context details")
        XCTAssertNotNil(lastRUMViewEvent.context, "It must contain context details")

        DDAssertJSONEqual(
            AnyEncodable(sendRUMErrorEvent.context?.contextInfo),
            AnyEncodable(lastRUMViewEvent.context?.contextInfo),
            "The `RUMErrorEvent` sent must be include the context of the last `RUMViewEvent`."
        )

        XCTAssertTrue(
            sendRUMErrorEvent.error.isCrash == true, "The `RUMErrorEvent` sent must be marked as crash."
        )
        XCTAssertEqual(
            sendRUMErrorEvent.date,
            crashDate.addingTimeInterval(dateCorrectionOffset).timeIntervalSince1970.dd.toInt64Milliseconds,
            "The `RUMErrorEvent` sent must include crash date corrected by current correction offset."
        )
        XCTAssertEqual(
            sendRUMErrorEvent.error.type,
            "SIG_CODE (SIG_NAME)"
        )
        XCTAssertEqual(
            sendRUMErrorEvent.error.message,
            "Signal details"
        )
        XCTAssertEqual(
            sendRUMErrorEvent.error.stack,
            """
            0: stack-trace line 0
            1: stack-trace line 1
            2: stack-trace line 2
            """
        )
        XCTAssertEqual(sendRUMErrorEvent.dd.session?.plan, .plan1, "All RUM events should use RUM Lite plan")
        DDAssertJSONEqual(sendRUMErrorEvent.error.threads, crashReport.threads)
        DDAssertJSONEqual(sendRUMErrorEvent.error.binaryImages, crashReport.binaryImages)
        DDAssertJSONEqual(sendRUMErrorEvent.error.meta, crashReport.meta)
        DDAssertJSONEqual(sendRUMErrorEvent.error.wasTruncated, crashReport.wasTruncated)
    }

    func testGivenCrashDuringRUMSessionWithActiveViewAndLastRUMAttributesAvailable_itSendsEventsWithOverridingAttributes() throws {
        let lastRUMViewEvent: RUMViewEvent = .mockRandomWith(viewIsActive: true, crashCount: 0)
        let lastRUMAttributes: RUMEventAttributes = .mockRandom()

        // Given
        let crashDate: Date = .mockDecember15th2019At10AMUTC()
        let crashReport: DDCrashReport = .mockWith(date: crashDate)
        let crashContext: CrashContext = .mockWith(
            trackingConsent: .granted,
            lastRUMViewEvent: lastRUMViewEvent,
            lastRUMAttributes: lastRUMAttributes
        )

        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: crashDate),
            sessionSampler: Bool.random() ? .mockKeepAll() : .mockRejectAll() // no matter sampling (as previous session was sampled)
        )

        // When
        XCTAssertTrue(
            receiver.receive(message: .payload(
                Crash(report: crashReport, context: crashContext)
            ), from: NOPDatadogCore())
        )

        // Then
        let sentRUMViewAttributes = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMViewEvent.self)[0].context?.contextInfo)
        let sentRUMErrorAttributes = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMErrorEvent.self)[0].context?.contextInfo)
        DDAssertJSONEqual(sentRUMViewAttributes, lastRUMAttributes)
        DDAssertJSONEqual(sentRUMErrorAttributes, lastRUMAttributes)
    }

    // MARK: - FLASHCAT FORK - user and account of the moment of the crash

    private func sendCrashLinkedToView(
        _ lastRUMViewEvent: RUMViewEvent,
        userInfo: UserInfo?,
        accountInfo: AccountInfo?
    ) throws -> (view: RUMViewEvent, error: RUMErrorEvent) {
        let crashDate: Date = .mockDecember15th2019At10AMUTC()
        let crashContext: CrashContext = .mockWith(
            trackingConsent: .granted,
            userInfo: userInfo,
            accountInfo: accountInfo,
            lastRUMViewEvent: lastRUMViewEvent
        )
        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: crashDate)
        )
        XCTAssertTrue(
            receiver.receive(message: .payload(
                Crash(report: .mockWith(date: crashDate), context: crashContext)
            ), from: NOPDatadogCore())
        )
        return (
            try XCTUnwrap(featureScope.eventsWritten(ofType: RUMViewEvent.self).first),
            try XCTUnwrap(featureScope.eventsWritten(ofType: RUMErrorEvent.self).first)
        )
    }

    func testGivenUserSetAfterTheLastViewUpdate_whenSendingTheCrash_itCarriesTheUserOfTheCrashContext() throws {
        var lastRUMViewEvent: RUMViewEvent = .mockRandomWith(viewIsActive: true, crashCount: 0)
        lastRUMViewEvent.usr = nil
        lastRUMViewEvent.account = nil
        let userInfo = UserInfo(id: "user-id", name: "user-name", email: nil, extraInfo: [:])
        let accountInfo = AccountInfo(id: "account-id", name: "account-name")

        let sent = try sendCrashLinkedToView(lastRUMViewEvent, userInfo: userInfo, accountInfo: accountInfo)

        XCTAssertEqual(sent.error.usr?.id, "user-id")
        XCTAssertEqual(sent.error.usr?.name, "user-name")
        XCTAssertEqual(sent.view.usr?.id, "user-id")
        XCTAssertEqual(sent.error.account?.id, "account-id")
        XCTAssertEqual(sent.view.account?.id, "account-id")
    }

    func testGivenUserClearedAfterTheLastViewUpdate_whenSendingTheCrash_itCarriesNoUser() throws {
        var lastRUMViewEvent: RUMViewEvent = .mockRandomWith(viewIsActive: true, crashCount: 0)
        lastRUMViewEvent.usr = RUMUser(userInfo: UserInfo(id: "old-user", name: nil, email: nil, extraInfo: [:]))
        lastRUMViewEvent.account = RUMAccount(accountInfo: AccountInfo(id: "old-account"))

        let sent = try sendCrashLinkedToView(lastRUMViewEvent, userInfo: .mockEmpty(), accountInfo: nil)

        XCTAssertNil(sent.error.usr)
        XCTAssertNil(sent.view.usr)
        XCTAssertNil(sent.error.account)
        XCTAssertNil(sent.view.account)
    }

    func testControl_givenCrashContextWithoutUserInfo_whenSendingTheCrash_itKeepsTheUserOfTheView() throws {
        var lastRUMViewEvent: RUMViewEvent = .mockRandomWith(viewIsActive: true, crashCount: 0)
        lastRUMViewEvent.usr = RUMUser(userInfo: UserInfo(id: "view-user", name: nil, email: nil, extraInfo: [:]))
        lastRUMViewEvent.account = RUMAccount(accountInfo: AccountInfo(id: "view-account"))

        let sent = try sendCrashLinkedToView(lastRUMViewEvent, userInfo: nil, accountInfo: nil)

        XCTAssertEqual(sent.error.usr?.id, "view-user")
        XCTAssertEqual(sent.view.usr?.id, "view-user")
        XCTAssertEqual(sent.error.account?.id, "view-account")
    }

    // MARK: - Testing Uploaded Data - Crashes During RUM Session With No Active View

    // MARK: - FLASHCAT FORK - the rate that decided the crashed session

    /// Sends a crash that arrives with no session of its own — nothing to rebuild from and no
    /// stored session state — so the receiver has to draw one for it, and hands back what was
    /// written.
    private func eventsForCrashWithNoSessionOfItsOwn(
        initialisedAt initialSampleRate: SampleRate,
        console remoteRates: RemoteSamplingRates?,
        sessionOnError: Bool = false,
        beforeSampling: BeforeSamplingCallback? = nil
    ) -> FeatureScopeMock {
        let featureScope = FeatureScopeMock()
        let crashDate: Date = .mockDecember15th2019At10AMUTC()
        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: crashDate),
            sessionSampler: Sampler(samplingRate: initialSampleRate),
            remoteSamplingRates: { remoteRates },
            sessionOnError: sessionOnError,
            beforeSampling: beforeSampling,
            uuidGenerator: DefaultRUMUUIDGenerator()
        )

        _ = receiver.receive(
            message: .payload(Crash(
                report: .mockWith(date: crashDate),
                context: .mockWith(
                    trackingConsent: .granted,
                    lastRUMViewEvent: nil,
                    lastRUMSessionState: nil, // no session ever existed — the receiver draws one
                    lastIsAppInForeground: true
                )
            )),
            from: NOPDatadogCore()
        )
        return featureScope
    }

    func testACrashWithNoSessionOfItsOwnIsDrawnAtTheRateTheConsoleSet() throws {
        // The one path that draws a session of its own, and so the one place the kill switch could
        // fail to hold: an operator setting the rate to zero must stop these too, however high the
        // value the application was built with.
        let dropped = eventsForCrashWithNoSessionOfItsOwn(
            initialisedAt: 100,
            console: RemoteSamplingRates(sessionSampleRate: 0, version: 7)
        )

        XCTAssertTrue(dropped.eventsWritten(ofType: RUMViewEvent.self).isEmpty, "the console said collect nothing")
        XCTAssertTrue(dropped.eventsWritten(ofType: RUMErrorEvent.self).isEmpty)
    }

    func testACrashWithNoSessionOfItsOwnReportsTheRateThatDrewIt() throws {
        // The negative control for the test above, and the reporting side of the same change: with
        // the console keeping everything, the view it writes must name the console's rate and the
        // version it came from — not the value the application was initialised with, which is the
        // one number we know did not decide this.
        let kept = eventsForCrashWithNoSessionOfItsOwn(
            initialisedAt: 1,
            console: RemoteSamplingRates(sessionSampleRate: 100, version: 7)
        )

        let view = try XCTUnwrap(kept.eventsWritten(ofType: RUMViewEvent.self).first)
        XCTAssertEqual(view.dd.configuration?.sessionSampleRate, 100)
        XCTAssertEqual(view.dd.configuration?.rcVersion, 7)
    }

    func testWithNoRemoteConfigurationACrashStillReportsTheValueTheAppWasBuiltWith() throws {
        // Nothing about this path changes for an application that never opted in.
        let kept = eventsForCrashWithNoSessionOfItsOwn(initialisedAt: 100, console: nil)

        let view = try XCTUnwrap(kept.eventsWritten(ofType: RUMViewEvent.self).first)
        XCTAssertEqual(view.dd.configuration?.sessionSampleRate, 100)
        XCTAssertNil(view.dd.configuration?.rcVersion)
    }

    // MARK: - FLASHCAT FORK - a crash with no session of its own, under session on error

    func testACrashWithNoSessionOfItsOwn_drawnByTheRate_isReportedInAnOrdinarySession() throws {
        let kept = eventsForCrashWithNoSessionOfItsOwn(initialisedAt: 100, console: nil, sessionOnError: true)

        let view = try XCTUnwrap(kept.eventsWritten(ofType: RUMViewEvent.self).first)
        XCTAssertEqual(kept.eventsWritten(ofType: RUMErrorEvent.self).count, 1)
        XCTAssertEqual(view.dd.configuration?.sessionSampleRate, 100)
        XCTAssertNil(view.session.sampledForError, "The rate drew it: it stands for 100 / rate sessions")
    }

    func testACrashWithNoSessionOfItsOwn_missedByTheRate_isKeptOnError_whenTheAppEnabledSessionOnError() throws {
        let kept = eventsForCrashWithNoSessionOfItsOwn(initialisedAt: 0, console: nil, sessionOnError: true)

        let view = try XCTUnwrap(kept.eventsWritten(ofType: RUMViewEvent.self).first, "A new session missed by the rate is kept on error")
        XCTAssertEqual(kept.eventsWritten(ofType: RUMErrorEvent.self).count, 1)
        XCTAssertEqual(view.dd.configuration?.sessionSampleRate, 0, "It stands for itself")
        XCTAssertEqual(view.session.sampledForError, true)
        XCTAssertEqual(view.view.crash?.count, 1)
    }

    func testACrashWithNoSessionOfItsOwn_missedByTheRate_isKeptOnError_whenTheConsoleEnabledSessionOnError() throws {
        let kept = eventsForCrashWithNoSessionOfItsOwn(
            initialisedAt: 100,
            console: RemoteSamplingRates(sessionSampleRate: 0, version: 7, sessionOnError: true),
            sessionOnError: false
        )

        let view = try XCTUnwrap(kept.eventsWritten(ofType: RUMViewEvent.self).first)
        XCTAssertEqual(view.dd.configuration?.sessionSampleRate, 0)
        XCTAssertEqual(view.dd.configuration?.rcVersion, 7)
        XCTAssertEqual(view.session.sampledForError, true)
    }

    func testACrashWithNoSessionOfItsOwn_missedByTheRate_isDropped_whenTheConsoleDisabledSessionOnError() throws {
        let dropped = eventsForCrashWithNoSessionOfItsOwn(
            initialisedAt: 100,
            console: RemoteSamplingRates(sessionSampleRate: 0, version: 7, sessionOnError: false),
            sessionOnError: true
        )

        XCTAssertTrue(dropped.eventsWritten.isEmpty, "The console's sessionOnError takes precedence over the app's")
    }

    func testACrashWithNoSessionOfItsOwn_isDropped_whenBeforeSamplingReturnsZero() throws {
        // The hook's "0 never collects" turns the on-error switch off too, as for a new session.
        let dropped = eventsForCrashWithNoSessionOfItsOwn(
            initialisedAt: 0,
            console: nil,
            sessionOnError: true,
            beforeSampling: { _ in 0 }
        )

        XCTAssertTrue(dropped.eventsWritten.isEmpty)
    }

    func testACrashWithNoSessionOfItsOwn_isReportedInAnOrdinarySession_whenBeforeSamplingReturns100() throws {
        var hookContext: BeforeSamplingContext?
        let kept = eventsForCrashWithNoSessionOfItsOwn(
            initialisedAt: 0,
            console: RemoteSamplingRates(sessionSampleRate: 0, version: 7, custom: #"{"tier":"gold"}"#, sessionOnError: true),
            sessionOnError: true,
            beforeSampling: { context in
                hookContext = context
                return 100
            }
        )

        let view = try XCTUnwrap(kept.eventsWritten(ofType: RUMViewEvent.self).first)
        XCTAssertEqual(view.dd.configuration?.sessionSampleRate, 100, "It reports the rate the hook drew it at")
        XCTAssertNil(view.session.sampledForError, "The hook drew it: it is not kept on error")
        XCTAssertEqual(hookContext?.sessionSampleRate, 0, "The hook sees the rate a new session would be drawn at")
        XCTAssertEqual(hookContext?.custom?["tier"] as? String, "gold", "The hook sees the console's custom values")
    }

    func testACrashWithNoSessionOfItsOwn_missedByTheRate_isDropped_withoutSessionOnError() throws {
        let dropped = eventsForCrashWithNoSessionOfItsOwn(initialisedAt: 0, console: nil, sessionOnError: false)

        XCTAssertTrue(dropped.eventsWritten.isEmpty)
    }

    /// Sends a crash that has to be rebuilt into a view, and hands back that view.
    ///
    /// `isInitialSession` with no view tracked and the app in the foreground is what makes the
    /// receiver synthesise one — the case where the crash beat the first view event to storage.
    private func viewSynthesisedForCrash(
        drawnSessionSampleRate: Double?,
        drawnConfigurationVersion: Int64?,
        initialisedAt initialSampleRate: SampleRate,
        sampledForError: Bool? = nil
    ) throws -> RUMViewEvent {
        let sessionState = RUMSessionState.mockWith(
            isInitialSession: true,
            hasTrackedAnyView: false,
            drawnSessionSampleRate: drawnSessionSampleRate,
            drawnConfigurationVersion: drawnConfigurationVersion,
            sampledForError: sampledForError
        )
        let featureScope = FeatureScopeMock()
        let crashDate: Date = .mockDecember15th2019At10AMUTC()
        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: crashDate),
            sessionSampler: Sampler(samplingRate: initialSampleRate),
            uuidGenerator: DefaultRUMUUIDGenerator()
        )

        XCTAssertTrue(
            receiver.receive(
                message: .payload(Crash(
                    report: .mockWith(date: crashDate),
                    context: .mockWith(
                        trackingConsent: .granted,
                        lastRUMViewEvent: nil, // nothing to rebuild from — the synthesised path
                        lastRUMSessionState: sessionState,
                        lastIsAppInForeground: true
                    )
                )),
                from: NOPDatadogCore()
            )
        )
        return try XCTUnwrap(featureScope.eventsWritten(ofType: RUMViewEvent.self).first)
    }

    func testACrashOfASessionKeptOnError_isStillReported_asASessionThatStandsForItself() throws {
        // Its withheld events died with the process, so the crash may be the first the backend
        // hears of the session. It is reported all the same, and like the session's own events
        // it reports a rate of 0 whatever it was drawn at.
        let view = try viewSynthesisedForCrash(
            drawnSessionSampleRate: 20, // drawn out at 20 and kept by the switch: 0 is not the draw
            drawnConfigurationVersion: 7,
            initialisedAt: 20,
            sampledForError: true
        )

        XCTAssertEqual(view.dd.configuration?.sessionSampleRate, 0)
        XCTAssertEqual(view.session.sampledForError, true)
    }

    func testControl_aCrashOfAnOrdinarySession_carriesNoOnErrorMarker() throws {
        let view = try viewSynthesisedForCrash(
            drawnSessionSampleRate: 20,
            drawnConfigurationVersion: 7,
            initialisedAt: 20
        )

        XCTAssertEqual(view.dd.configuration?.sessionSampleRate, 20)
        XCTAssertNil(view.session.sampledForError)
    }

    func testACrashOfASessionKeptOnError_isSentWithTheViewItLastPersisted() throws {
        // The last view of a session kept on error is written to the crash context even though
        // it was never uploaded, so the crash next launch has a view to hang from.
        let featureScope = FeatureScopeMock()
        let crashDate: Date = .mockDecember15th2019At10AMUTC()
        let persistedView = edited(RUMViewEvent.mockRandomWith(viewIsActive: true, crashCount: 0)) {
            var session = $0["session"] as! [String: Any]
            session["sampled_for_error"] = true
            $0["session"] = session
            var dd = $0["_dd"] as! [String: Any]
            var configuration = dd["configuration"] as! [String: Any]
            configuration["session_sample_rate"] = 0
            dd["configuration"] = configuration
            $0["_dd"] = dd
        }
        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: crashDate),
            sessionSampler: Sampler(samplingRate: 20)
        )

        XCTAssertTrue(
            receiver.receive(
                message: .payload(Crash(
                    report: .mockWith(date: crashDate),
                    context: .mockWith(
                        trackingConsent: .granted,
                        lastRUMViewEvent: persistedView,
                        lastRUMSessionState: .mockWith(sessionUUID: UUID(uuidString: persistedView.session.id)!, sampledForError: true)
                    )
                )),
                from: NOPDatadogCore()
            )
        )

        let view = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMViewEvent.self).first)
        let error = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMErrorEvent.self).first)
        XCTAssertEqual(view.session.sampledForError, true)
        XCTAssertEqual(view.dd.configuration?.sessionSampleRate, 0)
        XCTAssertEqual(error.dd.configuration?.sessionSampleRate, 0)
        XCTAssertEqual(error.session.id, persistedView.session.id)
    }

    func testACrashOfASessionKeptOnError_reportedLongAfter_stillSendsItsView() throws {
        // The view of a session the backend already has goes stale after a few hours and is not
        // updated. The view of a session kept on error was never uploaded: without it the crash
        // hangs from a view the backend never sees, and the session never exists.
        let featureScope = FeatureScopeMock()
        let crashDate: Date = .mockDecember15th2019At10AMUTC()
        let persistedView = edited(RUMViewEvent.mockRandomWith(viewIsActive: true, crashCount: 0)) {
            var session = $0["session"] as! [String: Any]
            session["sampled_for_error"] = true
            $0["session"] = session
        }
        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: crashDate.addingTimeInterval(FatalErrorBuilder.Constants.viewEventAvailabilityThreshold + 60)),
            sessionSampler: Sampler(samplingRate: 20)
        )

        XCTAssertTrue(
            receiver.receive(
                message: .payload(Crash(
                    report: .mockWith(date: crashDate),
                    context: .mockWith(
                        trackingConsent: .granted,
                        lastRUMViewEvent: persistedView,
                        lastRUMSessionState: .mockWith(sessionUUID: UUID(uuidString: persistedView.session.id)!, sampledForError: true)
                    )
                )),
                from: NOPDatadogCore()
            )
        )

        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMErrorEvent.self).count, 1)
        let view = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMViewEvent.self).first)
        XCTAssertEqual(view.view.id, persistedView.view.id)
        XCTAssertEqual(view.view.crash?.count, 1)
    }

    func testControl_aCrashOfAnOrdinarySession_reportedLongAfter_sendsOnlyTheError() throws {
        let featureScope = FeatureScopeMock()
        let lastView: RUMViewEvent = .mockRandomWith(viewIsActive: true, crashCount: 0)
        let crashDate: Date = .mockDecember15th2019At10AMUTC()
        let receiver: CrashReportReceiver = .mockWith(
            featureScope: featureScope,
            dateProvider: RelativeDateProvider(using: crashDate.addingTimeInterval(FatalErrorBuilder.Constants.viewEventAvailabilityThreshold + 60)),
            sessionSampler: Sampler(samplingRate: 20)
        )

        XCTAssertTrue(
            receiver.receive(
                message: .payload(Crash(
                    report: .mockWith(date: crashDate),
                    context: .mockWith(
                        trackingConsent: .granted,
                        lastRUMViewEvent: lastView,
                        lastRUMSessionState: .mockWith(sessionUUID: UUID(uuidString: lastView.session.id)!, sampledForError: nil)
                    )
                )),
                from: NOPDatadogCore()
            )
        )

        XCTAssertEqual(featureScope.eventsWritten(ofType: RUMErrorEvent.self).count, 1)
        XCTAssertTrue(featureScope.eventsWritten(ofType: RUMViewEvent.self).isEmpty)
    }

    private func edited<T: Codable>(_ event: T, _ change: (inout [String: Any]) -> Void) -> T {
        var json = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as! [String: Any]
        change(&json)
        return try! JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testStateWrittenBeforeTheseFieldsExistedStillDecodes() throws {
        // The crash context is written by one process and read by the next, so an upgrade reads
        // state the previous version wrote. Decoding has to survive that, and both fields being
        // optional is what makes it survive — this fails if either is ever made required.
        let json = #"""
        {
            "sessionUUID": "AC98A9F3-AF39-4C82-9E14-9E4B9B9C6C67",
            "isInitialSession": true,
            "hasTrackedAnyView": true,
            "didStartWithReplay": false
        }
        """#.data(using: .utf8)!

        let state = try JSONDecoder().decode(RUMSessionState.self, from: json)

        XCTAssertTrue(state.hasTrackedAnyView, "the fields that were always there still read")
        XCTAssertNil(state.drawnSessionSampleRate)
        XCTAssertNil(state.drawnConfigurationVersion)
    }

    func testTheSynthesisedViewReportsTheRateThatDecidedTheCrashedSession() throws {
        // A crashed session is the one somebody goes looking at, and once the console is setting
        // the rate, the value the app was built with is the one number we know did not decide it.
        let view = try viewSynthesisedForCrash(
            drawnSessionSampleRate: 10,
            drawnConfigurationVersion: 42,
            initialisedAt: 100
        )

        XCTAssertEqual(view.dd.configuration?.sessionSampleRate, 10, "the console's rate, not the init 100")
        XCTAssertEqual(view.dd.configuration?.rcVersion, 42)
    }

    func testTheSynthesisedViewReportsWhatBeforeSamplingDecided() throws {
        // The hook has the last word on the draw, so whatever it returned is what decided the
        // session — the crash path must report that and not the value it overrode.
        let view = try viewSynthesisedForCrash(
            drawnSessionSampleRate: 100,
            drawnConfigurationVersion: 42,
            initialisedAt: 10
        )

        XCTAssertEqual(view.dd.configuration?.sessionSampleRate, 100)
    }

    func testTheSynthesisedViewFallsBackWhenTheStatePredatesTheseFields() throws {
        // State written by an earlier version decodes with both absent. There is nothing better to
        // report than the value the app was built with, and reporting it is what the SDK did before
        // remote configuration existed.
        let view = try viewSynthesisedForCrash(
            drawnSessionSampleRate: nil,
            drawnConfigurationVersion: nil,
            initialisedAt: 30
        )

        XCTAssertEqual(view.dd.configuration?.sessionSampleRate, 30)
        XCTAssertNil(view.dd.configuration?.rcVersion, "no version means no claim about one")
    }

    func testGivenCrashDuringRUMSessionWithNoActiveView_whenSendingRUMViewEvent_itIsLinkedToPreviousRUMSessionAndIncludesErrorInformation() throws {
        let randomRUMAppID: String = .mockRandom(among: .alphanumerics)
        let randomNetworkConnectionInfo: NetworkConnectionInfo = .mockRandom()
        let randomCarrierInfo: CarrierInfo = .mockRandom()
        let randomUserInfo: UserInfo = .mockRandom()
        let randomCrashType: String = .mockRandom()
        let randomSource: String = .mockAnySource()
        let randomService: String = .mockRandom()
        let randomVersion: String = .mockRandom()
        let randomBuildNumber: String = .mockRandom()

        func test(
            lastRUMSessionState: RUMSessionState,
            launchInForeground: Bool,
            expectViewName expectedViewName: String,
            expectViewURL expectedViewURL: String
        ) throws {
            let featureScope = FeatureScopeMock()

            // Given
            let crashDate: Date = .mockDecember15th2019At10AMUTC()
            let crashReport: DDCrashReport = .mockWith(
                date: crashDate,
                type: randomCrashType
            )
            let dateCorrectionOffset: TimeInterval = .mockRandom()
            let crashContext: CrashContext = .mockWith(
                serverTimeOffset: dateCorrectionOffset,
                service: randomService,
                version: randomVersion,
                buildNumber: randomBuildNumber,
                source: randomSource,
                trackingConsent: .granted,
                userInfo: randomUserInfo,
                networkConnectionInfo: randomNetworkConnectionInfo,
                carrierInfo: randomCarrierInfo,
                lastRUMViewEvent: nil, // means there was no active RUM view
                lastRUMSessionState: lastRUMSessionState, // means there was RUM session (sampled)
                lastIsAppInForeground: launchInForeground
            )

            let receiver: CrashReportReceiver = .mockWith(
                featureScope: featureScope,
                applicationID: randomRUMAppID,
                dateProvider: RelativeDateProvider(using: crashDate),
                sessionSampler: Bool.random() ? .mockKeepAll() : .mockRejectAll(), // no matter sampling (as previous session was sampled)
                uuidGenerator: DefaultRUMUUIDGenerator()
            )

            // When
            XCTAssertTrue(
                receiver.receive(message: .payload(
                    Crash(report: crashReport, context: crashContext)
                ), from: NOPDatadogCore())
            )

            // Then
            let sentRUMView = featureScope.eventsWritten(ofType: RUMViewEvent.self)[0]
            let sentRUMError = featureScope.eventsWritten(ofType: RUMErrorEvent.self)[0]

            // Assert RUM view properties
            XCTAssertTrue(
                sentRUMView.application.id == randomRUMAppID
                && sentRUMView.session.id == RUMUUID(rawValue: lastRUMSessionState.sessionUUID).toRUMDataFormat
                && sentRUMView.view.id.matches(regex: .uuidRegex),
                "It must send `RUMViewEvent` linked to previous RUM Session"
            )
            DDAssertReflectionEqual(
                sentRUMView.connectivity,
                RUMConnectivity(networkInfo: randomNetworkConnectionInfo, carrierInfo: randomCarrierInfo),
                "It must contain connectity info from the moment of crash"
            )
            DDAssertReflectionEqual(
                sentRUMView.usr,
                RUMUser(userInfo: randomUserInfo),
                "It must contain user info from the moment of crash"
            )
            XCTAssertEqual(sentRUMView.view.crash?.count, 1, "The view must include 1 crash")
            XCTAssertTrue(sentRUMView.view.isActive == false, "The view must be marked inactive")
            XCTAssertEqual(sentRUMView.view.name, expectedViewName)
            XCTAssertEqual(sentRUMView.view.url, expectedViewURL)
            XCTAssertEqual(sentRUMView.view.error.count, 1, "The view must increase number of errors by 1")
            XCTAssertEqual(sentRUMView.view.resource.count, 0)
            XCTAssertEqual(sentRUMView.view.action.count, 0)
            XCTAssertEqual(sentRUMView.source, .init(rawValue: randomSource))
            XCTAssertEqual(sentRUMView.service, randomService)
            XCTAssertEqual(sentRUMView.version, randomVersion)
            XCTAssertEqual(sentRUMView.buildVersion, randomBuildNumber)
            XCTAssertEqual(
                sentRUMView.date,
                crashDate.addingTimeInterval(dateCorrectionOffset).timeIntervalSince1970.dd.toInt64Milliseconds - 1,
                "The view must include crash date corrected by current correction offset and shifted back by 1ms."
            )
            XCTAssertEqual(sentRUMView.dd.session?.plan, .plan1, "All RUM events should use RUM Lite plan")

            // Assert RUM error properties
            XCTAssertEqual(sentRUMError.application.id, sentRUMView.application.id, "It must be linked to the same application as RUM view")
            XCTAssertEqual(sentRUMError.session.id, sentRUMView.session.id, "It must be linked to the same session as RUM view")
            XCTAssertEqual(sentRUMError.view.id, sentRUMView.view.id, "It must be linked to the RUM view")
            XCTAssertEqual(sentRUMError.source, .init(rawValue: randomSource), "Must support configured sources")
            XCTAssertEqual(sentRUMError.error.sourceType, .ios, "Must send .ios as the sourceType")
            DDAssertReflectionEqual(
                sentRUMError.connectivity,
                RUMConnectivity(networkInfo: randomNetworkConnectionInfo, carrierInfo: randomCarrierInfo),
                "It must contain connectity info from the moment of crash"
            )
            DDAssertReflectionEqual(
                sentRUMError.usr,
                RUMUser(userInfo: randomUserInfo),
                "It must contain user info from the moment of crash"
            )
            XCTAssertTrue(sentRUMError.error.isCrash == true, "RUM error must be marked as crash.")
            XCTAssertEqual(
                sentRUMError.date,
                crashDate.addingTimeInterval(dateCorrectionOffset).timeIntervalSince1970.dd.toInt64Milliseconds,
                "RUM error must include crash date corrected by current correction offset."
            )
            XCTAssertEqual(sentRUMError.error.type, randomCrashType)
            XCTAssertEqual(sentRUMError.dd.session?.plan, .plan1, "All RUM events should use RUM Lite plan")
            XCTAssertNotNil(sentRUMError.error.threads, "It must contain crash details")
            XCTAssertNotNil(sentRUMError.error.binaryImages, "It must contain crash details")
            XCTAssertNotNil(sentRUMError.error.meta, "It must contain crash details")
            XCTAssertNotNil(sentRUMError.error.wasTruncated, "It must contain crash details")
            XCTAssertEqual(sentRUMError.error.category, .exception, "Crashes are considered exceptions")
            XCTAssertNil(sentRUMView.context, "It musn't contain context as there was no last active view")
        }

        try test(
            lastRUMSessionState: .mockWith(isInitialSession: true, hasTrackedAnyView: false), // when initial session with no views history
            launchInForeground: true, // launch in foreground
            expectViewName: RUMOffViewEventsHandlingRule.Constants.applicationLaunchViewName,
            expectViewURL: RUMOffViewEventsHandlingRule.Constants.applicationLaunchViewURL
        )

        try test(
            lastRUMSessionState: .mockRandom(), // any sampled session
            launchInForeground: false, // launch in background
            expectViewName: RUMOffViewEventsHandlingRule.Constants.backgroundViewName,
            expectViewURL: RUMOffViewEventsHandlingRule.Constants.backgroundViewURL
        )
    }

    func testGivenCrashDuringRUMSessionWithNoActiveViewAndOverriddenSourceType_whenSendingRUMViewEvent_itSendsOverriddenSourceType() throws {
        func test(
            lastRUMSessionState: RUMSessionState,
            launchInForeground: Bool
        ) throws {
            let mockApplicationId: String = .mockRandom(among: .alphanumerics)
            let featureScope = FeatureScopeMock()
            featureScope.contextMock = .mockWith(nativeSourceOverride: "ios+il2cpp")

            // Given
            let crashDate: Date = .mockDecember15th2019At10AMUTC()
            let crashReport: DDCrashReport = .mockWith(
                date: crashDate,
                type: .mockRandom()
            )
            let dateCorrectionOffset: TimeInterval = .mockRandom()
            let crashContext: CrashContext = .mockWith(
                serverTimeOffset: dateCorrectionOffset,
                service: .mockRandom(),
                version: .mockRandom(),
                buildNumber: .mockRandom(),
                source: .mockRandom(),
                trackingConsent: .granted,
                userInfo: .mockRandom(),
                networkConnectionInfo: .mockRandom(),
                carrierInfo: .mockRandom(),
                lastRUMViewEvent: nil, // means there was no active RUM view
                lastRUMSessionState: lastRUMSessionState, // means there was RUM session (sampled)
                lastIsAppInForeground: launchInForeground
            )

            let receiver: CrashReportReceiver = .mockWith(
                featureScope: featureScope,
                applicationID: mockApplicationId,
                dateProvider: RelativeDateProvider(using: crashDate),
                sessionSampler: Bool.random() ? .mockKeepAll() : .mockRejectAll(), // no matter sampling (as previous session was sampled)
                uuidGenerator: DefaultRUMUUIDGenerator()
            )

            // When
            XCTAssertTrue(
                receiver.receive(message: .payload(
                    Crash(report: crashReport, context: crashContext)
                ), from: NOPDatadogCore())
            )

            // Then
            let sentRUMError = featureScope.eventsWritten(ofType: RUMErrorEvent.self)[0]
            XCTAssertEqual(sentRUMError.error.sourceType, .iosIl2cpp, "Must send overridden sourceType")
        }

        try test(
            lastRUMSessionState: .mockWith(isInitialSession: true, hasTrackedAnyView: false), // when initial session with no views history
            launchInForeground: true // launch in foreground
        )

        try test(
            lastRUMSessionState: .mockRandom(), // any sampled session
            launchInForeground: false // launch in background
        )
    }

    func testGivenCrashDuringRUMSessionWithNoActiveViewAndEventMapper_whenSendingRUMViewEvent_itSendsMappedEvents() throws {
        func test(
            lastRUMSessionState: RUMSessionState,
            launchInForeground: Bool
        ) throws {
            let featureScope = FeatureScopeMock()

            // Given
            let crashDate: Date = .mockDecember15th2019At10AMUTC()
            let crashReport: DDCrashReport = .mockWith(
                date: crashDate,
                type: .mockRandom()
            )
            let dateCorrectionOffset: TimeInterval = .mockRandom()
            let crashContext: CrashContext = .mockWith(
                serverTimeOffset: dateCorrectionOffset,
                service: .mockRandom(),
                version: .mockRandom(),
                buildNumber: .mockRandom(),
                source: .mockRandom(),
                trackingConsent: .granted,
                userInfo: .mockRandom(),
                networkConnectionInfo: .mockRandom(),
                carrierInfo: .mockRandom(),
                lastRUMViewEvent: nil, // means there was no active RUM view
                lastRUMSessionState: lastRUMSessionState, // means there was RUM session (sampled)
                lastIsAppInForeground: launchInForeground
            )

            let mappedViewName = String.mockRandom()
            let errorFingerprint = String.mockRandom()
            let receiver: CrashReportReceiver = .mockWith(
                featureScope: featureScope,
                applicationID: .mockRandom(among: .alphanumerics),
                dateProvider: RelativeDateProvider(using: crashDate),
                sessionSampler: Bool.random() ? .mockKeepAll() : .mockRejectAll(), // no matter sampling (as previous session was sampled)
                eventsMapper: .mockWith(
                    viewEventMapper: { event in
                        var event = event
                        event.view.name = mappedViewName
                        return event
                    },
                    errorEventMapper: { event in
                        var event = event
                        event.error.fingerprint = errorFingerprint
                        return event
                    }
                )
            )

            // When
            XCTAssertTrue(
                receiver.receive(message: .payload(
                    Crash(report: crashReport, context: crashContext)
                ), from: NOPDatadogCore())
            )

            // Then
            let sentRUMView = featureScope.eventsWritten(ofType: RUMViewEvent.self).last
            XCTAssertEqual(sentRUMView?.view.name, mappedViewName, "Must send mapped RUMView event")

            let sentRUMError = featureScope.eventsWritten(ofType: RUMErrorEvent.self)[0]
            XCTAssertEqual(sentRUMError.error.fingerprint, errorFingerprint, "Must send mapped RUMError event")
        }

        try test(
            lastRUMSessionState: .mockWith(isInitialSession: true, hasTrackedAnyView: false), // when initial session with no views history
            launchInForeground: true // launch in foreground
        )

        try test(
            lastRUMSessionState: .mockRandom(), // any sampled session
            launchInForeground: false // launch in background
        )
    }

    func testGivenCrashDuringRUMSessionWithNoActiveViewAndLastRUMAttributesAvailable_itSendsEventsWithOverridingAttributes() throws {
        func test(
            lastRUMSessionState: RUMSessionState,
            launchInForeground: Bool
        ) throws {
            let featureScope = FeatureScopeMock()

            // Given
            let lastRUMAttributes: RUMEventAttributes = .mockRandom()
            let crashDate: Date = .mockDecember15th2019At10AMUTC()
            let crashReport: DDCrashReport = .mockWith(
                date: crashDate,
                type: .mockRandom()
            )
            let dateCorrectionOffset: TimeInterval = .mockRandom()
            let crashContext: CrashContext = .mockWith(
                serverTimeOffset: dateCorrectionOffset,
                service: .mockRandom(),
                version: .mockRandom(),
                buildNumber: .mockRandom(),
                source: .mockRandom(),
                trackingConsent: .granted,
                userInfo: .mockRandom(),
                networkConnectionInfo: .mockRandom(),
                carrierInfo: .mockRandom(),
                lastRUMViewEvent: nil, // means there was no active RUM view
                lastRUMSessionState: lastRUMSessionState, // means there was RUM session (sampled)
                lastIsAppInForeground: launchInForeground,
                lastRUMAttributes: lastRUMAttributes
            )

            let receiver: CrashReportReceiver = .mockWith(
                featureScope: featureScope,
                applicationID: .mockRandom(among: .alphanumerics),
                dateProvider: RelativeDateProvider(using: crashDate),
                sessionSampler: Bool.random() ? .mockKeepAll() : .mockRejectAll() // no matter sampling (as previous session was sampled)
            )

            // When
            XCTAssertTrue(
                receiver.receive(message: .payload(
                    Crash(report: crashReport, context: crashContext)
                ), from: NOPDatadogCore())
            )

            // Then
            let sentRUMViewAttributes = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMViewEvent.self)[0].context?.contextInfo)
            let sentRUMErrorAttributes = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMErrorEvent.self)[0].context?.contextInfo)
            DDAssertJSONEqual(sentRUMViewAttributes, lastRUMAttributes)
            DDAssertJSONEqual(sentRUMErrorAttributes, lastRUMAttributes)
        }

        try test(
            lastRUMSessionState: .mockWith(isInitialSession: true, hasTrackedAnyView: false), // when initial session with no views history
            launchInForeground: true // launch in foreground
        )

        try test(
            lastRUMSessionState: .mockRandom(), // any sampled session
            launchInForeground: false // launch in background
        )
    }

    // MARK: - Testing Uploaded Data - Crashes During App Launch

    func testGivenCrashDuringAppLaunch_whenSending_itIsSendAsRUMErrorInNewRUMSession() throws {
        let randomRUMAppID: String = .mockRandom(among: .alphanumerics)
        let randomNetworkConnectionInfo: NetworkConnectionInfo = .mockRandom()
        let randomCarrierInfo: CarrierInfo = .mockRandom()
        let randomUserInfo: UserInfo = .mockRandom()
        let randomCrashType: String = .mockRandom()

        func test(
            launchInForeground: Bool,
            expectViewName expectedViewName: String,
            expectViewURL expectedViewURL: String
        ) throws {
            let featureScope = FeatureScopeMock()

            // Given
            let crashDate: Date = .mockDecember15th2019At10AMUTC()
            let crashReport: DDCrashReport = .mockWith(
                date: crashDate,
                type: randomCrashType
            )

            let dateCorrectionOffset: TimeInterval = .mockRandom()
            let crashContext: CrashContext = .mockWith(
                serverTimeOffset: dateCorrectionOffset,
                trackingConsent: .granted,
                userInfo: randomUserInfo,
                networkConnectionInfo: randomNetworkConnectionInfo,
                carrierInfo: randomCarrierInfo,
                lastRUMViewEvent: nil, // means there was no RUM session (it crashed during app launch)
                lastRUMSessionState: nil, // means there was no RUM session (it crashed during app launch)
                lastIsAppInForeground: launchInForeground
            )

            let receiver: CrashReportReceiver = .mockWith(
                featureScope: featureScope,
                applicationID: randomRUMAppID,
                dateProvider: RelativeDateProvider(using: crashDate),
                uuidGenerator: DefaultRUMUUIDGenerator()
            )

            // When
            XCTAssertTrue(
                receiver.receive(message: .payload(
                    Crash(report: crashReport, context: crashContext)
                ), from: NOPDatadogCore())
            )

            // Then
            let sentRUMView = featureScope.eventsWritten(ofType: RUMViewEvent.self)[0]
            let sentRUMError = featureScope.eventsWritten(ofType: RUMErrorEvent.self)[0]

            // Assert RUM view properties
            XCTAssertTrue(
                sentRUMView.application.id == randomRUMAppID
                && sentRUMView.session.id.matches(regex: .uuidRegex)
                && sentRUMView.view.id.matches(regex: .uuidRegex),
                "It must send `RUMViewEvent` linked to new RUM Session"
            )
            DDAssertReflectionEqual(
                sentRUMView.connectivity,
                RUMConnectivity(networkInfo: randomNetworkConnectionInfo, carrierInfo: randomCarrierInfo),
                "It must contain connectity info from the moment of crash"
            )
            DDAssertReflectionEqual(
                sentRUMView.usr,
                RUMUser(userInfo: randomUserInfo),
                "It must contain user info from the moment of crash"
            )
            XCTAssertEqual(sentRUMView.view.crash?.count, 1, "The view must include 1 crash")
            XCTAssertTrue(sentRUMView.view.isActive == false, "The view must be marked inactive")
            XCTAssertEqual(sentRUMView.view.name, expectedViewName)
            XCTAssertEqual(sentRUMView.view.url, expectedViewURL)
            XCTAssertEqual(sentRUMView.view.error.count, 1, "The view must increase number of errors by 1")
            XCTAssertEqual(sentRUMView.view.resource.count, 0)
            XCTAssertEqual(sentRUMView.view.action.count, 0)
            XCTAssertEqual(
                sentRUMView.date,
                crashDate.addingTimeInterval(dateCorrectionOffset).timeIntervalSince1970.dd.toInt64Milliseconds - 1,
                "The view must include crash date corrected by current correction offset and shifted back by 1ms."
            )
            XCTAssertEqual(sentRUMView.dd.session?.plan, .plan1, "All RUM events should use RUM Lite plan")

            // Assert RUM error properties
            XCTAssertEqual(sentRUMError.application.id, sentRUMView.application.id, "It must be linked to the same application as RUM view")
            XCTAssertEqual(sentRUMError.session.id, sentRUMView.session.id, "It must be linked to the same session as RUM view")
            XCTAssertEqual(sentRUMError.view.id, sentRUMView.view.id, "It must be linked to the RUM view")
            DDAssertReflectionEqual(
                sentRUMError.connectivity,
                RUMConnectivity(networkInfo: randomNetworkConnectionInfo, carrierInfo: randomCarrierInfo),
                "It must contain connectity info from the moment of crash"
            )
            DDAssertJSONEqual(
                sentRUMError.usr,
                RUMUser(userInfo: randomUserInfo),
                "It must contain user info from the moment of crash"
            )
            XCTAssertTrue(sentRUMError.error.isCrash == true, "RUM error must be marked as crash.")
            XCTAssertEqual(
                sentRUMError.date,
                crashDate.addingTimeInterval(dateCorrectionOffset).timeIntervalSince1970.dd.toInt64Milliseconds,
                "RUM error must include crash date corrected by current correction offset."
            )
            XCTAssertEqual(sentRUMError.error.type, randomCrashType)
            XCTAssertEqual(sentRUMError.dd.session?.plan, .plan1, "All RUM events should use RUM Lite plan")
            XCTAssertNotNil(sentRUMError.error.threads, "It must contain crash details")
            XCTAssertNotNil(sentRUMError.error.binaryImages, "It must contain crash details")
            XCTAssertNotNil(sentRUMError.error.meta, "It must contain crash details")
            XCTAssertNotNil(sentRUMError.error.wasTruncated, "It must contain crash details")
            XCTAssertEqual(sentRUMError.error.sourceType, .ios, "Must send .ios as the sourceType")
        }

        try test(
            launchInForeground: true, // launch in foreground
            expectViewName: RUMOffViewEventsHandlingRule.Constants.applicationLaunchViewName,
            expectViewURL: RUMOffViewEventsHandlingRule.Constants.applicationLaunchViewURL
        )

        try test(
            launchInForeground: false, // launch in background
            expectViewName: RUMOffViewEventsHandlingRule.Constants.backgroundViewName,
            expectViewURL: RUMOffViewEventsHandlingRule.Constants.backgroundViewURL
        )
    }

    func testGivenCrashDuringAppLaunchWithNativeSourceType_whenSending_itIsSendsWithNativeSourceType() throws {
        func test(
            launchInForeground: Bool,
            expectViewName expectedViewName: String,
            expectViewURL expectedViewURL: String
        ) throws {
            let featureScope = FeatureScopeMock()
            featureScope.contextMock = .mockWith(nativeSourceOverride: "ios+il2cpp")

            // Given
            let crashDate: Date = .mockDecember15th2019At10AMUTC()
            let crashReport: DDCrashReport = .mockWith(
                date: crashDate,
                type: .mockRandom()
            )

            let dateCorrectionOffset: TimeInterval = .mockRandom()
            let crashContext: CrashContext = .mockWith(
                serverTimeOffset: dateCorrectionOffset,
                trackingConsent: .granted,
                userInfo: .mockRandom(),
                networkConnectionInfo: .mockRandom(),
                carrierInfo: .mockRandom(),
                lastRUMViewEvent: nil, // means there was no RUM session (it crashed during app launch)
                lastRUMSessionState: nil, // means there was no RUM session (it crashed during app launch)
                lastIsAppInForeground: launchInForeground
            )

            let receiver: CrashReportReceiver = .mockWith(
                featureScope: featureScope,
                applicationID: .mockRandom(),
                dateProvider: RelativeDateProvider(using: crashDate),
                uuidGenerator: DefaultRUMUUIDGenerator()
            )

            // When
            XCTAssertTrue(
                receiver.receive(message: .payload(
                    Crash(report: crashReport, context: crashContext)
                ), from: NOPDatadogCore())
            )

            // Then
            let sentRUMError = featureScope.eventsWritten(ofType: RUMErrorEvent.self)[0]

            XCTAssertEqual(sentRUMError.error.sourceType, .iosIl2cpp, "Must send overridden sourceType")
        }

        try test(
            launchInForeground: true, // launch in foreground
            expectViewName: RUMOffViewEventsHandlingRule.Constants.applicationLaunchViewName,
            expectViewURL: RUMOffViewEventsHandlingRule.Constants.applicationLaunchViewURL
        )

        try test(
            launchInForeground: false, // launch in background
            expectViewName: RUMOffViewEventsHandlingRule.Constants.backgroundViewName,
            expectViewURL: RUMOffViewEventsHandlingRule.Constants.backgroundViewURL
        )
    }

    func testGivenCrashDuringAppLaunchWithEventMappers_whenMapperReturnsNil_itSendsOriginalEvents() throws {
        func test(
            launchInForeground: Bool,
            expectViewName expectedViewName: String,
            expectViewURL expectedViewURL: String
        ) throws {
            let featureScope = FeatureScopeMock()

            // Given
            let crashDate: Date = .mockDecember15th2019At10AMUTC()
            let crashReport: DDCrashReport = .mockWith(
                date: crashDate,
                type: .mockRandom()
            )

            let dateCorrectionOffset: TimeInterval = .mockRandom()
            let randomNetworkConnectionInfo = NetworkConnectionInfo.mockRandom()
            let randomCarrierInfo = CarrierInfo.mockRandom()
            let randomUserInfo = UserInfo.mockRandom()
            let crashContext: CrashContext = .mockWith(
                serverTimeOffset: dateCorrectionOffset,
                trackingConsent: .granted,
                userInfo: randomUserInfo,
                networkConnectionInfo: randomNetworkConnectionInfo,
                carrierInfo: randomCarrierInfo,
                lastRUMViewEvent: nil, // means there was no RUM session (it crashed during app launch)
                lastRUMSessionState: nil, // means there was no RUM session (it crashed during app launch)
                lastIsAppInForeground: launchInForeground
            )

            let mappedViewName = String.mockRandom()
            let receiver: CrashReportReceiver = .mockWith(
                featureScope: featureScope,
                applicationID: .mockRandom(),
                dateProvider: RelativeDateProvider(using: crashDate),
                eventsMapper: .mockWith(
                    viewEventMapper: { event in
                        var event = event
                        event.view.name = mappedViewName
                        return event
                    },
                    errorEventMapper: { event in
                        return nil
                    }
                )
            )

            // When
            XCTAssertTrue(
                receiver.receive(message: .payload(
                    Crash(report: crashReport, context: crashContext)
                ), from: NOPDatadogCore())
            )

            // Then
            let sentRUMView = featureScope.eventsWritten(ofType: RUMViewEvent.self).last
            XCTAssertEqual(sentRUMView?.view.name, mappedViewName, "Must send mapped RUM view event")

            // Sent RUM Error should be unmapped
            let sentRUMError = featureScope.eventsWritten(ofType: RUMErrorEvent.self)[0]
            XCTAssertNil(sentRUMError.error.fingerprint)
            DDAssertReflectionEqual(
                sentRUMError.connectivity,
                RUMConnectivity(networkInfo: randomNetworkConnectionInfo, carrierInfo: randomCarrierInfo),
                "It must contain connectity info from the moment of crash"
            )
            DDAssertJSONEqual(
                sentRUMError.usr,
                RUMUser(userInfo: randomUserInfo),
                "It must contain user info from the moment of crash"
            )
            XCTAssertTrue(sentRUMError.error.isCrash == true, "RUM error must be marked as crash.")
            XCTAssertEqual(
                sentRUMError.date,
                crashDate.addingTimeInterval(dateCorrectionOffset).timeIntervalSince1970.dd.toInt64Milliseconds,
                "RUM error must include crash date corrected by current correction offset."
            )
            XCTAssertEqual(sentRUMError.dd.session?.plan, .plan1, "All RUM events should use RUM Lite plan")
            XCTAssertNotNil(sentRUMError.error.threads, "It must contain crash details")
            XCTAssertNotNil(sentRUMError.error.binaryImages, "It must contain crash details")
            XCTAssertNotNil(sentRUMError.error.meta, "It must contain crash details")
            XCTAssertNotNil(sentRUMError.error.wasTruncated, "It must contain crash details")
            XCTAssertEqual(sentRUMError.error.sourceType, .ios, "Must send .ios as the sourceType")
        }

        try test(
            launchInForeground: true, // launch in foreground
            expectViewName: RUMOffViewEventsHandlingRule.Constants.applicationLaunchViewName,
            expectViewURL: RUMOffViewEventsHandlingRule.Constants.applicationLaunchViewURL
        )

        try test(
            launchInForeground: false, // launch in background
            expectViewName: RUMOffViewEventsHandlingRule.Constants.backgroundViewName,
            expectViewURL: RUMOffViewEventsHandlingRule.Constants.backgroundViewURL
        )
    }

    func testGivenCrashDuringAppLaunchAndLastRUMAttributesAvailable_itSendsEventsWithOverridingAttributes() throws {
        func test(
            launchInForeground: Bool
        ) throws {
            let featureScope = FeatureScopeMock()
            let lastRUMAttributes: RUMEventAttributes = .mockRandom()

            // Given
            let crashDate: Date = .mockDecember15th2019At10AMUTC()
            let crashReport: DDCrashReport = .mockWith(
                date: crashDate,
                type: .mockRandom()
            )

            let crashContext: CrashContext = .mockWith(
                trackingConsent: .granted,
                lastRUMViewEvent: nil, // means there was no RUM session (it crashed during app launch)
                lastRUMSessionState: nil, // means there was no RUM session (it crashed during app launch)
                lastIsAppInForeground: launchInForeground,
                lastRUMAttributes: lastRUMAttributes
            )

            let receiver: CrashReportReceiver = .mockWith(
                featureScope: featureScope,
                applicationID: .mockRandom(),
                dateProvider: RelativeDateProvider(using: crashDate)
            )

            // When
            XCTAssertTrue(
                receiver.receive(message: .payload(
                    Crash(report: crashReport, context: crashContext)
                ), from: NOPDatadogCore())
            )

            // Then
            let sentRUMViewAttributes = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMViewEvent.self)[0].context?.contextInfo)
            let sentRUMErrorAttributes = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMErrorEvent.self)[0].context?.contextInfo)
            DDAssertJSONEqual(sentRUMViewAttributes, lastRUMAttributes)
            DDAssertJSONEqual(sentRUMErrorAttributes, lastRUMAttributes)
        }

        try test(
            launchInForeground: true // launch in foreground
        )

        try test(
            launchInForeground: false // launch in background
        )
    }

    // MARK: - Crashes linked to a view of another session, users of synthesized views

    /// A crash must never be linked to the view of another session; here the session of the crash context is sampled out.
    func testCrashWithStaleViewOfAnotherSessionWhileCurrentSessionIsSampledOut_isNotReported() throws {
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let crashContext: CrashContext = .mockWith(
            trackingConsent: .granted,
            lastRUMViewEvent: .mockRandomWith(sessionID: .mockRandom(), viewIsActive: false, crashCount: 0),
            lastRUMSessionState: .mockWith(sessionUUID: UUID.dd.nullUUID, isInitialSession: false, hasTrackedAnyView: false),
            lastIsAppInForeground: true
        )
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope, dateProvider: RelativeDateProvider(using: currentDate))

        _ = receiver.receive(message: .payload(Crash(report: .mockWith(date: currentDate.secondsAgo(10)), context: crashContext)), from: NOPDatadogCore())

        XCTAssertEqual(featureScope.eventsWritten.count, 0)
    }

    /// Consistency: the existing-view branch drops an empty (cleared) user; the synthesised-view branch should too.
    func testSynthesisedBackgroundViewWithClearedUser_carriesNoUser() throws {
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let crashContext: CrashContext = .mockWith(
            trackingConsent: .granted,
            userInfo: .mockEmpty(),
            lastRUMViewEvent: nil,
            lastRUMSessionState: .mockWith(sessionUUID: .mockRandom(), isInitialSession: false, hasTrackedAnyView: true),
            lastIsAppInForeground: false
        )
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope, dateProvider: RelativeDateProvider(using: currentDate))

        _ = receiver.receive(message: .payload(Crash(report: .mockWith(date: currentDate.secondsAgo(10)), context: crashContext)), from: NOPDatadogCore())

        let view = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMViewEvent.self).first)
        let error = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMErrorEvent.self).first)
        XCTAssertNil(view.usr)
        XCTAssertNil(error.usr)
    }

    /// Passing: user/account of the crashed process, not the current one, on the synthesised view.
    func testSynthesisedBackgroundViewCarriesUserAndAccountOfTheCrashedProcess() throws {
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let crashContext: CrashContext = .mockWith(
            trackingConsent: .granted,
            userInfo: UserInfo(id: "crashed-user", name: nil, email: nil, extraInfo: [:]),
            accountInfo: AccountInfo(id: "crashed-account"),
            lastRUMViewEvent: nil,
            lastRUMSessionState: .mockWith(sessionUUID: .mockRandom(), isInitialSession: false, hasTrackedAnyView: true),
            lastIsAppInForeground: false
        )
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope, dateProvider: RelativeDateProvider(using: currentDate))

        _ = receiver.receive(message: .payload(Crash(report: .mockWith(date: currentDate.secondsAgo(10)), context: crashContext)), from: NOPDatadogCore())

        let view = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMViewEvent.self).first)
        let error = try XCTUnwrap(featureScope.eventsWritten(ofType: RUMErrorEvent.self).first)
        XCTAssertEqual(view.usr?.id, "crashed-user")
        XCTAssertEqual(view.account?.id, "crashed-account")
        XCTAssertEqual(error.view.id, view.view.id)
    }

    /// Passing: a crash in a session sampled out, background or foreground, stopped view or none, is never reported.
    func testSampledOutSessionIsNeverReported() throws {
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        for foreground in [true, false] {
            let crashContext: CrashContext = .mockWith(
                trackingConsent: .granted,
                lastRUMViewEvent: nil,
                lastRUMSessionState: .mockWith(sessionUUID: UUID.dd.nullUUID, isInitialSession: .random(), hasTrackedAnyView: .random()),
                lastIsAppInForeground: foreground
            )
            let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope, dateProvider: RelativeDateProvider(using: currentDate), sessionSampler: .mockKeepAll())
            _ = receiver.receive(message: .payload(Crash(report: .mockWith(date: currentDate.secondsAgo(10)), context: crashContext)), from: NOPDatadogCore())
        }
        XCTAssertEqual(featureScope.eventsWritten.count, 0)
    }

    // MARK: - Session renewal, stop and kept-on-error sessions

    /// A session kept only in case it errors: a background crash after its view stopped goes to a Background view of that same session, flagged as kept on error.
    func testKeptOnErrorSession_backgroundCrashAfterViewStopped_goesToBackgroundViewOfThatSession() throws {
        let currentDate: Date = .mockDecember15th2019At10AMUTC()
        let sessionID: UUID = .mockRandom()
        let crashContext: CrashContext = .mockWith(
            trackingConsent: .granted,
            lastRUMViewEvent: .mockRandomWith(sessionID: sessionID, viewIsActive: false, crashCount: 0),
            lastRUMSessionState: .mockWith(sessionUUID: sessionID, isInitialSession: false, hasTrackedAnyView: true, sampledForError: true),
            lastIsAppInForeground: false
        )
        let receiver: CrashReportReceiver = .mockWith(featureScope: featureScope, dateProvider: RelativeDateProvider(using: currentDate))
        _ = receiver.receive(message: .payload(Crash(report: .mockWith(date: currentDate.secondsAgo(10)), context: crashContext)), from: NOPDatadogCore())
        let views = featureScope.eventsWritten(ofType: RUMViewEvent.self)
        let errors = featureScope.eventsWritten(ofType: RUMErrorEvent.self)
        XCTAssertEqual(views.count, 1)
        XCTAssertEqual(errors.count, 1)
        XCTAssertEqual(views.first?.view.name, "Background")
        XCTAssertEqual(views.first?.session.id, sessionID.uuidString.lowercased())
        XCTAssertEqual(views.first?.session.sampledForError, true)
        XCTAssertEqual(views.first?.dd.configuration?.sessionSampleRate, 0)
    }

}
