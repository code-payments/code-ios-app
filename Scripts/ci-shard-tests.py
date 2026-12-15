#!/usr/bin/env python3
"""
Discovers Swift Testing suites directly from a compiled test bundle Mach-O
binary (in ~1 s, without booting a simulator) and deterministically partitions
them into balanced shards using Longest Processing Time first (LPT) bin packing.

Usage:
  Scripts/ci-shard-tests.py --binary <path-to-FlipcashTests-macho> \
      --target FlipcashTests --shard 1 --total-shards 4 [--output shard.txt]

  Scripts/ci-shard-tests.py --binary <path-to-FlipcashTests-macho> \
      --target FlipcashTests --total-shards 4 --verify
"""

import argparse
from collections import Counter
import os
import re
import subprocess
import sys

# Measured wall-clock seconds on GitHub Actions macos-15 (3-core) for the
# heaviest suites so LPT bin-packing never puts two 40-70s suites on the same
# shard. Any suite not listed falls back to a weight proportional to its
# compiled @Test record count.
SUITE_WEIGHTS = {
    "GroupMoneyShellSpecTests": 68.0,
    "ChatPaymentRequestFillInTests": 46.0,
    "TrayQueueSheetTests": 43.0,
    "CollectionFundingExecutorTests": 21.0,
    "PaymentRequestCollectionFundingTests": 17.0,
    "ChatCashBillCatchUpTests": 14.0,
    "Regression_6ae1d31": 12.0,
    "GalleryScannerTests": 12.0,
    "ComposerClearOnSendTests": 11.0,
    "TypingHandoffLayoutTests": 10.5,
    "ChatReplyReturnTests": 8.0,
    "ChatViewControllerRenderingTests": 7.6,
    "ConversationControllerTests": 6.5,
    "StoreOpenerTests": 6.4,
    "AccessKeyBackupCoordinatorTests": 6.2,
    "Regression_6ac83e3": 6.0,
    "ChatSendScrollTests": 5.8,
    "AttachPanelPlacementTests": 5.7,
    "PaymentRequestReadsRacingForgetTests": 5.4,
    "MarketCapCurveChartFrameTests": 5.3,
    "ExtensionStoreWritesTests": 5.0,
    "ChatArchiveServerTests": 4.9,
    "ChatViewControllerReadReportingTests": 4.8,
    "SendAmountViewModelTests": 4.5,
    "CodeScanSweepTests": 4.5,
    "ChatReceiptHandoffLayoutTests": 4.4,
    "GroupMoneyInviteSpecTests": 4.3,
    "ChatTranscriptDiffFuzzTests": 4.2,
    "ConversationPaymentRequestFirstPaintTests": 4.0,
    "ConversationOfflineCacheRoundTripTests": 4.0,
}

# Opt-in suites that skip themselves unless their env var is set (run in
# dedicated workflows like large-text.yml, not in general unit test shards).
DEFAULT_EXCLUDES = set()


def discover_suites(binary_path: str, module_name: str) -> Counter:
    """Returns a Counter mapping top-level suite (or free test) identifier -> test count."""
    if not os.path.isfile(binary_path):
        sys.exit(f"error: test binary not found: {binary_path}")

    nm_out = subprocess.check_output(["nm", "-j", binary_path], text=True, errors="replace")
    prefix = f"_$s{len(module_name)}{module_name}"

    def demangle(symbols: list[str]) -> list[str]:
        if not symbols:
            return []
        return subprocess.check_output(
            ["xcrun", "swift-demangle"],
            input="\n".join(symbols),
            text=True,
        ).splitlines()

    # Swift Testing emits a static `testContentRecord` (`...vpZ`) for every
    # @Test and @Suite declaration in the module.
    candidates = [
        line for line in nm_out.splitlines()
        if line.startswith(prefix) and line.endswith("vpZ")
    ]
    records = [line for line in demangle(candidates) if "testContentRecord" in line]

    if not records:
        # Fallback to Swift Testing generator functions if symbol layout changes.
        records = demangle([
            line
            for line in nm_out.splitlines()
            if "4TestfMp_25generator" in line
            and line.startswith(prefix)
            and line.endswith("7Testing4TestVyYaYbFZ")
        ])

    if not records:
        sys.exit(f"error: discovered 0 Swift Testing symbols in {binary_path} for module {module_name}")

    suites: Counter = Counter()
    suite_pat = re.compile(rf"\b{re.escape(module_name)}\.([A-Za-z_][A-Za-z0-9_]*)\.")
    free_fn_pat = re.compile(rf"\b{re.escape(module_name)}\.\(\$.*?_([A-Za-z_][A-Za-z0-9_]*)4TestfMp_")
    unmatched = []

    for line in records:
        if not line.strip():
            continue
        m = suite_pat.search(line)
        if m:
            suites[m.group(1)] += 1
            continue
        m_free = free_fn_pat.search(line)
        if m_free:
            suites[f"{m_free.group(1)}()"] += 1
            continue
        unmatched.append(line)

    if unmatched:
        sample = "\n  ".join(unmatched[:5])
        sys.exit(
            f"error: {len(unmatched)} Swift Testing symbol(s) could not be mapped to a suite:\n  {sample}"
        )

    return suites


def suite_weight(suite_name: str, test_count: int) -> float:
    if suite_name in SUITE_WEIGHTS:
        return SUITE_WEIGHTS[suite_name]
    # Baseline ~0.08 s per test record + small per-suite overhead
    return 0.15 + test_count * 0.08


def partition_shards(suites: Counter, total_shards: int, extra_loads: dict | None = None):
    """Partitions suites into `total_shards` buckets via deterministic LPT."""
    if total_shards < 1:
        sys.exit("error: --total-shards must be >= 1")

    items = [
        (suite_weight(name, count), name, count)
        for name, count in suites.items()
        if name not in DEFAULT_EXCLUDES
    ]
    # Deterministic descending weight, tie-broken alphabetically by suite name
    items.sort(key=lambda x: (-x[0], x[1]))

    buckets = [[] for _ in range(total_shards)]
    loads = [0.0] * total_shards
    counts = [0] * total_shards

    for shard_num, extra in (extra_loads or {}).items():
        if 1 <= shard_num <= total_shards:
            loads[shard_num - 1] += extra

    for weight, name, count in items:
        idx = min(range(total_shards), key=lambda i: (loads[i], len(buckets[i]), i))
        buckets[idx].append(name)
        loads[idx] += weight
        counts[idx] += count

    for b in buckets:
        b.sort()

    return buckets, loads, counts


def main():
    parser = argparse.ArgumentParser(description="Balance Swift Testing suites across CI shards.")
    parser.add_argument("--binary", required=True, help="Path to compiled test Mach-O binary")
    parser.add_argument("--target", default="FlipcashTests", help="Test target/module name")
    parser.add_argument("--shard", type=int, help="1-based shard index to emit")
    parser.add_argument("--total-shards", type=int, required=True, help="Total number of shards")
    parser.add_argument(
        "--extra-load",
        action="append",
        default=[],
        help="Reserve weight on a 1-based shard (format: SHARD=SECONDS, e.g. 1=18 for FlipcashCoreTests)",
    )
    parser.add_argument("--output", help="Write newline-delimited Target/Suite IDs to this file")
    parser.add_argument(
        "--output-dir",
        help="Write all shards (shard-1.txt .. shard-N.txt) into this directory in a single pass",
    )
    parser.add_argument("--verify", action="store_true", help="Verify complete, disjoint partition")
    args = parser.parse_args()

    extra_loads = {}
    for spec in args.extra_load:
        try:
            s_idx, s_val = spec.split("=", 1)
            extra_loads[int(s_idx)] = float(s_val)
        except ValueError:
            sys.exit(f"error: invalid --extra-load '{spec}' (expected SHARD=SECONDS)")

    suites = discover_suites(args.binary, args.target)
    buckets, loads, counts = partition_shards(suites, args.total_shards, extra_loads=extra_loads)

    if args.verify:
        seen = set()
        for i, b in enumerate(buckets):
            overlap = seen.intersection(b)
            if overlap:
                sys.exit(f"error: duplicate suites across shards: {sorted(overlap)[:5]}")
            seen.update(b)
            print(f"Shard {i + 1}/{args.total_shards}: {len(b):3d} suites, {counts[i]:4d} records, est_weight={loads[i]:6.1f}s")
        expected = set(suites.keys()) - DEFAULT_EXCLUDES
        missing = expected - seen
        if missing:
            sys.exit(f"error: missing suites from partition: {sorted(missing)[:5]}")
        print(f"Verified complete disjoint partition: {len(seen)} suites, {sum(counts)} records across {args.total_shards} shards.")
        return

    if args.output_dir:
        os.makedirs(args.output_dir, exist_ok=True)
        for idx, bucket in enumerate(buckets):
            identifiers = [f"{args.target}/{name}" for name in bucket]
            out_path = os.path.join(args.output_dir, f"shard-{idx + 1}.txt")
            with open(out_path, "w") as f:
                f.write("\n".join(identifiers) + "\n")
            print(
                f"Shard {idx + 1}/{args.total_shards}: {len(identifiers):3d} suites, "
                f"{counts[idx]:4d} records, est_weight={loads[idx]:5.1f}s -> {out_path}",
                file=sys.stderr,
            )
        return

    if args.shard is None or not (1 <= args.shard <= args.total_shards):
        sys.exit(f"error: --shard must be between 1 and {args.total_shards}")

    idx = args.shard - 1
    identifiers = [f"{args.target}/{name}" for name in buckets[idx]]

    summary = (
        f"Shard {args.shard}/{args.total_shards}: {len(identifiers)} suites, "
        f"{counts[idx]} records, est_weight={loads[idx]:.1f}s "
        f"(all shards: {', '.join(f'{w:.1f}s' for w in loads)})"
    )
    print(summary, file=sys.stderr)

    content = "\n".join(identifiers) + "\n"
    if args.output:
        with open(args.output, "w") as f:
            f.write(content)
    else:
        sys.stdout.write(content)


if __name__ == "__main__":
    main()
