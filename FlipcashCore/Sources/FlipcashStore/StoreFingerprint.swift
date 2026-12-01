//
//  StoreFingerprint.swift
//  FlipcashStore
//

import Foundation
public import SQLite

/// Describes a unit's table shapes as deterministic text, one fact per line, read from SQLite's schema pragmas and never from rows.
nonisolated public enum StoreFingerprint {

    // The pragmas can't see CHECK constraints, a column's own COLLATE, AUTOINCREMENT, a generated
    // column's expression, a partial index's WHERE or an index expression, so a test fails if the
    // schema ever uses one.

    /// Returns the fingerprint of `unit`'s tables in the `main` schema of `connection`.
    public static func read(_ unit: StoreUnit, from connection: Connection) throws -> String {
        try read(tables: unit.tables, from: connection)
    }

    /// Returns the fingerprint of `tables` in the `main` schema of `connection`, recording a table that doesn't exist as missing.
    public static func read(tables: [String], from connection: Connection) throws -> String {
        var lines: [String] = []
        for table in tables.sorted() {
            lines += try describe(table: table, in: connection)
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Tables -

    private static func describe(table: String, in connection: Connection) throws -> [String] {
        let listed = try rows(
            in: connection,
            "SELECT type, wr, strict FROM pragma_table_list WHERE schema = 'main' AND name = ?",
            table
        )
        guard let shape = listed.first else {
            return ["table \(table) missing"]
        }

        var lines = ["table \(table) type=\(text(shape[0])) wr=\(text(shape[1])) strict=\(text(shape[2]))"]

        let columns = try rows(
            in: connection,
            #"SELECT name, type, "notnull", pk, hidden, dflt_value FROM pragma_table_xinfo(?, 'main') ORDER BY cid"#,
            table
        )
        for column in columns {
            lines.append(
                "  column \(text(column[0])) type=\(text(column[1])) notnull=\(text(column[2])) pk=\(text(column[3])) hidden=\(text(column[4])) default=\(text(column[5]))"
            )
        }

        lines += try describeIndexes(of: table, in: connection)
        lines += try describeForeignKeys(of: table, in: connection)
        return lines
    }

    // MARK: - Indexes -

    private static func describeIndexes(of table: String, in connection: Connection) throws -> [String] {
        let indexes = try rows(
            in: connection,
            #"SELECT name, "unique", origin, partial FROM pragma_index_list(?, 'main') ORDER BY name"#,
            table
        )

        var lines: [String] = []
        for index in indexes {
            let name = text(index[0])
            lines.append("  index \(name) unique=\(text(index[1])) origin=\(text(index[2])) partial=\(text(index[3]))")

            // Key columns only: SQLite derives the auxiliary columns from the table's columns and primary
            // key, so listing them would repeat every column line.
            let columns = try rows(
                in: connection,
                #"SELECT cid, name, "desc", coll FROM pragma_index_xinfo(?, 'main') WHERE "key" = 1 ORDER BY seqno"#,
                name
            )
            for column in columns {
                lines.append(
                    "    on \(indexColumnName(cid: column[0], name: column[1])) desc=\(text(column[2])) coll=\(text(column[3]))"
                )
            }
        }
        return lines
    }

    /// `index_xinfo` names no column for the rowid (`cid` -1) or an expression (`cid` -2).
    private static func indexColumnName(cid: Binding?, name: Binding?) -> String {
        if let name {
            return text(name)
        }
        return (cid as? Int64) == -1 ? "<rowid>" : "<expression>"
    }

    // MARK: - Foreign keys -

    private static func describeForeignKeys(of table: String, in connection: Connection) throws -> [String] {
        let references = try rows(
            in: connection,
            #"SELECT id, "table", "from", "to", on_update, on_delete, "match" FROM pragma_foreign_key_list(?, 'main') ORDER BY id, seq"#,
            table
        )

        // One line per constraint, so a composite key keeps its column pairs together in `seq` order.
        var constraints: [Int64: (columns: [String], tail: String)] = [:]
        for row in references {
            let id = row[0] as? Int64 ?? -1
            let pair = "\(text(row[2]))->\(text(row[3]))"
            let tail = "on_update=\(text(row[4])) on_delete=\(text(row[5])) match=\(text(row[6]))"
            constraints[id, default: (columns: [], tail: "references \(text(row[1])) \(tail)")].columns.append(pair)
        }

        return constraints.values
            .map { "  foreign-key \($0.columns.joined(separator: ",")) \($0.tail)" }
            .sorted()
    }

    // MARK: - Reading -

    private static func rows(in connection: Connection, _ sql: String, _ argument: String) throws -> [[Binding?]] {
        let statement = try connection.prepare(sql, argument)
        var rows: [[Binding?]] = []
        while let row = try statement.failableNext() {
            rows.append(row)
        }
        return rows
    }

    private static func text(_ value: Binding?) -> String {
        switch value {
        case nil:
            return "<null>"
        case let value as String:
            return value
        case let value as Int64:
            return String(value)
        case let value?:
            return String(describing: value)
        }
    }
}
