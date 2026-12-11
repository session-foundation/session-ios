// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import GRDB
import SessionUtilitiesKit

/// Adds an index matching the poller's cursor lookup (`SnodeReceivedMessageInfo.lastNotExpiredRequest`)
///
/// Without table statistics SQLite plans that lookup on the `wasDeletedOrInvalid` index, which matches almost every row (and
/// also yields rows in `rowid` order, so it looks like it avoids a sort). The lookup then walks the table newest-first until a row
/// matches, which is the whole table whenever a namespace or snode has no live row. It runs for every namespace on every poll,
/// and again inside the poll's write transaction, and after the app resumes from suspension each walk reads and decrypts every
/// page from disk (seconds per poll on older devices with a large table). With this index the lookup only touches the matching
/// rows
enum _055_AddSnodeReceivedMessageInfoLookupIndex: Migration {
    static let identifier: String = "AddSnodeReceivedMessageInfoLookupIndex"
    static let minExpectedRunDuration: TimeInterval = 0.1
    static var createdTables: [(FetchableRecord & TableRecord).Type] = []

    static func migrate(_ db: ObservingDatabase, using dependencies: Dependencies) throws {
        try db.execute(sql: """
            CREATE INDEX snodeReceivedMessageInfo_on_lookup ON snodeReceivedMessageInfo(
                swarmPublicKey, snodeAddress, namespace, wasDeletedOrInvalid, expirationDateMs
            )
        """)

        MigrationExecution.updateProgress(1)
    }
}
