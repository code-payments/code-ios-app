//
//  ChatBenchmarkReport.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

#if DEBUG && canImport(UIKit)
import UIKit
import FlipcashCore

private let logger = Logger(label: "flipcash.chat-benchmark")

/// The frame statistics and log sink the chat benchmarks share, so a scroll run and a typing run
/// report the same fields the same way.
///
/// Lines go through the unified log rather than stdout, so a run launched without Xcode attached
/// (by loupe, say) can still be read back. Every line carries `benchmark` and `phase` metadata.
public enum ChatBenchmarkReport {

    /// Logs one phase of a benchmark run with its fields as metadata.
    public static func log(benchmark: String, phase: String, _ fields: [String: String]) {
        var metadata: Logger.Metadata = ["benchmark": "\(benchmark)", "phase": "\(phase)"]
        for (key, value) in fields {
            metadata[key] = "\(value)"
        }
        logger.info("Chat benchmark phase", metadata: metadata)
    }

    /// Summarises display-link frame intervals against the screen's own frame budget.
    ///
    /// A hitch is an interval longer than 1.5 budgets.
    public static func frameStats(_ intervals: [CFTimeInterval], maximumFramesPerSecond: Int) -> [String: String] {
        guard !intervals.isEmpty else { return ["frames": "0"] }
        let sorted = intervals.sorted()
        // The device's own cadence, not a hardcoded 60Hz — the simulator and ProMotion both differ.
        let budget = 1.0 / Double(max(1, maximumFramesPerSecond))
        let overBudget = intervals.filter { $0 > budget * 1.5 }.count
        return [
            "frames": "\(intervals.count)",
            "budgetMs": milliseconds(budget),
            "p50Ms": milliseconds(sorted[sorted.count / 2]),
            "p95Ms": milliseconds(sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]),
            "maxMs": milliseconds(sorted[sorted.count - 1]),
            "hitches": "\(overBudget)",
            "hitchRate": String(format: "%.1f%%", Double(overBudget) / Double(intervals.count) * 100),
        ]
    }

    /// Formats a duration in seconds as milliseconds with two decimals.
    public static func milliseconds(_ seconds: CFTimeInterval) -> String {
        String(format: "%.2f", seconds * 1000)
    }
}
#endif
