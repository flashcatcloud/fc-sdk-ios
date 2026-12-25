/*
 * Unless explicitly stated otherwise all files in this repository are licensed under the Apache License Version 2.0.
 * This product includes software developed at Datadog (https://www.datadoghq.com/).
 * Copyright 2019-Present Datadog, Inc.
 */

import Foundation
import DatadogInternal

internal protocol AnonymousIdentifierManaging {
    func manageAnonymousIdentifier(shouldTrack: Bool)
}

internal class AnonymousIdentifierManager: AnonymousIdentifierManaging {
    private let featureScope: FeatureScope
    private let uuidGenerator: RUMUUIDGenerator

    init(
        featureScope: FeatureScope,
        uuidGenerator: RUMUUIDGenerator
    ) {
        self.featureScope = featureScope
        self.uuidGenerator = uuidGenerator
    }

    /// The longest time to wait for the stored identifier.
    internal static let readTimeout: TimeInterval = 0.1

    func manageAnonymousIdentifier(shouldTrack: Bool) {
        if shouldTrack {
            featureScope.rumDataStore.value(forKey: .anonymousId) { [weak self] (anonymousId: String?) in
                if let anonymousId {
                    self?.featureScope.set(anonymousId: anonymousId)
                } else {
                    let anonymousId = self?.uuidGenerator.generateUnique().toRUMDataFormat
                    self?.featureScope.rumDataStore.setValue(anonymousId, forKey: .anonymousId)
                    self?.featureScope.set(anonymousId: anonymousId)
                }
            }
            // RUM starts its session and the "ApplicationLaunch" view right after this returns. Wait for the
            // read above so the identifier is already in the SDK context when those first events are written;
            // otherwise a view that ends before the read completes never carries it.
            // The wait is bounded: this runs on the main thread, and the read is queued behind the batch reads and
            // writes of all features. After a timeout the identifier is set as soon as the read completes.
            // Flushing from a high priority queue raises the priority of the data store queue; a semaphore does not.
            let dataStore = featureScope.dataStore
            let read = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInteractive).async {
                dataStore.flush()
                read.signal()
            }
            _ = read.wait(timeout: .now() + Self.readTimeout)
        } else {
            featureScope.rumDataStore.removeValue(forKey: .anonymousId)
            featureScope.set(anonymousId: nil)
        }
    }
}
