import Foundation
import C5hCore

public extension UsageFetcher {
    /// Builds a fetcher wired to the GRDB repositories. Shared by the app and
    /// the background helper so every save path stores the same snapshot rows,
    /// windows and screen-reading reconciliation (`UsageFetcher.reconciled`).
    static func make(
        usageSnapshotRepository: any UsageSnapshotRepository,
        actual5hRepository: any ActualWindow5hRepository,
        actual7dRepository: any ActualWindow7dRepository
    ) -> UsageFetcher {
        UsageFetcher(
            persistSnapshot: { snapshot in
                try await usageSnapshotRepository.create(snapshot)
            },
            upsertActualWindow5h: { window, tolerance in
                try await actual5hRepository.upsertByEndAt(window, tolerance: tolerance)
            },
            upsertActualWindow7d: { window, tolerance in
                try await actual7dRepository.upsertByEndAt(window, tolerance: tolerance)
            },
            latestSnapshot: { providerID, accountKey in
                try await usageSnapshotRepository.fetchLatest(providerID: providerID, accountKey: accountKey)
            }
        )
    }
}
