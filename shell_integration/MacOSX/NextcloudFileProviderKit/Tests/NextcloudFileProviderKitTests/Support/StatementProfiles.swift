//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import GRDB
import os
import SQLite3

/// SQLite VM steps for statements executed with their original bound arguments.
final class StatementProfiles: Sendable {
    typealias Profile = (sql: String, steps: Int)
    private let statements = OSAllocatedUnfairLock(initialState: [Profile]())

    /// The test must have exclusive use of the pool so sequential reads use the same idle reader.
    static func capture(
        on connection: ((Database) -> Void) throws -> Void,
        _ operation: () throws -> Void
    ) throws -> [Profile] {
        let profiles = StatementProfiles()
        return try withExtendedLifetime(profiles) {
            var traced: OpaquePointer?
            defer {
                if let traced {
                    sqlite3_trace_v2(traced, 0, nil, nil)
                }
            }
            try connection { db in
                traced = db.sqliteConnection
                sqlite3_trace_v2(
                    db.sqliteConnection,
                    UInt32(SQLITE_TRACE_PROFILE),
                    { _, context, statement, _ in
                        if let context {
                            Unmanaged<StatementProfiles>.fromOpaque(context).takeUnretainedValue().record(OpaquePointer(statement))
                        }
                        return SQLITE_OK
                    },
                    Unmanaged.passUnretained(profiles).toOpaque()
                )
            }
            try operation()
            return profiles.statements.withLock { $0 }
        }
    }

    private func record(_ statement: OpaquePointer?) {
        guard let sql = sqlite3_expanded_sql(statement) else { return }
        defer { sqlite3_free(sql) }
        let resetCounter: Int32 = 1
        let steps = sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_VM_STEP, resetCounter)
        let profile = Profile(sql: String(cString: sql), steps: Int(steps))
        statements.withLock { $0.append(profile) }
    }
}
