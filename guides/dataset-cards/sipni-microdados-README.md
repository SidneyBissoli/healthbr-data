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
  - sipni
  - vaccination
  - immunization
pretty_name: "SI-PNI — Routine Vaccination Microdata (Brazil)"
size_categories:
  - 100M<n<1B
task_categories:
  - tabular-classification
source_datasets:
  - original
---

# SI-PNI — Routine Vaccination Microdata (Brazil, 2020–present)

Individual-level vaccination records from Brazil's National Immunization
Program (SI-PNI), redistributed as partitioned Apache Parquet for efficient
analytical access. Each row represents one administered dose.

**Part of the [healthbr-data](https://huggingface.co/SidneyBissoli) project** — open redistribution of Brazilian public health data.

## Summary

| Item | Detail |
|------|--------|
| **Official source** | OpenDATASUS / Ministry of Health |
| **Temporal coverage** | January 2020 – present (monthly updates) |
| **Geographic coverage** | All 5,570 Brazilian municipalities |
| **Granularity** | Individual record (one row per administered dose) |
| **Volume** | 1.47B+ records, COVID-19 doses included (see Known limitations) |
| **Format** | Apache Parquet, partitioned by `ano/mes/uf` |
| **Data types** | All fields stored as `string` (preserves leading zeros) |
| **Update frequency** | Monthly |
| **License** | CC-BY 4.0 |

## Resumo em português

**SI-PNI — Microdados de Vacinação de Rotina (Brasil, 2020–presente)**

Microdados individuais de vacinação de rotina do Sistema de Informação do
Programa Nacional de Imunizações (SI-PNI), redistribuídos em formato Apache
Parquet particionado para acesso analítico eficiente. Cada linha representa
uma dose aplicada.

| Item | Detalhe |
|------|---------|
| **Fonte oficial** | OpenDATASUS / Ministério da Saúde |
| **Cobertura temporal** | Janeiro/2020 – presente (atualização mensal) |
| **Cobertura geográfica** | Todos os 5.570 municípios brasileiros |
| **Granularidade** | Registro individual (uma linha por dose aplicada) |
| **Volume** | 1,47 bi+ registros, incluídas doses de COVID-19: não somar com `sipni-covid`, que traz as mesmas doses |
| **Formato** | Apache Parquet, particionado por `ano/mes/uf` |
| **Atualização** | Mensal |

> **Meses incompletos na fonte.** Publicamos o que o Ministério publica, e os
> arquivos dele têm doses faltando, em todas as UFs, nestes meses:
>
> | Mês | O que falta | Alternativa |
> |-----|-------------|-------------|
> | Junho/2020 | cerca de metade das doses, pelo TabNet | nenhuma: o CSV também está incompleto |
> | Dezembro/2020 | cerca de metade das doses, pelo TabNet | nenhuma |
> | Agosto/2021 | 39% das doses de COVID-19, pelo painel do Ministério | nenhuma |
> | Maio/2025 | 82% das doses (5,9 de 32,7 milhões de registros) | o CSV do OpenDATASUS está completo |
>
> Nos demais meses, de 2021 em diante, as doses ficam a cerca de 2% das do painel
> de vacinação do Ministério. As outras vacinas em 2020 a 2022 não batem com o
> TabNet. [Tabelas por UF e por vacina](https://sidneybissoli.github.io/healthbR/articles/sipni-agreement.html)
> (em inglês; situação em 19/12/2026).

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

# Open one year: it is faster, and the root folder also holds a README.md
ds <- open_dataset("s3://healthbr-data/sipni/microdados/ano=2024/")

# Example: vaccines administered in Acre, January 2024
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

table = dataset.to_table(
    filter=(pds.field("mes") == 1) & (pds.field("uf") == "AC")
)
print(table.to_pandas().head())
```

> **Note:** These credentials are **read-only** and safe to use in scripts.
> The bucket does not allow anonymous S3 access — credentials are required.

## File structure

```
s3://healthbr-data/sipni/microdados/
  README.md
  ano=2020/
    mes=01/
      uf=AC/
        part-0.parquet
      uf=AL/
        part-0.parquet
      ...
    mes=02/
      ...
  ano=2021/
    ...
```

Each Parquet file contains records for a specific month and state.
Hive-style partitioning (`key=value`) enables automatic partition pruning
in Arrow and DuckDB — filtered queries read only the relevant files.

## Schema

The dataset contains 56 variables, all stored as `string` to preserve
leading zeros in IBGE municipality codes, CNES facility codes, ZIP codes,
and race/ethnicity codes. Key variables include:

| Variable | Description |
|----------|-------------|
| `dt_vacina` | Vaccination date (YYYY-MM-DD) |
| `co_vacina` | Immunobiological code |
| `ds_nome` | Immunobiological description |
| `co_dose_vacina` | Dose code (1st, 2nd, 3rd, booster, etc.) |
| `ds_tipo_dose` | Dose description |
| `sg_uf_estabelecimento` | State of the health facility (partition key `uf`) |
| `co_municipio_estabelecimento` | IBGE municipality code of the facility (6 digits) |
| `co_cnes_estabelecimento` | CNES health facility code |
| `nu_idade_paciente` | Patient age |
| `tp_sexo_paciente` | Sex (M/F) |
| `co_raca_cor_paciente` | Self-reported race/ethnicity code |

> For the complete 56-variable data dictionary, see the Ministry of Health's
> `Dicionario_tb_ria_rotina.pdf`.

## Source and processing

**Original source:** Compressed JSON files from OpenDATASUS (Ministry of
Health S3 bucket).

**Why JSON instead of CSV?** The CSV exports from 2020–2024 contain
serialization artifacts (numeric fields with `.0` suffix, loss of leading
zeros). JSON preserves all values as strings with full integrity.

**Processing:** JSON → NDJSON (via `jq`) → Parquet (via `polars`) → upload
to R2 (via `rclone`). No transformations are applied — values are published
exactly as provided by the Ministry of Health.

## Reproducibility & provenance

Every Parquet file written by pipeline version ≥ 1.1.0 carries a JSON
provenance record in its schema metadata (key `healthbr`): `source_url`,
`source_file`, `source_etag`, `source_size_bytes`, `download_date`,
`pipeline_script`, `pipeline_version` and (≥ 1.2.0) `source_hash_md5_zip` and
`git_commit`. The same facts are recorded per partition in `manifest.json`
(plus SHA-256 and record count of each output file) and per source file in
`data/controle_versao_microdata.csv` in the GitHub repository. Together they
let anyone re-derive a partition from the Ministry's original file and the
exact code commit, and verify that the copy they hold is intact. Months from
the initial bootstrap (pipeline 1.0.0, 2026-02) received the record afterwards
by a metadata-only rewrite (2026-08-18): same content, `pipeline_version` kept
as 1.0.0, `git_commit` inferred from the repository history and flagged
`git_commit_inferred: true` (see `metadata_backfill` inside the record); every
file in the dataset now carries the record. Data are **not** versioned: the R2
copy is the latest publication; revisions by the Ministry replace files, and
the history of *what* was published *when* lives in the version-control CSV's
git log. Full policy and audit recipe:
[docs/policy-reproducibility-pt.md](https://github.com/SidneyBissoli/healthbr-data/blob/master/docs/policy-reproducibility-pt.md).

```r
arrow::read_parquet("part-0.parquet", as_data_frame = FALSE)$metadata$healthbr
```

## Known limitations

1. **Government data, not ours.** Errors in the original data are
   intentionally preserved. No cleaning or correction is applied.
2. **Variable completeness.** Many fields have optional reporting and may
   contain high proportions of empty values or "SEM INFORMACAO".
3. **All fields are strings.** Type casting (Date, integer) must be done by
   the user at analysis time.
4. **Temporal coverage.** Individual-level microdata is available only from
   January 2020. For the 1994–2019 historical series, see the aggregated
   datasets: `sipni-agregados-doses` and `sipni-agregados-cobertura`.
5. **Lag.** The Ministry may take weeks to publish a given month's data.
   The pipeline runs monthly and reflects what is available at the source.
6. **Includes COVID-19 doses since the 2026 republication.** In 2026 the
   Ministry republished the monthly files, and those from 2021 onward now also carry COVID-19 doses, which used to come only in the separate
   COVID source. **Do not add this dataset to `sipni-covid`: the same doses would
   be counted twice.** In the four state-months we compared (2021–2023), over 99%
   of the COVID-19 doses here have the same `co_documento` in `sipni-covid`. For
   routine vaccination only, drop the COVID-19 vaccines by `sg_imunobiologico`.
7. **Four months are incomplete at the source.** We publish what the Ministry
   serves, and its files lack doses, in every state, in these months:

   | Month | What is missing | Alternative |
   |-------|-----------------|-------------|
   | June 2020 | about half of the doses, judging by TabNet | none: the CSV is short too |
   | December 2020 | about half of the doses, judging by TabNet | none |
   | August 2021 | 39% of the COVID-19 doses of the Ministry's panel | none |
   | May 2025 | 82% of the doses (5.9 of 32.7 million records) | the OpenDATASUS CSV is complete |

   The May 2025 file shrank when it was republished on 2026-08-15.
8. **Agreement with the official tabulations.** In the other months from 2021 on,
   the doses are within about 2% of the Ministry's vaccination panel, which leaves
   out doses copied from a vaccination card (`co_origem_registro == "01"`). Some
   doses are recorded twice. The other vaccines in 2020–2022 do not match TabNet.
   [Tables by state and vaccine](https://sidneybissoli.github.io/healthbR/articles/sipni-agreement.html),
   as of 2026-12-19.

## Citation

```bibtex
@misc{healthbrdata,
  author = {Sidney da Silva Pereira Bissoli},
  title  = {healthbr-data: Redistribution of Brazilian Public Health Data},
  year   = {2026},
  url    = {https://huggingface.co/datasets/SidneyBissoli/sipni-microdados},
  note   = {Original source: Ministry of Health / OpenDATASUS}
}
```

## Contact

- **GitHub:** [https://github.com/SidneyBissoli](https://github.com/SidneyBissoli)
- **Hugging Face:** [https://huggingface.co/SidneyBissoli](https://huggingface.co/SidneyBissoli)
- **E-mail:** sbissoli76@gmail.com

---

*Last updated: 2026-12-19*
