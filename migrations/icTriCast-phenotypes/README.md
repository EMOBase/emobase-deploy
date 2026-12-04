# Copy iB-linked phenotypes to icTriCast1.1 gene IDs

One-time migration of iBeetle and community phenotypes linked to a mapped iB,
from the old `TC...` gene IDs to the new numeric NCBI GeneIDs.

## What it does

- Reads `<prefix>-phenotypeservice-phenotypegroups`.
- Indexes nested phenotypes by `phenotypes[].dsRNA.name` (the iB ID).
- Copies the iBeetle screen phenotypes **and** community phenotypes linked to
  each mapped iB.
- Writes/merges one phenotype group document per mapped GeneID.
- Does not modify the old `TC...` documents.
- Running it again does not duplicate phenotypes: it updates only the
  phenotypes copied from the old gene.

## Files

```text
migrations/icTriCast-phenotypes/
├── README.md
├── iB_TC_icTriCast1.1.txt.gz
└── sync-phenotypes-to-gene-ids.py
```

`iB_TC_icTriCast1.1.txt.gz` is both the script input and the file uploaded as
`species.synonym`. Its name starts with `ib_tc`, so the parser accepts it
directly.

## Usage

```bash
# Run from the directory containing both Tcas/ and infra/
cd Tcas/migrations/icTriCast-phenotypes

./sync-phenotypes-to-gene-ids.py \
  --infra-dir ../../../infra \
  --mapping iB_TC_icTriCast1.1.txt.gz
```

The script prints the summary and asks for confirmation before writing. The
default answer is No.

The script reads `EMOBASE_ES_INDEX_PREFIX` from the species `.env` and
`ELASTICSEARCH_HOST_PORT` from `--infra-dir/.env`. The default index is
`<prefix>-phenotypeservice-phenotypegroups`.

Options:

| Option | Description |
| --- | --- |
| `--dry-run` | Print the summary and exit without asking or writing. |
| `--apply` | Write without asking for confirmation. Use for automation only. |
| `--infra-dir` | emobase-infra checkout; reads `ELASTICSEARCH_HOST_PORT` from its `.env`. |
| `--es` | Explicit Elasticsearch URL. |
| `--prefix` | Index prefix. Use `--prefix tcas` if the checkout has no `.env`. |
| `--index` | Explicit index name. |
| `--source-ndjson` | Read source documents from NDJSON instead of Elasticsearch. |
| `--report` | Write a JSON report. |

## Verify

```bash
curl 'https://<site>/ibb/api/phenotypeservice/v1/phenotypes/by-gene/658616'
```

## Notes

- The phenotype search is not version-aware, so results appear under both the
  old and new gene ID.
- This is a manual ES write. If the index is recreated, rerun the migration.
- After verification, delete this folder.
