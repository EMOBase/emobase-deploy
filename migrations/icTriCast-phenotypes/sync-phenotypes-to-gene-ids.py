#!/usr/bin/env python3
"""Copy iBeetle phenotype groups to new gene IDs.

This is a one-time migration for the icTriCast1.1 Tcas version.

The phenotypeservice index stores one document per gene:

    {"_id": "TC016300", "gene": "TC016300", "phenotypes": [...]}

Each nested phenotype carries its iB experiment in
``phenotypes[].dsRNA.name``.  The mapping file maps an iB to a new gene ID:

    iB_00002,658616
    iB_00003,658163

For every mapped iB, this script collects the nested phenotypes from the
existing phenotype groups and writes/merges a phenotype group document keyed
by the new gene ID.  It copies both iBeetle screen phenotypes and community
phenotypes that reference the iB.  It does not change the existing TC
documents.

On rerun, copied source phenotypes are refreshed.  Community phenotypes added
directly on the new gene page are preserved, including community phenotypes
that reference an iB.

Only Python's standard library is required.  The script reads:

* the species ``.env`` (searched upward from this file) for
  ``EMOBASE_ES_INDEX_PREFIX``;
* ``ELASTICSEARCH_HOST_PORT`` from ``--infra-dir/.env`` or the environment,
  unless ``--es`` is given.

Examples
--------
Dry-run, reading the source documents from Elasticsearch::

    ./sync-phenotypes-to-gene-ids.py \
      --infra-dir ../../../infra \
      --mapping iB_TC_icTriCast1.1.txt.gz \
      --dry-run

Dry-run without scrolling the source documents from Elasticsearch, using the
NDJSON the phenotypeservice loads (Elasticsearch is still used for the target
merge preview)::

    ./sync-phenotypes-to-gene-ids.py \
      --es http://127.0.0.1:9202 \
      --source-ndjson /path/to/iBeetle_grouped_phenotypes.ndjson \
      --mapping iB_TC_icTriCast1.1.txt.gz \
      --dry-run

Write after confirmation::

    ./sync-phenotypes-to-gene-ids.py \
      --infra-dir ../../../infra \
      --mapping iB_TC_icTriCast1.1.txt.gz

Write without confirmation (automation)::

    ./sync-phenotypes-to-gene-ids.py \
      --infra-dir ../../../infra \
      --mapping iB_TC_icTriCast1.1.txt.gz \
      --apply
"""

from __future__ import annotations

import argparse
import copy
import gzip
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import OrderedDict
from pathlib import Path
from typing import NoReturn

DEFAULT_ES_PORT = "9202"
INDEX_SUFFIX = "phenotypeservice-phenotypegroups"
DEFAULT_SCROLL = "5m"
DEFAULT_PAGE_SIZE = 1000
DEFAULT_BULK_SIZE = 500
MGET_SIZE = 1000


def info(message: str) -> None:
    print(f"[info] {message}", file=sys.stderr, flush=True)


def warn(message: str) -> None:
    print(f"[warn] {message}", file=sys.stderr, flush=True)


def fail(message: str) -> NoReturn:
    print(f"[error] {message}", file=sys.stderr, flush=True)
    raise SystemExit(1)


def read_env(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    if not path.is_file():
        return values
    for raw in path.read_text(encoding="utf-8-sig").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[7:].strip()
        if "=" not in line:
            continue
        key, value = line.split("=", 1)
        key = key.strip()
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
            value = value[1:-1]
        values[key] = value
    return values


def find_env_with(start: Path, key: str) -> tuple[Path | None, dict[str, str]]:
    """Find the nearest .env above start that contains key."""
    for directory in [start, *start.parents]:
        path = directory / ".env"
        values = read_env(path)
        if values.get(key):
            return path, values
    return None, {}


def open_text(path: Path):
    if path.suffix == ".gz":
        return gzip.open(path, "rt", encoding="utf-8-sig")
    return path.open("rt", encoding="utf-8-sig")


class Elasticsearch:
    def __init__(self, url: str):
        self.url = url.rstrip("/")

    def _request(self, method: str, path: str, body=None, content_type: str = "application/json", timeout: int = 120):
        data = None
        if body is not None:
            data = json.dumps(body, ensure_ascii=False).encode("utf-8")
        request = urllib.request.Request(self.url + path, data=data, method=method)
        request.add_header("Content-Type", content_type)
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                raw = response.read()
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode("utf-8", "replace")
            raise RuntimeError(
                f"Elasticsearch {method} {path} failed: HTTP {exc.code}: {detail[:2000]}"
            ) from exc
        except urllib.error.URLError as exc:
            raise RuntimeError(f"Elasticsearch {method} {path} failed: {exc}") from exc
        if not raw:
            return {}
        return json.loads(raw)

    def scroll_all(self, index: str, page_size: int, scroll: str = DEFAULT_SCROLL):
        index_path = urllib.parse.quote(index, safe="")
        response = self._request(
            "POST",
            f"/{index_path}/_search?scroll={urllib.parse.quote(scroll, safe='')}",
            {"size": page_size, "query": {"match_all": {}}, "sort": ["_doc"]},
        )
        scroll_id = response.get("_scroll_id")
        try:
            while True:
                hits = response.get("hits", {}).get("hits", [])
                if not hits:
                    break
                for hit in hits:
                    yield hit
                if not scroll_id:
                    break
                response = self._request(
                    "POST",
                    "/_search/scroll",
                    {"scroll": scroll, "scroll_id": scroll_id},
                )
                scroll_id = response.get("_scroll_id", scroll_id)
        finally:
            if scroll_id:
                try:
                    self._request("DELETE", "/_search/scroll", {"scroll_id": [scroll_id]})
                except Exception:
                    pass

    def mget(self, index: str, ids: list[str]) -> dict[str, dict]:
        if not ids:
            return {}
        index_path = urllib.parse.quote(index, safe="")
        response = self._request("POST", f"/{index_path}/_mget", {"ids": ids})
        found: dict[str, dict] = {}
        for doc in response.get("docs", []):
            if doc.get("found"):
                found[doc["_id"]] = doc.get("_source") or {}
        return found

    def bulk(self, index: str, documents: list[tuple[str, dict]]) -> list[dict]:
        lines: list[str] = []
        for document_id, source in documents:
            lines.append(
                json.dumps(
                    {"index": {"_index": index, "_id": document_id}},
                    ensure_ascii=False,
                    separators=(",", ":"),
                )
            )
            lines.append(
                json.dumps(source, ensure_ascii=False, separators=(",", ":"))
            )
        body = "\n".join(lines) + "\n"
        request = urllib.request.Request(
            self.url + "/_bulk",
            data=body.encode("utf-8"),
            method="POST",
        )
        request.add_header("Content-Type", "application/x-ndjson")
        try:
            with urllib.request.urlopen(request, timeout=300) as response:
                raw = response.read()
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode("utf-8", "replace")
            raise RuntimeError(
                f"Elasticsearch bulk failed: HTTP {exc.code}: {detail[:2000]}"
            ) from exc
        except urllib.error.URLError as exc:
            raise RuntimeError(f"Elasticsearch bulk failed: {exc}") from exc

        result = json.loads(raw)
        errors = []
        for item in result.get("items", []):
            operation = next(iter(item.values()))
            if operation.get("error"):
                errors.append(operation["error"])
        return errors

    def refresh(self, index: str) -> None:
        index_path = urllib.parse.quote(index, safe="")
        self._request("POST", f"/{index_path}/_refresh")


def normalize_ib(value: str) -> str:
    value = value.strip().strip("'\"")
    if re.fullmatch(r"\d+", value):
        return f"iB_{int(value):05d}"
    match = re.fullmatch(r"(?i)ib_(\d+)", value)
    if match:
        return f"iB_{int(match.group(1)):05d}"
    return value


def normalize_gene(value: str) -> str:
    value = value.strip().strip("'\"")
    if value.startswith("Tcas:"):
        value = value.split(":", 1)[1]
    return value


def parse_mapping(path: Path) -> tuple[list[tuple[str, str]], int]:
    rows: list[tuple[str, str]] = []
    seen: set[tuple[str, str]] = set()
    duplicates = 0
    with open_text(path) as handle:
        for line_number, raw in enumerate(handle, 1):
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            delimiter = "\t" if ("\t" in line and "," not in line) else ","
            columns = [column.strip() for column in line.split(delimiter)]
            if len(columns) != 2:
                fail(
                    f"{path}:{line_number}: expected 2 columns "
                    f"(iB, gene), got {len(columns)}"
                )
            ib = normalize_ib(columns[0])
            gene = normalize_gene(columns[1])
            if not ib or not gene:
                fail(f"{path}:{line_number}: empty iB or gene ID")
            key = (ib, gene)
            if key in seen:
                duplicates += 1
                continue
            seen.add(key)
            rows.append(key)
    return rows, duplicates


def iter_source_documents(es: Elasticsearch, index: str, source_ndjson: Path | None, page_size: int):
    if source_ndjson is not None:
        with open_text(source_ndjson) as handle:
            for line in handle:
                line = line.strip()
                if not line:
                    continue
                document = json.loads(line)
                yield document.get("_id") or document.get("gene"), document
        return

    for hit in es.scroll_all(index, page_size):
        yield hit.get("_id"), hit.get("_source") or {}


def sanitize_phenotype(phenotype: dict) -> dict:
    result = copy.deepcopy(phenotype)
    # The service stores imageIds and adds images on read.  A copied "images"
    # field would be appended to again, so keep only imageIds.
    result.pop("gene", None)
    result.pop("images", None)
    return result


def build_ib_index(
    documents,
    mapped_ibs: set[str],
    target_ids: set[str],
) -> tuple[dict[str, OrderedDict], dict[str, int]]:
    """Index source phenotypes by the iB in phenotypes[].dsRNA.name."""
    ib_phenotypes: dict[str, OrderedDict] = {}
    stats = {
        "source_documents": 0,
        "source_documents_skipped": 0,
        "source_phenotypes": 0,
        "mapped_phenotypes": 0,
        "mapped_ibeetle_phenotypes": 0,
        "mapped_community_phenotypes": 0,
        "conflicts": 0,
        "missing_phenotype_ids": 0,
    }
    for document_id, document in documents:
        if document_id in target_ids:
            stats["source_documents_skipped"] += 1
            continue
        stats["source_documents"] += 1
        for phenotype in document.get("phenotypes") or []:
            stats["source_phenotypes"] += 1
            dsrna = phenotype.get("dsRNA") or {}
            ib = dsrna.get("name")
            if not ib or ib not in mapped_ibs:
                continue
            phenotype_id = phenotype.get("id")
            if not phenotype_id:
                stats["missing_phenotype_ids"] += 1
                continue
            bucket = ib_phenotypes.setdefault(ib, OrderedDict())
            if phenotype_id in bucket:
                if json.dumps(bucket[phenotype_id], sort_keys=True) != json.dumps(
                    phenotype, sort_keys=True
                ):
                    stats["conflicts"] += 1
                continue
            bucket[phenotype_id] = sanitize_phenotype(phenotype)
            stats["mapped_phenotypes"] += 1
            if phenotype.get("iBeetleExperiment"):
                stats["mapped_ibeetle_phenotypes"] += 1
            else:
                stats["mapped_community_phenotypes"] += 1
    return ib_phenotypes, stats


def fetch_existing(
    es: Elasticsearch,
    index: str,
    target_ids: set[str],
) -> dict[str, dict]:
    existing: dict[str, dict] = {}
    ids = sorted(target_ids)
    for offset in range(0, len(ids), MGET_SIZE):
        chunk = ids[offset : offset + MGET_SIZE]
        existing.update(es.mget(index, chunk))
        info(
            f"existing target documents fetched: "
            f"{min(offset + MGET_SIZE, len(ids))}/{len(ids)} checked"
        )
    return existing


def build_target_documents(
    mapping: list[tuple[str, str]],
    ib_phenotypes: dict[str, OrderedDict],
    existing_documents: dict[str, dict],
    mapped_ibs: set[str],
    source_phenotype_ids: set[str],
) -> tuple[dict[str, dict], dict[str, int]]:
    target_phenotypes: dict[str, OrderedDict] = {}
    for ib, gene in mapping:
        phenotypes = ib_phenotypes.get(ib)
        if not phenotypes:
            continue
        bucket = target_phenotypes.setdefault(gene, OrderedDict())
        for phenotype_id, phenotype in phenotypes.items():
            if phenotype_id not in bucket:
                bucket[phenotype_id] = copy.deepcopy(phenotype)

    stats = {
        "target_documents": 0,
        "target_phenotypes": 0,
        "existing_documents": 0,
        "existing_preserved": 0,
        "existing_replaced": 0,
        "existing_replaced_ibeetle": 0,
        "existing_replaced_community": 0,
    }

    documents: dict[str, dict] = {}
    for gene, bucket in target_phenotypes.items():
        existing = existing_documents.get(gene)
        if existing is not None:
            stats["existing_documents"] += 1
            preserved: list[dict] = []
            new_ids = set(bucket)
            for phenotype in existing.get("phenotypes") or []:
                ib = (phenotype.get("dsRNA") or {}).get("name")
                phenotype_id = phenotype.get("id")
                has_experiment = bool(phenotype.get("iBeetleExperiment"))

                if has_experiment and ib in mapped_ibs:
                    # An iBeetle phenotype managed by the migration.
                    stats["existing_replaced"] += 1
                    stats["existing_replaced_ibeetle"] += 1
                    continue
                if (
                    not has_experiment
                    and phenotype_id
                    and phenotype_id in source_phenotype_ids
                ):
                    # A community phenotype copied from the old gene (it may
                    # reference an iB). Refresh it from the source.
                    stats["existing_replaced"] += 1
                    stats["existing_replaced_community"] += 1
                    continue
                if phenotype_id and phenotype_id in new_ids:
                    # A target-only copy with the same ID as a managed one.
                    continue
                preserved.append(sanitize_phenotype(phenotype))
            stats["existing_preserved"] += len(preserved)
            merged = OrderedDict()
            for phenotype in preserved:
                phenotype_id = phenotype.get("id")
                if phenotype_id:
                    merged[phenotype_id] = phenotype
                else:
                    merged[f"_noid_{len(merged)}"] = phenotype
            for phenotype_id, phenotype in bucket.items():
                merged[phenotype_id] = phenotype
            document = copy.deepcopy(existing)
            document["gene"] = gene
            document["phenotypes"] = list(merged.values())
        else:
            document = {"gene": gene, "phenotypes": list(bucket.values())}

        if not document.get("phenotypes"):
            continue
        documents[gene] = document
        stats["target_documents"] += 1
        stats["target_phenotypes"] += len(document["phenotypes"])

    return documents, stats


def write_documents(
    es: Elasticsearch,
    index: str,
    documents: dict[str, dict],
    bulk_size: int,
) -> list[dict]:
    items = list(documents.items())
    errors: list[dict] = []
    for offset in range(0, len(items), bulk_size):
        chunk = items[offset : offset + bulk_size]
        chunk_errors = es.bulk(index, chunk)
        if chunk_errors:
            errors.extend(chunk_errors)
        info(
            f"bulk write: {min(offset + bulk_size, len(items))}/{len(items)} "
            f"documents"
        )
    if items:
        es.refresh(index)
    return errors


def sample_document(document: dict) -> dict:
    phenotypes = document.get("phenotypes") or []
    first = phenotypes[0] if phenotypes else {}
    return {
        "gene": document.get("gene"),
        "phenotypes": len(phenotypes),
        "firstDescription": first.get("description"),
        "firstIB": (first.get("dsRNA") or {}).get("name"),
    }


def main() -> int:
    parser = argparse.ArgumentParser(
        description=(
            "Copy iBeetle phenotype groups from old gene IDs to new gene IDs. "
            "Writes after confirmation by default; use --dry-run to preview "
            "or --apply to skip confirmation."
        )
    )
    parser.add_argument(
        "--mapping",
        required=True,
        type=Path,
        help="iB,gene mapping file (plain or .gz).",
    )
    parser.add_argument(
        "--index",
        help=(
            "Elasticsearch index. Defaults to "
            "<EMOBASE_ES_INDEX_PREFIX>-phenotypeservice-phenotypegroups."
        ),
    )
    parser.add_argument(
        "--prefix",
        help="Index prefix; overrides EMOBASE_ES_INDEX_PREFIX from the species .env.",
    )
    parser.add_argument(
        "--species-dir",
        type=Path,
        help="Species checkout whose .env contains EMOBASE_ES_INDEX_PREFIX.",
    )
    parser.add_argument(
        "--infra-dir",
        type=Path,
        help="emobase-infra checkout; reads ELASTICSEARCH_HOST_PORT from its .env.",
    )
    parser.add_argument(
        "--es",
        help="Elasticsearch URL, e.g. http://127.0.0.1:9202.",
    )
    parser.add_argument(
        "--source-ndjson",
        type=Path,
        help=(
            "Read source phenotype groups from this NDJSON instead of "
            "Elasticsearch. Useful for an offline dry-run."
        ),
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Print the summary and exit without writing.",
    )
    parser.add_argument(
        "--apply",
        action="store_true",
        help=(
            "Write without asking for confirmation. "
            "Use this for automation only."
        ),
    )
    parser.add_argument(
        "--report",
        type=Path,
        help="Write a JSON report to this path.",
    )
    parser.add_argument(
        "--sample",
        type=int,
        default=5,
        help="Number of sample target documents to print (default: 5).",
    )
    parser.add_argument(
        "--page-size",
        type=int,
        default=DEFAULT_PAGE_SIZE,
        help=f"Elasticsearch scroll page size (default: {DEFAULT_PAGE_SIZE}).",
    )
    parser.add_argument(
        "--bulk-size",
        type=int,
        default=DEFAULT_BULK_SIZE,
        help=f"Bulk write chunk size (default: {DEFAULT_BULK_SIZE}).",
    )
    args = parser.parse_args()
    if args.apply and args.dry_run:
        fail("--apply and --dry-run are mutually exclusive")
    if not args.dry_run and not args.apply and not sys.stdin.isatty():
        fail(
            "Non-interactive session. "
            "Use --apply to write or --dry-run to preview."
        )
    if args.page_size <= 0:
        fail("--page-size must be greater than zero")
    if args.bulk_size <= 0:
        fail("--bulk-size must be greater than zero")

    write = not args.dry_run

    script_dir = Path(__file__).resolve().parent

    species_env_path: Path | None
    species_env: dict[str, str]
    if args.species_dir is not None:
        species_env_path = args.species_dir / ".env"
        species_env = read_env(species_env_path)
    else:
        species_env_path, species_env = find_env_with(
            script_dir, "EMOBASE_ES_INDEX_PREFIX"
        )
        if species_env_path is None:
            species_env_path, species_env = find_env_with(
                Path.cwd(), "EMOBASE_ES_INDEX_PREFIX"
            )

    prefix = args.prefix or species_env.get("EMOBASE_ES_INDEX_PREFIX")
    if args.index:
        index = args.index
    else:
        if not prefix:
            fail(
                "Cannot determine the index prefix. Pass --index or --prefix, "
                "or run from a species checkout with EMOBASE_ES_INDEX_PREFIX "
                "in its .env."
            )
        index = f"{prefix}-{INDEX_SUFFIX}"

    if args.es:
        es_url = args.es
    else:
        infra_env: dict[str, str] = {}
        if args.infra_dir is not None:
            infra_env = read_env(args.infra_dir / ".env")
        port = (
            infra_env.get("ELASTICSEARCH_HOST_PORT")
            or os.environ.get("ELASTICSEARCH_HOST_PORT")
            or DEFAULT_ES_PORT
        )
        es_url = f"http://127.0.0.1:{port}"

    mapping, duplicate_rows = parse_mapping(args.mapping)
    if not mapping:
        fail(f"{args.mapping} contains no mapping rows")

    mapped_ibs = {ib for ib, _ in mapping}
    target_ids = {gene for _, gene in mapping}

    non_numeric = sorted({gene for _, gene in mapping if not gene.isdigit()})
    if non_numeric:
        warn(
            f"{len(non_numeric)} target gene IDs are not numeric "
            f"(examples: {', '.join(non_numeric[:5])}). "
            "Make sure they match the new GFF geneIDKey."
        )

    info(f"mapping file: {args.mapping}")
    info(f"mapping rows: {len(mapping)} (duplicates skipped: {duplicate_rows})")
    info(f"unique iBs: {len(mapped_ibs)}")
    info(f"unique target gene IDs: {len(target_ids)}")
    if species_env_path is not None:
        info(f"species env: {species_env_path}")
    info(f"index: {index}")
    info(f"Elasticsearch: {es_url}")
    if args.source_ndjson is not None:
        info(f"source documents: {args.source_ndjson} (offline)")
    else:
        info("source documents: Elasticsearch scroll")
    info("mode: " + ("APPLY" if write else "DRY RUN"))

    es = Elasticsearch(es_url)

    documents_iter = iter_source_documents(
        es, index, args.source_ndjson, args.page_size
    )
    ib_phenotypes, source_stats = build_ib_index(
        documents_iter, mapped_ibs, target_ids
    )
    source_phenotype_ids = {
        phenotype_id
        for bucket in ib_phenotypes.values()
        for phenotype_id in bucket
    }

    ibs_with_phenotypes = len(ib_phenotypes)
    ibs_without_phenotypes = len(mapped_ibs) - ibs_with_phenotypes

    # Fetch the current target documents in both modes: a dry-run must report
    # the same merge that --apply would perform, and --apply needs the
    # target-only phenotypes it must preserve.
    existing_documents = fetch_existing(es, index, target_ids)

    documents, target_stats = build_target_documents(
        mapping,
        ib_phenotypes,
        existing_documents,
        mapped_ibs,
        source_phenotype_ids,
    )

    samples = [
        sample_document(document)
        for document in list(documents.values())[: max(args.sample, 0)]
    ]

    report = {
        "generatedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "mappingFile": str(args.mapping),
        "index": index,
        "elasticsearch": es_url,
        "mode": "apply" if write else "dry-run",
        "source": str(args.source_ndjson) if args.source_ndjson else "elasticsearch",
        "mappingRows": len(mapping),
        "duplicateMappingRows": duplicate_rows,
        "uniqueIBs": len(mapped_ibs),
        "uniqueTargetGenes": len(target_ids),
        "sourceDocuments": source_stats["source_documents"],
        "sourceDocumentsSkippedAsTarget": source_stats[
            "source_documents_skipped"
        ],
        "sourcePhenotypes": source_stats["source_phenotypes"],
        "mappedPhenotypes": source_stats["mapped_phenotypes"],
        "mappedIBeeetlePhenotypes": source_stats["mapped_ibeetle_phenotypes"],
        "mappedCommunityPhenotypes": source_stats["mapped_community_phenotypes"],
        "phenotypeIdConflicts": source_stats["conflicts"],
        "missingPhenotypeIds": source_stats["missing_phenotype_ids"],
        "mappedIBsWithPhenotypes": ibs_with_phenotypes,
        "mappedIBsWithoutPhenotypes": ibs_without_phenotypes,
        "targetDocuments": target_stats["target_documents"],
        "targetPhenotypes": target_stats["target_phenotypes"],
        "existingTargetDocuments": target_stats["existing_documents"],
        "existingPhenotypesPreserved": target_stats["existing_preserved"],
        "existingPhenotypesReplaced": target_stats["existing_replaced"],
        "existingIBeeetlePhenotypesReplaced": target_stats[
            "existing_replaced_ibeetle"
        ],
        "existingCommunityPhenotypesReplaced": target_stats[
            "existing_replaced_community"
        ],
        "samples": samples,
    }

    print()
    print("Summary")
    print("-------")
    print(f"Mapping rows:                 {len(mapping):>8}")
    print(f"Unique iBs:                   {len(mapped_ibs):>8}")
    print(f"Unique target genes:          {len(target_ids):>8}")
    print(f"Source documents scanned:     {source_stats['source_documents']:>8}")
    print(f"Source phenotypes scanned:    {source_stats['source_phenotypes']:>8}")
    print(f"Mapped phenotypes:            {source_stats['mapped_phenotypes']:>8}")
    print(
        f"  iBeetle screen:             "
        f"{source_stats['mapped_ibeetle_phenotypes']:>8}"
    )
    print(
        f"  community (iB-linked):      "
        f"{source_stats['mapped_community_phenotypes']:>8}"
    )
    print(f"Mapped iBs with phenotypes:   {ibs_with_phenotypes:>8}")
    print(f"Mapped iBs without phenotypes:{ibs_without_phenotypes:>8}")
    print(f"Target documents to write:    {target_stats['target_documents']:>8}")
    print(f"Target phenotypes:            {target_stats['target_phenotypes']:>8}")
    print(f"Existing target documents:    {target_stats['existing_documents']:>8}")
    print(f"Existing phenotypes kept:     {target_stats['existing_preserved']:>8}")
    print(f"Existing phenotypes replaced: {target_stats['existing_replaced']:>8}")
    print(
        f"  iBeetle screen:             "
        f"{target_stats['existing_replaced_ibeetle']:>8}"
    )
    print(
        f"  community (iB-linked):      "
        f"{target_stats['existing_replaced_community']:>8}"
    )
    print(f"Phenotype ID conflicts:       {source_stats['conflicts']:>8}")
    print()
    if samples:
        print("Samples")
        print("-------")
        for sample in samples:
            print(
                f"{sample['gene']}: {sample['phenotypes']} phenotypes, "
                f"first {sample['firstIB']} "
                f"({sample['firstDescription']})"
            )
        print()

    if args.report is not None:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(
            json.dumps(report, indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )
        info(f"report written: {args.report}")

    if not write:
        info("dry run only; no documents were written")
        return 0

    if not documents:
        info("nothing to write")
        return 0

    if not args.apply:
        print()
        print(f"About to write {len(documents)} documents to {index}.")
        try:
            answer = input("Continue? [y/N] ").strip().lower()
        except (EOFError, KeyboardInterrupt):
            print()
            answer = ""
        if answer not in ("y", "yes"):
            info("cancelled; no documents were written")
            return 0

    errors = write_documents(es, index, documents, args.bulk_size)
    if errors:
        print()
        print(f"Bulk write errors: {len(errors)}", file=sys.stderr)
        for error in errors[:5]:
            print(json.dumps(error, ensure_ascii=False), file=sys.stderr)
        return 1

    info(
        f"wrote {len(documents)} documents with "
        f"{target_stats['target_phenotypes']} nested phenotypes to {index}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
