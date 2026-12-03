"""Reconcile each measurement within its own layer. Keep evidence for failed runs."""
import json
from pathlib import Path
import statistics


CONTROLS = {"idle", "unchanged-event", "content-only"}
FILE_BYTES = ("databaseBytes", "journalBytes", "walBytes", "otherBytes")

def delta(first, last):
    values = {key: last[key] - previous for key, previous in first.items()}
    if any(v < 0 for v in values.values()):
        raise RuntimeError("A cumulative counter moved backwards")
    return values


def counter_delta(first, last):
    return {key: delta(first[key], last[key]) for key in first}


def submitted(scope):
    return sum(scope["sqlite"][key] for key in FILE_BYTES)


def inspect_interval(scope, control):
    physical = scope["index"]["physicalBytes"]
    reasons = scope["sqlTransactions"]
    yield "SQLCipher file and transaction totals differ", submitted(scope) - sum(reasons.values())
    yield "process bytes outside traced SQL transactions", physical - sum(scope["physicalDuringTransactions"].values())
    yield "SQLCipher bytes in an unreviewed file kind", scope["sqlite"]["otherBytes"]
    for field in ("unclassifiedBytes", "rollbackBytes", "schemaBytes"):
        yield f"unexpected {field} in a successful warm run (SQLCipher)", reasons[field]
        yield f"unexpected {field} in a successful warm run (process)", scope["physicalDuringTransactions"][field]
    if control:
        yield "control produced SQLCipher writes", submitted(scope)
        yield "control produced physical index writes", physical


def audit_trial(trial):
    findings = {}
    def record(label, differences):
        for rule, difference in differences:
            if difference:
                item = findings.setdefault(rule, {"rule": rule, "firstInterval": label, "firstDifferenceBytes": difference, "intervals": 0})
                item["intervals"] += 1

    intervals = [*trial["checkpoints"], trial["fold"]]
    for index, interval in enumerate(intervals):
        name = "final cleanup" if index == len(intervals) - 1 else f"checkpoint {index + 1}"
        record(name, inspect_interval(interval, trial["operation"] in CONTROLS))
        if trial["operation"] == "cursor-only" and name != "final cleanup":
            reasons = interval["sqlTransactions"]
            record(name, [("cursor calibration wrote an additional kind of transaction", sum(reasons.values()) - reasons["metadataBytes"])])
    record("between requests", [
        ("process bytes outside measured requests",
         trial["total"]["index"]["physicalBytes"] - sum(s["index"]["physicalBytes"] for s in intervals)),
        ("SQLCipher bytes outside measured requests", submitted(trial["total"]) - sum(submitted(s) for s in intervals))
    ])
    return list(findings.values())


def sustained_intervals(samples, rounds):
    if len(samples) != rounds + 2:
        raise ValueError("Incomplete sustained checkpoint trace")
    intervals = [counter_delta(a, b) for a, b in zip(samples, samples[1:])]
    profile = {"operation": "mixed", "checkpoints": intervals[:-1], "fold": intervals[-1],
               "total": counter_delta(samples[0], samples[-1])}
    profile["findings"] = audit_trial(profile)
    return profile


def evaluate(report):
    policy = json.loads(Path(__file__).with_name("budgets.json").read_text())
    has_limits = all(report["workload"][key] == value for key, value in policy["workload"].items())
    findings = [dict(operation="mixed", **f) for f in report.get("sustained", {}).get("profile", {}).get("findings", [])]
    totals = {}
    for trial in report["trials"]:
        for finding in audit_trial(trial):
            findings.append(dict(operation=trial["operation"], trial=trial["trial"], **finding))
        if has_limits and trial["operation"] in policy["operations"]:
            limit = policy["operations"][trial["operation"]]["peakKiB"]
            peak = max(trial["checkpoints"], key=lambda sample: sample["index"]["physicalBytes"])
            actual = peak["index"]["physicalBytes"] / 1024
            if actual > limit:
                findings.append({"operation": trial["operation"], "trial": trial["trial"], "rule": "individual checkpoint budget",
                                 "checkpoint": peak["number"], "actualKiB": actual, "limitKiB": limit})
        totals.setdefault(trial["operation"], []).append(trial["total"])
    if has_limits:
        for operation, trials in totals.items():
            if operation in CONTROLS:
                continue
            if operation not in policy["operations"]:
                findings.append({"operation": operation, "rule": "standard workload has no reviewed budget"})
                continue
            limits = policy["operations"][operation]
            measurements = {"physicalKiB": [t["index"]["physicalBytes"] for t in trials], "sqlKiB": [submitted(t) for t in trials]}
            for kind, values in measurements.items():
                actual = statistics.median(values) / 1024
                if actual > limits[kind]:
                    findings.append({"operation": operation, "rule": kind + " budget", "medianKiB": actual, "limitKiB": limits[kind]})
    return {"standardOperationBudgetsApplied": has_limits,
            "operationLimitsKiB": policy["operations"] if has_limits else {},
            "findings": findings}
