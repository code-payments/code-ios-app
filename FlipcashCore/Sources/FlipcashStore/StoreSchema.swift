//
//  StoreSchema.swift
//  FlipcashStore
//

public import SQLite

/// The version this build writes for every store unit, and how each unit reaches it.
///
/// Every unit starts at version 1, its shape at the v71 baseline. A cache unit changes by bumping
/// its `version`, which drops and recreates only that unit's tables. A durable unit changes by
/// appending a ``Step`` and updating its `create` to the same shape; a shipped step is never edited or removed.
nonisolated public struct StoreSchema: Sendable {

    /// One change to a durable unit, taking it from `version - 1` to `version`.
    public struct Step: Sendable {

        /// What a step costs to run, which decides whether an extension may run it.
        public enum Kind: Sendable {
            /// DDL that visits no rows, so its cost doesn't depend on the store's size.
            case schema
            /// Visits rows: an index, a backfill, or a table copy. Only the app runs it.
            case scansRows
        }

        /// The unit version this step produces.
        public let version: Int

        /// Whether the step visits rows.
        public let kind: Kind

        /// The oldest unit version whose code still reads and writes this step's shape correctly.
        public let compatible: Int

        let run: @Sendable (Connection) throws -> Void

        /// A step producing `version`, run on a connection already inside the bootstrap transaction.
        public init(
            _ version: Int,
            kind: Kind,
            compatible: Int,
            run: @escaping @Sendable (Connection) throws -> Void
        ) {
            self.version = version
            self.kind = kind
            self.compatible = compatible
            self.run = run
        }
    }

    /// A unit whose rows exist only on this device, so its shape changes by steps that keep them.
    public struct DurableUnit: Sendable {

        /// The unit this entry versions.
        public let unit: StoreUnit

        /// Every step after version 1, in version order.
        public let steps: [Step]

        /// The version this build writes.
        public var version: Int {
            steps.last?.version ?? 1
        }

        // Builds the unit at `version` without replaying `steps`, so a step that fails on this device
        // still leaves a fresh, scratch or rebuilt unit that opens.
        let create: @Sendable (Connection) throws -> Void

        /// A durable entry for `unit` whose `steps` move an existing unit and whose `create` makes it from nothing at the shape they end on.
        public init(_ unit: StoreUnit, steps: [Step], create: @escaping @Sendable (Connection) throws -> Void) {
            assert(unit.kind == .durable, "\(unit) is not a durable unit")
            assert(
                steps.map(\.version) == Array((2..<(2 + steps.count))),
                "\(unit)'s steps must run 2, 3, ... with no gaps"
            )
            assert(steps.allSatisfy { $0.compatible <= $0.version }, "a step can't be compatible with a later version")
            self.unit = unit
            self.steps = steps
            self.create = create
        }

        /// A durable entry for `unit` at its version 1 baseline, with no steps.
        public static func baseline(_ unit: StoreUnit) -> DurableUnit {
            DurableUnit(unit, steps: []) { try StoreSchema.createBaseline(unit, in: $0) }
        }

        /// The `compatible` value a unit at `version` records.
        func compatible(at version: Int) -> Int {
            steps.lazy.filter { $0.version <= version }.map(\.compatible).max() ?? 1
        }

        /// The steps that take the unit from `recorded` to this build's version.
        func steps(after recorded: Int) -> ArraySlice<Step> {
            steps.drop { $0.version <= recorded }
        }
    }

    /// A unit the server refills, so a shape change drops and recreates it.
    public struct CacheUnit: Sendable {

        /// The unit this entry versions.
        public let unit: StoreUnit

        /// The version this build writes. Bump it whenever `create` or the encoding of a stored value changes.
        public let version: Int

        let create: @Sendable (Connection) throws -> Void

        /// A cache entry for `unit` at `version`, whose tables `create` makes on a connection already in a transaction.
        public init(_ unit: StoreUnit, version: Int, create: @escaping @Sendable (Connection) throws -> Void) {
            assert(unit.kind == .cache, "\(unit) is not a cache unit")
            self.unit = unit
            self.version = version
            self.create = create
        }

        /// A cache entry for `unit` at `version`, created by its version 1 baseline function.
        public static func baseline(_ unit: StoreUnit, version: Int = 1) -> CacheUnit {
            CacheUnit(unit, version: version) { try StoreSchema.createBaseline(unit, in: $0) }
        }
    }

    /// The durable units, each with its steps.
    public let durable: [DurableUnit]

    /// The cache units, each with its version and create function.
    public let cache: [CacheUnit]

    /// A registry holding exactly one entry for every ``StoreUnit``.
    public init(durable: [DurableUnit], cache: [CacheUnit]) {
        assert(
            (durable.map(\.unit) + cache.map(\.unit)).sorted { $0.rawValue < $1.rawValue }
                == StoreUnit.allCases.sorted { $0.rawValue < $1.rawValue },
            "the registry must list every unit exactly once"
        )
        self.durable = durable
        self.cache = cache
    }

    /// The version `unit` is at in this build.
    public func version(of unit: StoreUnit) -> Int {
        if let entry = durable.first(where: { $0.unit == unit }) {
            return entry.version
        }
        return cache.first { $0.unit == unit }?.version ?? 1
    }

    /// The registry this build ships.
    public static let current = StoreSchema(
        durable: [
            DurableUnit(.chat, steps: [
                // Older code writes members without the column, which reads NULL: an unknown unreadSeq.
                Step(2, kind: .schema, compatible: 1) { try addReadPointerUnreadSeq(in: $0) },
            ]) { writer in
                try createBaseline(.chat, in: writer)
                try addReadPointerUnreadSeq(in: writer)
            },
            .baseline(.groupKeys),
            .baseline(.contacts),
        ],
        cache: [
            .baseline(.activity, version: 2),
            .baseline(.rates),
            .baseline(.balance),
            .baseline(.mint),
            .baseline(.limits),
            .baseline(.verifiedReserve),
            .baseline(.profile),
            .baseline(.userProfile),
            .baseline(.userFlags),
            .baseline(.blocklist),
            .baseline(.flipcashContact),
            .baseline(.paymentRequest, version: 2),
        ]
    )
}
