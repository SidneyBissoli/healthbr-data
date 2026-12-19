🇬🇧 English | [🇧🇷 Português](README.pt.md)

# healthbr-data

Free redistribution of Brazilian public health data (SUS) in modern
analytical format.

**healthbr-data** redistributes public health data from Brazil's Unified
Health System (SUS) in Apache Parquet format, with free access via S3
protocol, automated monthly updates, and complete documentation. Start
analyzing 1.9 billion+ health records (vaccination, live births, hospital
admissions) in 3 lines of R or Python code.

## Available datasets

| Dataset | R2 prefix | Records | Period | Status |
|---------|-----------|---------|--------|--------|
| SI-PNI Routine vaccination (microdata; from 2021 it also carries the COVID-19 doses, so do not add it to the COVID dataset) | `sipni/microdados/` | ~1.47B | 2020–present | ✅ Available |
| SI-PNI COVID vaccination (microdata) | `sipni/covid/microdados/` | ~608M | 2021–present | ✅ Available |
| SI-PNI Historical aggregates (doses) | `sipni/agregados/doses/` | ~93M | 1994–2019 | ✅ Available |
| SI-PNI Historical aggregates (coverage) | `sipni/agregados/cobertura/` | ~2.8M | 1994–2019 | ✅ Available |
| SI-PNI Official dictionaries (reference tables) | `sipni/dicionarios/` | 6 tables | 2019 snapshot | ✅ Available |
| SINASC Live births (microdata) | `sinasc/` | ~92M | 1994–2025 | ✅ Available |
| SIH Hospital admissions — AIH reduzida (RD, microdata) | `sih/rd/` | ~434M | 1992–present | ✅ Available |
| SIH Professional services — acts per admission (SP, microdata) | `sih/sp/` | ~3.27B | 1997–present | ✅ Available |
| SIH Hospital admissions — yearly cubes (causes, monthly series, ICSAP by municipality; derived from `sih/rd/` by the [`sih-cubos` pipeline](scripts/pipeline/sih-cubos/) of this repo, rebuilt weekly when the mirror changes; consumed by [sih-br-mcp](https://github.com/SidneyBissoli/sih-br-mcp)) | `sih/cubos/` | 34 years, ~1.5 GB | 1992–2025 (1992–1997 in ICD-9 decoded by table, `uf` = hospital file state, nominal currency of the time; `race` null before 2008; ICSAP share in the csapAIH universe — see [sih-cubos-README](guides/dataset-cards/sih-cubos-README.md)) | ✅ Available |

Everything under this bucket is also served from the custom domain
`https://data.sidneybissoli.com/` (same paths as the `r2.dev` URL, which
remains active; Cloudflare caches objects by their `Cache-Control` and the
`.json` manifests for 5 minutes). The domain root is an index page served by
the Worker in [`workers/data-index/`](workers/data-index/) — the bucket itself
has no directory listing. `sih/cubos/manifest.json` lists every cube with size and
SHA-256; each year has a provenance sidecar (`sih_provenance_<year>.json`)
that records the exact `sih/rd/` partitions it was built from.

Datasets that receive new data from the Ministry (SI-PNI routine, SI-PNI
COVID, SINASC, SIH) are refreshed by an automated weekly sync check that
launches an ephemeral processing VPS only when drift is detected. Each
dataset has a full card in [`guides/dataset-cards/`](guides/dataset-cards/)
and a live sync dashboard on
[Hugging Face](https://huggingface.co/spaces/SidneyBissoli/healthbr-sync-status).

## Quick start

### R (Arrow)

```r
library(arrow)

# Configure Cloudflare R2 endpoint (free egress, read-only public token)
Sys.setenv(
  AWS_ENDPOINT_URL      = "https://5c499208eebced4e34bd98ffa204f2fb.r2.cloudflarestorage.com",
  AWS_ACCESS_KEY_ID     = "28c72d4b3e1140fa468e367ae472b522",
  AWS_SECRET_ACCESS_KEY = "2937b2106736e2ba64e24e92f2be4e6c312bba3355586e41ce634b14c1482951",
  AWS_DEFAULT_REGION    = "auto"
)

# Connect to the dataset
# Open one year: it is faster, and the root folder also holds a README.md
ds <- open_dataset("s3://healthbr-data/sipni/microdados/ano=2024/")

# Example: count vaccines administered in Acre, January 2024
ds |>
  filter(mes == 1, uf == "AC") |>
  count(ds_nome) |>
  collect()
```

### Python (PyArrow)

```python
import pyarrow.dataset as pds
import pyarrow.fs as fs

s3 = fs.S3FileSystem(
    endpoint_override="https://5c499208eebced4e34bd98ffa204f2fb.r2.cloudflarestorage.com",
    access_key="28c72d4b3e1140fa468e367ae472b522",
    secret_key="2937b2106736e2ba64e24e92f2be4e6c312bba3355586e41ce634b14c1482951",
    region="auto"
)

dataset = pds.dataset(
    # Open one year: it is faster, and the root folder also holds a README.md
    "healthbr-data/sipni/microdados/ano=2024/",
    filesystem=s3,
    format="parquet",
    partitioning="hive"
)

# Read a filtered subset
table = dataset.to_table(
    filter=(pds.field("mes") == 1) & (pds.field("uf") == "AC")
)
print(table.to_pandas().head())
```

## Why this project?

Brazil's public health data (DATASUS/OpenDATASUS) is available to the
public but distributed in formats that make large-scale analysis difficult:
massive JSON arrays, legacy .dbf files, and CSVs with encoding and type
inconsistencies. Researchers routinely spend days just downloading and
preparing data before any analysis can begin.

**healthbr-data** solves this by providing the same data in Apache Parquet
format, partitioned by year/month/state, served via S3 with zero egress
cost. A query that would require downloading 130 GB of raw files from the
Ministry's server takes seconds via Arrow's partition pruning.

The data is published exactly as provided by the Ministry of Health — no
cleaning, no transformation, no loss of information. Dictionaries and
documentation are published separately as reference.

## Architecture

```
Ministry of Health (JSON/CSV/DBF/DBC)
        ↓ weekly sync check (GitHub Actions) → on-demand ephemeral VPS
VPS Hetzner (processing; self-deletes when done)
        ↓ jq + polars (Python) / read.dbc + arrow (R) + rclone
Cloudflare R2 (S3-compatible storage, free egress)
        ↓ Arrow / DuckDB
Researchers (R, Python, or any Parquet-compatible tool)
```

## Roadmap

- ✅ Routine vaccination microdata (SI-PNI), 2020–present — 1.47B+ records
- ✅ COVID vaccination microdata (SI-PNI COVID), 2021–present — 608M+ records
- ✅ Historical aggregated doses (SI-PNI), 1994–2019 — 93M+ records
- ✅ Historical aggregated coverage (SI-PNI), 1994–2019 — 2.8M+ records
- ✅ Official SI-PNI dictionaries (reference tables)
- ✅ Live birth microdata (SINASC), 1994–2025 — 92M+ records
- ✅ Hospital admission microdata (SIH, AIH reduzida), 1992–present — 434M+ records
- ✅ Automated maintenance (weekly sync check + on-demand VPS)
- 📋 R package `healthbR` for integrated access
- 📋 Harmonized vaccination coverage time series (1994–present)
- 🔮 New information systems (SIM; SIH RJ/ER files)

## Documentation

- [Project architecture and decisions (PT)](docs/project-pt.md) |
  [EN](docs/project-en.md)
- [Quick start guide (PT)](guides/quick-guide-pt.R) |
  [EN](guides/quick-guide-en.R)
- [Harmonization: aggregates ↔ microdata (PT)](docs/harmonization-pt.md)
- [Pipeline reference and automated maintenance (PT)](docs/reference-pipelines-pt.md)
- [Reproducibility, traceability and audit policy (PT)](docs/policy-reproducibility-pt.md)
- [Dataset cards (EN/PT)](guides/dataset-cards/)

## Supporting the project

This project is maintained independently. Infrastructure costs are modest
(~$7–27/month) but ongoing. If you find these data useful, consider
supporting the project:

- **GitHub Sponsors** — [link to be added]
- **Pix** (Brazil) — `sbissoli76@gmail.com`

See the [transparency page](docs/strategy-dissemination-pt.md) for a full
breakdown of costs and contributions.

## License

CC-BY 4.0. Data source: Ministry of Health / OpenDATASUS.

## Citation

If you use these data in publications, please cite:

```bibtex
@misc{healthbrdata,
  author = {Sidney da Silva Pereira Bissoli},
  title  = {healthbr-data: Redistribution of Brazilian Public Health Data},
  year   = {2026},
  url    = {https://huggingface.co/SidneyBissoli},
  note   = {Original source: Ministry of Health / OpenDATASUS}
}
```

## Contact

- **GitHub:** [https://github.com/SidneyBissoli](https://github.com/SidneyBissoli)
- **Hugging Face:** [https://huggingface.co/SidneyBissoli](https://huggingface.co/SidneyBissoli)
- **E-mail:** sbissoli76@gmail.com
