import Foundation
import GRDB
import C5hCore

/// SQL building blocks for the `account_key` column (see `AccountScope`).
enum AccountKeySQL {
    /// The provider's current account: the key of its latest tagged snapshot,
    /// or NULL when none is tagged. Served by the partial index
    /// `idx_usage_snapshots_account`, so it stays a point lookup even for a
    /// provider whose snapshots are never tagged (Codex).
    static let currentAccountSelect = """
        SELECT account_key FROM usage_snapshots
        WHERE provider_id = ? AND account_key IS NOT NULL
        ORDER BY captured_at DESC LIMIT 1
        """

    static let currentAccountSubquery = "(\(currentAccountSelect))"

    /// Row predicate equivalent to `AccountScope.includes` for the provider's
    /// current account: untagged rows always match, and with no current
    /// account (COALESCE falls back to the row's own key) every row matches.
    /// Takes the provider ID as its single argument.
    static let visibleToCurrentAccount =
        "(account_key IS NULL OR account_key = COALESCE(\(currentAccountSubquery), account_key))"
}

extension QueryInterfaceRequest {
    /// Upsert candidates for a window tagged `accountKey`: rows of the same
    /// account, plus untagged rows it may adopt (the first tagged poll after
    /// the upgrade must update the legacy row, not duplicate it). An untagged
    /// window matches any row, as before tagging existed: it can only come
    /// from a provider without an identity source or a probe whose account
    /// lookup failed, which almost always means the current login. Matching
    /// only untagged rows instead would leave a stale duplicate behind every
    /// failed lookup. A probe that saw a login switch is skipped in
    /// `Usage.collect`, so it never reaches this upsert.
    func matchingAccount(ofUpsert accountKey: String?) -> Self {
        guard let accountKey else { return self }
        return filter(Column("account_key") == accountKey || Column("account_key") == nil)
    }

    /// Orders upsert candidates so a row of the window's own account wins over
    /// an untagged row with the same boundary.
    func preferringAccount(ofUpsert accountKey: String?) -> Self {
        guard accountKey != nil else { return order(Column("start_at").desc) }
        return order(sql: "account_key IS NULL, start_at DESC")
    }
}
