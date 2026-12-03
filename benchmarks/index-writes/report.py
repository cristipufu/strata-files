"""Read reports without running the workload. Run directly to compare two saved measurements."""
import argparse
import json
import math
from pathlib import Path
import statistics
import sys
from accounting import evaluate
from sustained import summary as sustained_summary

PURPOSES = {"metadataBytes": "metadata", "editCheckpointBytes": "edits + checkpoint", "baseCheckpointBytes": "base + checkpoint",
            "foldBytes": "cleanup", "schemaBytes": "schema", "rollbackBytes": "rollback", "unclassifiedBytes": "unclassified"}


def median(values):
    return statistics.median(values)


def p95(values):
    ordered = sorted(values)
    return ordered[math.ceil(0.95 * len(ordered)) - 1]


def metrics(trial):
    samples = trial["checkpoints"]
    quarter = max(1, len(samples) // 4)
    checkpoint_writes = [sample["index"]["physicalBytes"] for sample in samples]
    changed = sum(sum(row["changes"].values()) for row in samples)
    operations = sum(row["operations"] for row in samples)
    total = trial["total"]
    physical = total["index"]["physicalBytes"]
    writer = total["writer"]["physicalBytes"]
    return {
        "items": changed, "operations": operations, "perOperation": physical / operations if operations else None,
        "content": sum(s["contentBytes"] for s in samples), "writer": writer, "index": physical,
        "perItem": physical / changed if changed else None, "ratio": physical / writer if writer else None,
        "db": total["sqlite"]["databaseBytes"], "journal": total["sqlite"]["journalBytes"], "wal": total["sqlite"]["walBytes"],
        "fold": trial["fold"]["index"]["physicalBytes"], "p95": p95(checkpoint_writes), "peak": max(checkpoint_writes),
        "early": statistics.mean(checkpoint_writes[:quarter]), "late": statistics.mean(checkpoint_writes[-quarter:]),
        "indexCPUms": total["index"]["cpuNanoseconds"] / 1e6,
    }


def summarize(report):
    grouped = {}
    for trial in report["trials"]:
        grouped.setdefault(trial["operation"], []).append(metrics(trial))
    def aggregate(key, rows):
        values = [row[key] for row in rows]
        if any(value is None for value in values):
            return None
        return max(values) if key == "peak" else median(values)
    return {op: {key: aggregate(key, rows) for key in rows[0]} for op, rows in grouped.items()}


def outliers(report, limit):
    rows = []
    for trial in report["trials"]:
        samples = trial["checkpoints"]
        typical = median(s["index"]["physicalBytes"] for s in samples)
        for sample in samples:
            excess = sample["index"]["physicalBytes"] - typical
            if excess > 0:
                rows.append((excess, trial["operation"], trial["trial"], sample))
    rows.sort(key=lambda row: row[0], reverse=True)
    if limit and rows:
        print("\nLargest individual saves above the median for that operation and trial:")
        for excess, operation, repetition, sample in rows[:limit]:
            sqlite = sample["sqlite"]
            print(f'  {operation}, trial {repetition}, checkpoint {sample["number"]}: '
                  f'{sample["index"]["physicalBytes"]/1024:.1f} KiB physical (+{excess/1024:.1f}), '
                  f'{sqlite["databaseBytes"]/1024:.1f} KiB database, {sqlite["journalBytes"]/1024:.1f} KiB rollback journal, '
                  f'{sum(sample["changes"].values())} changed items')
            if "sqlTransactions" in sample:
                print("    SQLCipher/process KiB by transaction:", explain_transactions(sample))

def explain_transactions(scope):
    if "sqlTransactions" not in scope:
        return ""
    sql, physical = scope["sqlTransactions"], scope["physicalDuringTransactions"]
    parts = [f'{label} {sql[key]/1024:.1f}/{physical[key]/1024:.1f}'
             for key, label in PURPOSES.items() if sql[key] or physical[key]]
    outside = scope["index"]["physicalBytes"] - sum(physical.values())
    if outside:
        parts.append(f'outside transaction 0/{outside/1024:.1f}')
    return ", ".join(parts) or "zero"


def show(report, top=5):
    if "sustained" in report:
        print(sustained_summary(report["sustained"]))
        if "profile" in report["sustained"]:
            profile = report["sustained"]["profile"]
            print("  All mixed checkpoints and cleanup, SQLCipher/process KiB by transaction:", explain_transactions(profile["total"]))
    if "accounting" in report:
        audit = report["accounting"]
        print(f'Accounting findings: {len(audit["findings"])}. Standard per-operation budgets applied: {audit["standardOperationBudgetsApplied"]}.')
        for finding in audit["findings"]:
            print(" ", finding["operation"], finding["rule"], {k: v for k, v in finding.items() if k not in ("operation", "rule")})
    print("Medians across trials. Bytes per changed item include final cleanup. KiB = 1,024 bytes.")
    print("Writer and index columns use macOS physical write counters. DB and journal columns count bytes submitted by SQLCipher.")
    print("Operation           Ops  Changes  Payload KiB  Writer KiB  Index KiB   KiB/op  KiB/item  Index/writer   DB KiB  Journal KiB  Fold KiB  p95 save KiB")
    ranked = sorted(summarize(report).items(), key=lambda entry: (entry[1]["perOperation"] or 0, entry[0]), reverse=True)
    for op, m in ranked:
        cost = "—" if m["perItem"] is None else f'{m["perItem"]/1024:.2f}'
        per_op = "—" if m["perOperation"] is None else f'{m["perOperation"]/1024:.2f}'
        ratio = "—" if m["ratio"] is None else f'{m["ratio"]:.2f}x'
        print(f'{op:16} {m["operations"]:6.0f} {m["items"]:8.0f} {m["content"]/1024:12.1f} {m["writer"]/1024:11.1f} '
              f'{m["index"]/1024:10.1f} {per_op:>8} {cost:>9} {ratio:>13} {m["db"]/1024:8.1f} '
              f'{m["journal"]/1024:12.1f} {m["fold"]/1024:9.1f} {m["p95"]/1024:13.1f}')
    outliers(report, top)
    if report["workload"]["rounds"] >= 4:
        print("\nMean KiB per checkpoint in the first and last quarter, excluding final cleanup:")
        for op, m in sorted(ranked, key=lambda row: row[1]["late"] - row[1]["early"], reverse=True):
            print(f'  {op:16} {m["early"]/1024:8.1f} -> {m["late"]/1024:8.1f}')
    if any(entry["wal"] for _, entry in ranked):
        print("WAL KiB per trial:", ", ".join(f'{op} {entry["wal"]/1024:.1f}' for op, entry in ranked))
    for trial in report["trials"]:
        for sample in trial["checkpoints"]:
            if "columns" in sample:
                details = sample["columns"]
                fields = ", ".join(f'{f["name"]} {f["differingBytes"]} B' for f in details["fields"])
                print(f'{trial["operation"]} trial {trial["trial"]}, checkpoint {sample["number"]}: '
                      f'{details["changedEntryIDs"]} index IDs, {details["differingBytes"]} changed column bytes'
                      + (f' ({fields})' if fields else ''))
                if "sqlTransactions" in sample:
                    print("  SQLCipher/process KiB by transaction:", explain_transactions(sample))
                if "databasePages" in sample:
                    pages = sample["databasePages"]
                    owners = ", ".join(f"{name} {count}" for name, count in sorted(pages["pagesByOwner"].items()))
                    print(f'  Changed main-file page images: {pages["changedPages"]} × {pages["pageBytes"]} bytes' + (f' ({owners})' if owners else ''))


def compare(baseline, candidate, tolerance=None):
    if baseline["schema"] != candidate["schema"] or baseline["workload"] != candidate["workload"]:
        raise ValueError("Report schema or workload differs. Use identical operations, checkpoints, batch, payload, index size and sync policy.")
    if ("sustained" in baseline) != ("sustained" in candidate):
        raise ValueError("Use the same benchmark scope for both runs")
    for field in ("hardwareModel", "macOS", "machine"):
        first, second = (report.get("provenance", {}).get(field) for report in (baseline, candidate))
        if tolerance is not None and (not first or not second):
            raise ValueError(f"A gated comparison requires recorded {field} in both reports")
        if first and second and first != second:
            if tolerance is not None:
                raise ValueError(f"A gated comparison requires matching {field}")
            print(f"Host {field} differs ({first} / {second}). Hardware and OS effects are included in this comparison.", file=sys.stderr)
    if "sustained" in baseline:
        for field in ("checkpoints", "repositories", "physicalLimitBytes", "logicalLimitBytes"):
            if baseline["sustained"][field] != candidate["sustained"][field]:
                raise ValueError("Sustained workload or write budgets differ")
        print("Baseline:", sustained_summary(baseline["sustained"]))
        print("Candidate:", sustained_summary(candidate["sustained"]))
    a, b = summarize(baseline), summarize(candidate)
    if a.keys() != b.keys():
        raise ValueError("Reports cover different operations")
    if tolerance is not None:
        schedules = [sorted((trial["operation"], trial["trial"]) for trial in r["trials"]) for r in (baseline, candidate)]
        if schedules[0] != schedules[1]:
            raise ValueError("A gated comparison requires matching repetition counts")
        if "accounting" not in baseline or "accounting" not in candidate:
            raise ValueError("A gated comparison requires reports with transaction accounting")
    print("Median index physical writes per trial, including cleanup. Largest increase first.")
    print("Operation         Baseline KiB  Candidate KiB  Change KiB    Change    DB Δ KiB  Journal Δ KiB  Fold Δ KiB  Index CPU Δ ms")
    for op in sorted(a, key=lambda x: b[x]["index"] - a[x]["index"], reverse=True):
        old, new = a[op]["index"], b[op]["index"]
        percent = f"{100 * (new-old)/old:+.1f}%" if old else "—"
        db, journal, fold = ((b[op][key] - a[op][key]) / 1024 for key in ("db", "journal", "fold"))
        print(f"{op:16} {old/1024:13.1f} {new/1024:14.1f} {(new-old)/1024:+11.1f} {percent:>9} "
              f"{db:+11.1f} {journal:+14.1f} {fold:+11.1f} {b[op]['indexCPUms']-a[op]['indexCPUms']:+15.1f}")
    if tolerance is None:
        return True
    passed = not candidate["accounting"]["findings"] and candidate.get("sustained", {}).get("withinBudget", True)
    for op in a:
        for key in ("index", "late", "p95", "peak"):
            if b[op][key] > a[op][key] * (1 + tolerance / 100):
                print(f'FAIL {op} {key}: {b[op][key]/1024:.1f} KiB exceeds baseline {a[op][key]/1024:.1f} KiB + {tolerance:g}%')
                passed = False
    return passed


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("candidate", type=Path, nargs="?")
    parser.add_argument("--top", type=int, default=5, help="number of individual outlier checkpoints to show")
    parser.add_argument("--max-regression-percent", type=float, help="fail a matched comparison on increases above this tolerance")
    parser.add_argument("--check", action="store_true", help="evaluate one saved run against the current accounting rules and budgets")
    args = parser.parse_args()
    if args.max_regression_percent is not None and (not args.candidate or not math.isfinite(args.max_regression_percent) or args.max_regression_percent < 0):
        parser.error("--max-regression-percent needs two reports and a finite nonnegative percentage")
    if args.check and args.candidate:
        parser.error("--check takes one report")
    try:
        baseline = json.loads(args.baseline.read_text())
        if args.candidate:
            if not compare(baseline, json.loads(args.candidate.read_text()), args.max_regression_percent):
                sys.exit(2)
        else:
            if args.check:
                if baseline.get("schema") != 2 or ("sustained" in baseline and "profile" not in baseline["sustained"]):
                    raise ValueError("This report lacks the current transaction measurements")
                baseline["accounting"] = evaluate(baseline)
            show(baseline, max(0, args.top))
            if args.check and (baseline["accounting"]["findings"] or not baseline.get("sustained", {}).get("withinBudget", True)):
                sys.exit(2)
    except (OSError, ValueError, TypeError, KeyError, IndexError) as error:
        sys.exit(f"Could not read the benchmark report: {error}")
