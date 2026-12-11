#!/usr/bin/env python3
"""Create reproducible, non-overlapping FL data partitions.

Strategies:
  stratified  Every group receives an equal share of every label (IID-like).
              This is the default and matches the existing pinned evidence.
  label-skew  Each label is distributed across groups with Dirichlet-drawn
              proportions (smaller --alpha = stronger skew). Groups see
              different class mixes, so local-only training is expected to
              perform worse than federated training.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import shutil
from pathlib import Path

import numpy as np
import pandas as pd


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def label_seed(seed: int, label: object) -> int:
    suffix = int(hashlib.sha256(str(label).encode()).hexdigest()[:8], 16)
    return (seed + suffix) % (2**32)


parser = argparse.ArgumentParser()
parser.add_argument("--groups", type=int, required=True)
parser.add_argument("--seed", type=int, default=42)
parser.add_argument(
    "--partition-strategy",
    choices=["stratified", "label-skew"],
    default="stratified",
    help="stratified (default, IID-like) or label-skew (non-IID, Dirichlet).",
)
parser.add_argument(
    "--alpha",
    type=float,
    default=0.5,
    help="Dirichlet concentration for label-skew. Smaller values give stronger skew.",
)
parser.add_argument(
    "--data-root",
    type=Path,
    required=True,
    help="Workshop data workspace containing source/train.csv and partitions/",
)
parser.add_argument(
    "--partition-root",
    type=Path,
    help=(
        "Optional generated-partition output directory. "
        "The canonical source remains under --data-root/source/train.csv."
    ),
)
args = parser.parse_args()

if args.groups < 1:
    raise SystemExit("--groups must be at least 1")
if args.alpha <= 0:
    raise SystemExit("--alpha must be greater than 0")

data_root = args.data_root.resolve()
source = data_root / "source" / "train.csv"

if not source.is_file():
    raise SystemExit(
        f"Canonical source CSV not found: {source}. "
        "Run the organiser data-preparation step first."
    )

df = pd.read_csv(source)
required_columns = {"image", "label"}
missing_columns = sorted(required_columns.difference(df.columns))
if missing_columns:
    raise SystemExit(
        f"Source CSV {source} is missing required column(s): "
        f"{', '.join(missing_columns)}"
    )
if df.empty:
    raise SystemExit(f"Source CSV {source} contains no rows")
if df["image"].isna().any() or df["label"].isna().any():
    raise SystemExit(
        f"Source CSV {source} contains missing image or label values"
    )

labels = sorted(df["label"].unique().tolist())
if len(labels) < 2:
    raise SystemExit("Source dataset must contain at least two labels")

if args.partition_strategy == "stratified":
    label_counts = df["label"].value_counts()
    too_small = label_counts[label_counts < args.groups]
    if not too_small.empty:
        raise SystemExit(
            "Cannot create a stratified partition for every group; "
            f"these labels have fewer rows than groups: {too_small.to_dict()}"
        )

partitions: list[list[pd.DataFrame]] = [[] for _ in range(args.groups)]

# Single generator for label-skew proportions; labels are iterated in sorted
# order, so the draws are reproducible for a given seed.
skew_rng = np.random.default_rng(args.seed)

for label in labels:
    label_rows = df[df["label"] == label]
    indices = label_rows.index.to_numpy().copy()
    rng = np.random.default_rng(label_seed(args.seed, label))
    rng.shuffle(indices)

    if args.partition_strategy == "stratified":
        chunks = np.array_split(indices, args.groups)
    else:
        proportions = skew_rng.dirichlet(np.full(args.groups, args.alpha))
        cut_points = np.round(
            np.cumsum(proportions)[:-1] * len(indices)
        ).astype(int)
        chunks = np.split(indices, cut_points)

    for group_index, chunk in enumerate(chunks):
        partitions[group_index].append(df.loc[chunk])

empty_groups = [
    index + 1
    for index, chunks in enumerate(partitions)
    if sum(len(chunk) for chunk in chunks) == 0
]
if empty_groups:
    raise SystemExit(
        f"Partition produced empty group(s): {empty_groups}. "
        "Increase --alpha or reduce --groups."
    )

partition_root = (
    args.partition_root
    if args.partition_root is not None
    else data_root / "partitions"
)
# Never allow an output location whose cleanup could touch canonical source.
resolved_output = partition_root.resolve()
resolved_source = source.resolve()
if resolved_output == resolved_source or resolved_output in resolved_source.parents:
    raise SystemExit("Partition output must not contain the canonical source")
# Explicit candidate output must not replace existing directory contents.
# Default workshop partition regeneration retains its existing behaviour.
if args.partition_root is not None:
    if partition_root.is_symlink():
        raise SystemExit("Explicit partition output must not be a symlink")
    if partition_root.exists():
        if not partition_root.is_dir() or any(partition_root.iterdir()):
            raise SystemExit(
                "Explicit partition output must be a new or empty directory"
            )

partition_root.mkdir(parents=True, exist_ok=True)

# Remove previously generated partition directories and the manifest.
# Both patterns are accepted during the Group_* -> group_* naming migration.
# This prevents stale groups from a previous run being deployed accidentally.
for pattern in ("Group_*", "group_*"):
    for stale_group in partition_root.glob(pattern):
        if not stale_group.is_dir():
            raise SystemExit(
                f"Refusing to replace non-directory partition artifact: {stale_group}"
            )
        shutil.rmtree(stale_group)

stale_manifest = partition_root / "partition-manifest.json"
if stale_manifest.exists():
    stale_manifest.unlink()

strategy_name = (
    "stratified_non_overlapping"
    if args.partition_strategy == "stratified"
    else "label_skew_dirichlet_non_overlapping"
)

manifest = {
    "source_file": str(source),
    "source_sha256": sha256(source),
    "strategy": strategy_name,
    "seed": args.seed,
    "groups": args.groups,
    "group_id_format": "group_{NN}",
    "source_rows": len(df),
    "labels": [str(label) for label in labels],
    "partitions": {},
}
if args.partition_strategy == "label-skew":
    manifest["alpha"] = args.alpha

total_rows = 0
for index, chunks in enumerate(partitions, start=1):
    group_id = f"group_{index:02d}"
    group_dir = partition_root / group_id
    output = group_dir / "train.csv"

    group_dir.mkdir(parents=True, exist_ok=True)
    partition = pd.concat(chunks, ignore_index=True)
    partition = partition.sample(
        frac=1.0,
        random_state=args.seed + index,
    ).reset_index(drop=True)

    partition.to_csv(output, index=False)
    total_rows += len(partition)

    manifest["partitions"][group_id] = {
        "rows": len(partition),
        "label_counts": {
            str(label): int(count)
            for label, count in partition["label"].value_counts()
            .sort_index()
            .items()
        },
        "sha256": sha256(output),
    }

if total_rows != len(df):
    raise SystemExit(
        f"Partition integrity failure: {total_rows} output rows, "
        f"{len(df)} source rows"
    )

manifest_path = partition_root / "partition-manifest.json"
manifest_path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")

print(
    json.dumps(
        {
            "groups": args.groups,
            "strategy": strategy_name,
            "manifest": str(manifest_path),
            "partition_rows": {
                group_id: details["rows"]
                for group_id, details in manifest["partitions"].items()
            },
            "source_sha256": manifest["source_sha256"],
        },
        sort_keys=True,
    )
)
