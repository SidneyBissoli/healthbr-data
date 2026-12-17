---
language:
  - pt
license: cc-by-4.0
tags:
  - health
  - brazil
  - public-health
  - parquet
  - datasus
  - sinasc
  - births
  - live-births
  - maternal-health
  - vital-statistics
pretty_name: "SINASC — Live Birth Records (Brazil, 1994–2025)"
size_categories:
  - 10M<n<100M
task_categories:
  - tabular-classification
source_datasets:
  - original
---

# SINASC — Live Birth Records (Brazil, 1994–2025)

Individual-level live birth records from Brazil's Live Birth Information
System (SINASC), covering 32 years of vital statistics data. Each record
corresponds to one Declaration of Live Birth (DNV) and includes maternal,
newborn, and delivery characteristics. Converted from legacy .dbc files
to Apache Parquet.

**Part of the [healthbr-data](https://huggingface.co/SidneyBissoli) project** — open redistribution of Brazilian public health data.

## Summary

| Item | Detail |
|------|--------|
| **Official source** | DATASUS FTP / Ministry of Health |
| **Temporal coverage** | 1994–2025 |
| **Geographic coverage** | All 27 Brazilian states (by municipality of occurrence) |
| **Granularity** | Individual: one row per live birth |
| **Volume** | 92,418,693 records (864 .dbc files: 27 states × 32 years, no gaps) |
| **Format** | Apache Parquet, partitioned by `ano/uf` |
| **Data types** | All fields stored as `string` (preserves original format) |
| **Update frequency** | Annual (source publishes ~12–15 months after reference year) |
| **License** | CC-BY 4.0 |

## Resumo em português

**SINASC — Registros de Nascidos Vivos (Brasil, 1994–2025)**

Microdados individuais de nascidos vivos do Sistema de Informações sobre
Nascidos Vivos (SINASC), cobrindo 32 anos de estatísticas vitais. Cada
registro corresponde a uma Declaração de Nascido Vivo (DNV) e inclui
características maternas, do recém-nascido e do parto. Convertidos de
arquivos .dbc legados para Apache Parquet.

| Item | Detalhe |
|------|---------|
| **Fonte oficial** | FTP DATASUS / Ministério da Saúde |
| **Cobertura temporal** | 1994–2025 |
| **Cobertura geográfica** | Todos os 27 estados brasileiros (por município de ocorrência) |
| **Granularidade** | Individual: uma linha por nascido vivo |
| **Volume** | 92.418.693 registros (864 arquivos .dbc: 27 UFs × 32 anos, sem lacunas) |
| **Formato** | Apache Parquet, particionado por `ano/uf` |
| **Atualização** | Anual (fonte publica ~12–15 meses após o ano de referência) |

> Para documentação completa em português, consulte o
> [repositório do projeto](https://github.com/SidneyBissoli/healthbr-data).

## Data access

Data is hosted on Cloudflare R2 and accessed via S3-compatible API. The
credentials below are **read-only** and intended for public use.

### R (Arrow)

```r
library(arrow)
library(dplyr)

Sys.setenv(
  AWS_ENDPOINT_URL      = "https://5c499208eebced4e34bd98ffa204f2fb.r2.cloudflarestorage.com",
  AWS_ACCESS_KEY_ID     = "28c72d4b3e1140fa468e367ae472b522",
  AWS_SECRET_ACCESS_KEY = "2937b2106736e2ba64e24e92f2be4e6c312bba3355586e41ce634b14c1482951",
  AWS_DEFAULT_REGION    = "auto"
)

# Open a single year (fastest)
ds <- open_dataset("s3://healthbr-data/sinasc/ano=2025/", format = "parquet")

# Example: live births in São Paulo, 2025, by sex
ds |>
  filter(uf == "SP") |>
  count(SEXO) |>
  collect()

```

> **Important:** Point to year partitions (`ano=YYYY/`), not to the dataset
> root. The root contains `README.md` and `manifest.json`, which Arrow
> cannot read as Parquet files.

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

# Single year
dataset = pds.dataset(
    "healthbr-data/sinasc/ano=2025/",
    filesystem=s3,
    format="parquet",
    partitioning="hive"
)
# Example: live births in São Paulo, 2025
table = dataset.to_table(filter=(pds.field("uf") == "SP"))
print(table.to_pandas().head())
```

> **Note:** These credentials are **read-only** and safe to use in scripts.
> The bucket does not allow anonymous S3 access — credentials are required.
> Point to year partitions, not the dataset root (see note above).

## File structure

```
s3://healthbr-data/sinasc/
  README.md
  manifest.json
  ano=1994/
    uf=AC/
      part-0.parquet
    uf=AL/
      part-0.parquet
    ...
  ano=1995/
    ...
  ...
  ano=2025/
    uf=AC/
      part-0.parquet
    ...
    uf=TO/
      part-0.parquet
```

## Historical schemas

The Declaration of Live Birth (DNV) form underwent multiple revisions since
1994. The files hold 17 distinct sets of columns. Until 2001 the set can also
vary between states within the same year:

| Period | Columns | Key characteristics |
|--------|:-------:|---------------------|
| 1994–1995 | 27 | Older form; names mapped to the modern ones (see below) |
| 1996 | 21 | First modern naming convention |
| 1997 | 21–23 | 24 states with 21 columns, 3 with 22 or 23 |
| 1998 | 21 | |
| 1999 | 20–22 | Varies by state |
| 2000 | 20, 21 or 26 | 25 states with 20 columns |
| 2001 | 23 or 25 | 26 states with 23 columns |
| 2002–2005 | 26 | |
| 2006–2009 | 29 | |
| 2010 | 55 | Major form expansion |
| 2011 | 56 | |
| 2012 | 56 | Same number of columns as 2011, different set |
| 2013 | 60 | |
| 2014–present | 61 | |

Columns not present in a given era are absent from that partition's Parquet
file. Use `unify_schemas = TRUE` (Arrow) to read several years together.

## Schema (modern era, since 2014)

Key variables in the most recent schema (61 columns):

| Variable | Description |
|----------|-------------|
| `CONTADOR` | Record counter (not the Declaration of Live Birth number) |
| `CODESTAB` | Health facility code |
| `CODMUNNASC` | Municipality of occurrence (IBGE 6-digit) |
| `LOCNASC` | Place of birth (1=hospital, 2=other health facility, 3=home, 4=other, 5=indigenous village) |
| `IDADEMAE` | Mother's age (years) |
| `ESCMAE` | Mother's education level |
| `CODMUNRES` | Mother's municipality of residence (IBGE 6-digit) |
| `GESTACAO` | Gestational age (weeks, coded) |
| `GRAVIDEZ` | Type of pregnancy (1=single, 2=twin, 3=triplet+) |
| `PARTO` | Type of delivery (1=vaginal, 2=cesarean) |
| `CONSULTAS` | Number of prenatal visits (coded) |
| `DTNASC` | Date of birth (DDMMYYYY) |
| `SEXO` | Sex (1=male, 2=female, 0=undetermined) |
| `PESO` | Birth weight (grams) |
| `APGAR1` | Apgar score at 1 minute |
| `APGAR5` | Apgar score at 5 minutes |
| `RACACOR` | Race/color (1=white, 2=black, 3=asian, 4=brown, 5=indigenous) |
| `IDANOMAL` | Congenital anomaly detected (1=yes, 2=no, 9=unknown) |
| `CODANOMAL` | ICD-10 code of congenital anomaly |
| `DTCADASTRO` | Registration date |
| `DTNASCMAE` | Mother's date of birth |
| `QTDFILVIVO` | Mother's number of living children |
| `QTDFILMORT` | Mother's number of deceased children |

> For the complete variable list across all eras, see the
> [exploration document](https://github.com/SidneyBissoli/healthbr-data/blob/master/docs/sinasc/exploration-pt.md).

## Schema unification (1994–1995)

Records from 1994–1995 use a different naming convention. The pipeline renames
12 fields to their modern equivalents (e.g., `MUNI_OCOR` → `CODMUNNASC`,
`TIPO_PARTO` → `PARTO`) and converts date fields from `YYYYMMDD` to `DDMMYYYY`.
Fields without a modern equivalent are kept under their original names
(`CARTORIO`, `DATA_CART`, `AREA`, `BAIRRO_MAE`, `CRS_MAE`, `CRS_OCOR`,
`NUM_EXPORT`). Three fields are discarded (`ETNIA`, `FIL_ABORT`, `CRITICA`).

Race/color is published as `RACCOR` in these two years, as spelled in the
source, not as `RACACOR`. It is filled in for only 560 of the 5,396,300
records.

In 2026 DATASUS republished both years without the Declaration of Live Birth
number, and this dataset follows the source: the `NUMERODN` column that earlier
copies of 1994–1995 carried was removed on 2026-12-16.

## Source and processing

**Original source:** 864 .dbc files from the DATASUS FTP server, in two
directories: `1996_/Dados/DNRES/` (1996–2025, 810 files) and
`1994_1995/Dados/DNRES/` (1994–1995, 54 files). The national files (`DNBR`)
and the files of mothers living abroad (`DNEX`), published in the same
directories, are not included.

**Processing:** .dbc → R (`read.dbc::read.dbc()`) → schema unification
(1994–1995 name mapping + date format conversion) → all fields cast to
`character` → Parquet → upload to R2 (`rclone`). Apart from the 1994–1995 date
format, no value transformations are applied — field values are published
exactly as provided by the Ministry of Health.

## Reproducibility & provenance

Every Parquet file written by pipeline version ≥ 1.1.0 carries a JSON
provenance record in its schema metadata (key `healthbr`): `source_url`,
`source_file`, `source_hash_md5`, `source_size_bytes`, `download_date`,
`pipeline_script`, `pipeline_version` and (≥ 1.2.0) `git_commit`. The same
facts are recorded per partition in `manifest.json` (plus SHA-256 and record
count of each output file) and per source file in
`data/controle_versao_sinasc.csv` in the GitHub repository. Together they let
anyone re-derive a partition from the Ministry's original file and the exact
code commit, and verify that the copy they hold is intact. Files from the
initial bootstrap (pipeline 1.0.0, 2026-03) received the record afterwards by
a metadata-only rewrite (2026-08-18): same content, `pipeline_version` kept as
1.0.0, `git_commit` inferred from the repository history and flagged
`git_commit_inferred: true` (see `metadata_backfill` inside the record). Data
are **not** versioned: the R2 copy is the latest publication; revisions by the
Ministry replace files, and the history of *what* was published *when* lives
in the version-control CSV's git log. Full policy and audit recipe:
[docs/policy-reproducibility-pt.md](https://github.com/SidneyBissoli/healthbr-data/blob/master/docs/policy-reproducibility-pt.md).

```r
arrow::read_parquet("part-0.parquet", as_data_frame = FALSE)$metadata$healthbr
```

## Known limitations

1. **Government data, not ours.** Values are preserved exactly as in the
   original .dbc files, including any inconsistencies or missing data.
2. **Many historical schemas.** The number of columns varies by year, and
   until 2001 also by state (20–61). Queries spanning multiple eras must handle missing columns.
3. **All fields are strings.** Numeric fields (weight, Apgar scores, age)
   and dates (DDMMYYYY format) must be parsed by the user.
4. **No declaration number.** No year carries `NUMERODN`, so records cannot
   be linked to other systems by that key.
5. **Preliminary data not included.** Only the years DATASUS publishes in its
   main directory are here. New years are added automatically once they
   appear there.
6. **By municipality of occurrence.** Records are classified by where the
   birth occurred, not where the mother resides. Use `CODMUNRES` for
   residence-based analysis.
7. **Race/color nearly empty in the first years.** `RACCOR` (1994–1995) is
   filled in for about 0.01% of the records and `RACACOR` in 1996 for about
   1.3%.

## Related datasets

| Dataset | Period | Records | Link |
|---------|--------|---------|------|
| SI-PNI Microdados (vaccination) | 2020–present | 1.47B+ | [sipni-microdados](https://huggingface.co/datasets/SidneyBissoli/sipni-microdados) |
| SI-PNI COVID (vaccination) | 2021–present | 608M+ | [sipni-covid](https://huggingface.co/datasets/SidneyBissoli/sipni-covid) |
| SI-PNI Agregados — Doses | 1994–2019 | 93M+ | [sipni-agregados-doses](https://huggingface.co/datasets/SidneyBissoli/sipni-agregados-doses) |
| SI-PNI Agregados — Cobertura | 1994–2019 | 2.8M+ | [sipni-agregados-cobertura](https://huggingface.co/datasets/SidneyBissoli/sipni-agregados-cobertura) |
| SI-PNI Dicionários | Static | 263 rows | [sipni-dicionarios](https://huggingface.co/datasets/SidneyBissoli/sipni-dicionarios) |

## Citation

```bibtex
@misc{healthbrdata,
  author = {Sidney da Silva Pereira Bissoli},
  title  = {healthbr-data: Redistribution of Brazilian Public Health Data},
  year   = {2026},
  url    = {https://huggingface.co/datasets/SidneyBissoli/sinasc},
  note   = {Original source: Ministry of Health / DATASUS}
}
```

## Contact

- **GitHub:** [https://github.com/SidneyBissoli](https://github.com/SidneyBissoli)
- **Hugging Face:** [https://huggingface.co/SidneyBissoli](https://huggingface.co/SidneyBissoli)
- **E-mail:** sbissoli76@gmail.com

---

*Last updated: 2026-12-16*
