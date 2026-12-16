# Contrato de consumo dos dados healthbr-data

> O que um consumidor (o pacote R `healthbR`, DuckDB, Python/Arrow, um auditor)
> pode assumir sobre o que está no bucket R2 `healthbr-data` — e o que **não**
> pode. É a fonte da verdade para quem lê; quem publica (pipelines) é obrigado
> a manter estas garantias (ver `policy-reproducibility-pt.md` §4).
>
> Criado em 18/ago/2026 a partir das decisões do SIM (`sim/exploration-pt.md` §9)
> e da política de reprodutibilidade. Consumidor de referência:
> `healthbR` (`inst/healthbr-data-integration.md` naquele repositório).

---

## 1. Acesso

- Endpoint S3: `https://5c499208eebced4e34bd98ffa204f2fb.r2.cloudflarestorage.com`,
  bucket `healthbr-data`, região `auto`; credenciais **públicas somente-leitura**
  no `README.md`. Egress gratuito.
- Leitura recomendada: `arrow::open_dataset("s3://healthbr-data/<prefixo>/",
  unify_schemas = TRUE)` ou DuckDB `read_parquet('s3://…/**/*.parquet',
  hive_partitioning = true, union_by_name = true)`.
- Download individual sem S3: `https://pub-99d9e1a3f5c542178d04efbddf1bba97.r2.dev/<chave>`.

## 2. Layout — estável, é API pública

| Dataset (id plano) | Prefixo | Partição | Chave no manifesto |
|---|---|---|---|
| `sipni-microdados` | `sipni/microdados/` | `ano=YYYY/mes=MM/uf=XX/` | `YYYY-MM` |
| `sipni-covid` | `sipni/covid/microdados/` | `ano=YYYY/mes=MM/uf=XX/` | `XX` (UF) |
| `sipni-agregados-doses` / `-cobertura` | `sipni/agregados/{doses,cobertura}/` | `ano=YYYY/uf=XX/` | `YYYY-XX` |
| `sipni-dicionarios` | `sipni/dicionarios/` | arquivos planos | — |
| `sinasc` | `sinasc/` | `ano=YYYY/uf=XX/` | `YYYY-XX` |
| `sih-rd` / `sih-sp` | `sih/rd/`, `sih/sp/` | `ano=YYYY/mes=MM/uf=XX/` | `YYYY-MM-XX` |
| `sim-dores` (planejado) | `sim/dores/` | `ano=YYYY/uf=XX/` | `YYYY-XX` |
| `sim-dofet` (planejado) | `sim/dofet/` | `ano=YYYY/` | `YYYY` |

Regras: um sub-dataset nunca fica aninhado sob um prefixo que já contém `ano=`
(Arrow recursaria); cada partição tem `part-0.parquet` (ou `part-NNNNN.parquet`
nos Python); `manifest.json` e `README.md` na raiz do prefixo — **exceção legada**: o
manifesto dos microdados SI-PNI está em `sipni/manifest.json` (não em `sipni/microdados/`).

## 3. Conteúdo dos Parquets — o que é garantido

1. **Todas as colunas são string** (`Utf8`). Tipagem é responsabilidade do
   consumidor (`healthbR::…(parse = TRUE)` faz isso).
2. **Nenhuma transformação de valor**: sem recodificação, sem normalização de
   datas, sem remapeamento de CID, sem apara além da que o leitor da fonte faz
   (`read.dbc`/`foreign` apara espaços e devolve NA para vazio; polars idem).
3. **Nenhuma unificação de schema entre eras** — cada Parquet tem o schema do
   arquivo-fonte de que veio. Exceções documentadas: SINASC 1994–95 (rename
   para a nomenclatura moderna) e, **provisoriamente**, SINASC
   `contador`→`CONTADOR` (pendente de reversão — ver §5.2). Consequência: ao
   abrir vários anos, use `unify_schemas`/`union_by_name`; colunas ausentes num
   ano vêm NA.
4. **Metadado embutido** em cada Parquet: chave `healthbr` do schema metadata,
   JSON com `dataset`, `source_url`, `source_file`, `source_hash_md5`,
   `source_size_bytes`, `download_date`, `pipeline_script`, `pipeline_version`,
   `git_commit` e, nos datasets com preliminares (SIM), `source_status`
   (`final` | `preliminar`). Arquivos do bootstrap 1.0.0 do SIH RD/SINASC têm o
   metadado por backfill (`git_commit_inferred: true`).
   ```r
   pq <- arrow::read_parquet(f, as_data_frame = FALSE)
   jsonlite::fromJSON(pq$metadata$healthbr)
   ```

## 4. `manifest.json` — o índice que o consumidor deve ler

```json
{
  "manifest_version": "1.0.0", "dataset": "sim/dores",
  "last_updated": "…Z", "pipeline_version": "1.2.0", "git_commit": "<sha>",
  "partitions": {
    "2025-AC": {
      "source_url": "ftp://…/PRELIM/DORES/DOAC2025.dbc", "source_file": "DOAC2025.dbc",
      "source_size_bytes": 358745, "source_hash_md5": "…", "source_status": "preliminar",
      "source_etag": null, "source_last_modified": null,
      "processing_timestamp": "…", "pipeline_script": "…", "pipeline_version": "1.2.0",
      "git_commit": "<sha>",
      "output_files": [{"path": "sim/dores/ano=2025/uf=AC/part-0.parquet",
                        "size_bytes": 1, "sha256": "…", "record_count": 4219}],
      "total_records": 4219, "total_size_bytes": 1
    }
  }
}
```

Garantias: uma entrada por partição publicada; `total_records` = linhas do
Parquet; `source_hash_md5` = MD5 do arquivo-fonte no momento do processamento;
`source_status` presente onde há preliminares (ausente = final). O manifesto é
atualizado **na mesma operação** que sobe os dados. Ler o manifesto (≈ KB) é a
forma barata de saber o que existe, o que é preliminar e quando foi processado —
antes de abrir o dataset.

**Conferência por partição — `last_checked_at` e `check_method` (sih/rd, desde
2026-10-13).** Para um consumidor que redistribui o dado, a pergunta não é "quando
foi baixado" e sim "até quando se sabe que é IGUAL ao original". Esses dois campos
respondem isso por partição: `last_checked_at` (ISO-8601 UTC, `AAAA-MM-DDTHH:MM:SSZ`)
é o instante da última vez que o espelho conferiu a partição igual à fonte, e
`check_method` diz como — `"size"`: o tamanho do arquivo no LIST do FTP do DATASUS
era igual ao registrado (sync-check semanal, segunda 03:00 UTC); `"md5"`: o `.dbc`
foi baixado e teve o MD5 calculado naquele instante (a manutenção reprocessou a
partição; é a conferência mais forte, e `source_hash_md5` é desse download).
Garantias: o campo afirma conferência **feita**, nunca tentativa — rodada com o FTP
fora do ar não grava nada; partição `outdated` não ganha instante novo até ser
reprocessada; os campos estão **ausentes** (não `null`) numa partição nunca
conferida depois de 2026-10-13. A gravação pelo sync-check não altera
`last_updated` — ele continua sendo a edição dos **dados**, que é o contrato do
resumo (§4.1). Hoje só `sih/rd` recebe as marcas (`CHECK_MARK_DATASETS` em
`scripts/sync/sync_check.py`); `sih/sp` e os demais entram pelo mesmo código.

### 4.1 `manifest-summary.json` — o resumo para checar frescor (sih/rd, desde 2026-09-06)

Ao lado do manifesto do SIH-RD há `sih/rd/manifest-summary.json` (~3,4 MB contra
11,3 MB): o **mesmo cabeçalho** (`manifest_version`, `dataset`, `last_updated`,
`pipeline_version`), um bloco `summary` (`version`, `generated_at`, `source`,
`fields`) e, por partição, só `source_hash_md5`, `source_size_bytes`,
`processing_timestamp`, `last_checked_at`, `check_method` (os dois últimos desde a
versão 1.1.0 do resumo, 2026-10-13; ausentes numa partição nunca conferida — ver §4)
e `output_files[].sha256`. Serve a quem gerou um produto derivado e precisa saber
**se** uma partição mudou (reedição no Ministério = MD5/tamanho; pipeline
regenerou = SHA-256; partição retirada = chave ausente) e **até quando se sabe que
ela é igual ao original** (`last_checked_at`), não tudo sobre ela. `summary.fields`
é a lista dos campos que cada partição pode trazer — é o anúncio que um consumidor
(e o vigia do portfolio-monitor) lê no primeiro KB para saber que um campo novo
existe. É regravado pelo sync-check a cada rodada
(`scripts/sync/manifest_summary.py`), logo depois de o manifesto mudar — o
contrato é o `last_updated` idêntico: confira-o contra o do manifesto (um `GET`
com `Range: bytes=0-511` basta) e, se o resumo estiver atrás, leia o manifesto
inteiro. Consumidor de referência: o job `decide` de
`rebuild-sih-cubes.yml` (pipeline `sih-cubos` deste repositório), que mede o frescor
dos cubos publicados com o `scripts/freshness-check.mjs` do `sih-br-mcp`.

**`sih/cubos/manifest.json` (1.4.0) e o que o consumidor pode assumir.** Além de
`years` (um bloco por ano com `built_at`, `window_complete`, `records_in_cube` e
`files.{causas,series,icsap,provenance}` com `name`, `size_bytes`, `sha256`) e de
`tables` (SHA-256 de cada `tables/*.json`), o manifesto traz, desde 2026-09-08, o
bloco **`population`**: `built_at`, `builder_version`, `last_year` (último ano de
`pop_uf`, sempre ≤ maior ano com `window_complete = true`), `rule`, `sources[]`
(`file`, `name`, `agency`, `url`, `years`) e `files.{pop_uf,pop_uf_agregado,
pop_municipios,provenance}` no mesmo molde dos cubos. Os quatro arquivos vivem no
mesmo prefixo dos cubos (`<base_url><name>`); o consumidor baixa e confere pelo
SHA-256 exatamente como faz com um ano, e `pop_provenance.json` diz a safra. O bloco
pode ser `null` num manifesto anterior à população — o consumidor que precisa dela
trata a ausência como "sem denominador", nunca como erro do canal. Esquemas:
`pop_uf` (`year, uf, sex M/F, age 0–90, population`), `pop_municipios` (`year, source,
municipality_code, uf, sex M/F/total, age_group, population`; `age_group` nulo = idade
ignorada na fonte), `pop_uf_agregado` (`year, uf, sex, age_group, population`).

**Os blocos de PRÉ-AGREGADOS: `icsap_summary` (1.3.0, 08/09) e `causas_summary`
(1.4.0, 10/09).** São atalhos DERIVADOS dos cubos publicados — nunca uma segunda
fonte. Cada bloco traz `built_at`, `builder_version`, `derived_from` (um sha256 por
ano) e `files.{resumo,estratos,provenance}`, com `estratos` indexado por ano; os
arquivos vivem no mesmo prefixo e se baixam e conferem como um ano de cubo.

| Bloco | Resumo (um arquivo, todos os anos) | Estratos (por ano) | Derivado de |
|---|---|---|---|
| `icsap_summary` | `sih_icsap_resumo.parquet`: `universe, year, uf, cid_revision, csap_group, n_icsap, total_days, total_value, deaths, n_total` | `sih_icsap_estratos_YYYY.parquet`: chaves cruas do estrato + `n_total` | `files.icsap` do ano |
| `causas_summary` | `sih_causas_resumo.parquet`: `year, uf, cid_chapter, cid_revision, is_csap, exclusion, n, days, value, deaths` | `sih_causas_estratos_YYYY.parquet`: o mesmo grão MAIS `sex, age_group, race` | `files.causas` do ano |

**Contrato de frescor, que o consumidor DEVE aplicar ano a ano:** use o resumo de um
ano apenas se `derived_from[ano]` for igual ao `sha256` do cubo daquele ano em
`years[ano].files.<cubo>`. Quando um rebuild republica um ano e a derivação ainda não
rodou, esse ano fica com resumo velho — o consumidor cai no cubo, que continua certo.
Bloco `null` ou ausente é manifesto anterior ao recurso, não erro do canal.

Nos estratos de causas, `age_group` usa **as mesmas faixas de `pop_uf_agregado`**
(`0-4` … `75-79`, `80 e +`), e é NULO para idade ausente ou negativa — essa linha
entra no total e fica fora de qualquer recorte etário. Um recorte por idade só é
atendível pelo pré-agregado se começar em múltiplo de 5 e terminar em 4 ou 9, ou for
80 e mais; fora disso, leia o cubo. `month`, `cid_group` (categoria CID de 3 dígitos)
e `csap_group` NÃO estão no pré-agregado de causas: existem só no cubo.

**Cache de borda e objetos reescritos no lugar (medido em 2026-09-08).** Tudo em
`sih/cubos/` é reescrito com o MESMO nome a cada rebuild, e a borda do domínio honra o
`Cache-Control` do objeto. Com `max-age=86400` (até 08/09) um consumidor recebeu o
`sih_series_2023.parquet` do build anterior (`cf-cache-status: HIT`, `Age` 15 h; 36.047
bytes) enquanto o manifesto — que tem `max-age=300` — já assinava o novo (36.352 bytes),
e a verificação por SHA-256 falhou. Desde 08/09 os dados sobem com `max-age=300` como o
manifesto (o egresso do R2 é grátis; a borda só ganha latência). Regra para o consumidor
que verifica pelo manifesto: **anexe `?v=<sha256 do manifesto>` à URL do arquivo** — a
query entra na chave de cache, então versão nova = URL nova, nunca a cópia velha (é o que
o `sih-br-mcp` faz em `src/cache.ts`). Quem lê por URL sem verificar (`arrow::read_parquet(url)`,
`pandas.read_parquet(url)`) pode estar até 5 min atrás do manifesto após um rebuild.

## 5. Notas por dataset que o consumidor precisa conhecer

### 5.1 SIM (`sim/dores`, `sim/dofet`) — ver `sim/exploration-pt.md`
- Eras: CID-9 1979–1995 (`DATAOBITO` AAMMDD — dia `00` até 1990, só AAMM em 1991;
  `MUNIRES` 7 dígitos; `OCUPACAO` 3 dígitos; `INSTRUCAO`, `ESTCIVIL`) vs CID-10
  1996+ (`DTOBITO`/`DTNASC` DDMMAAAA; `CODMUNRES` 7 dígitos até 2005 e **6 a partir
  de 2006**; `OCUP` CBO 5→6 dígitos em 2006). `IDADE` (unidade+quantidade) é
  estável desde 1979. `LINHAA–LINHAII` vazias em 1996–1998.
- `contador` (1979–2005, 2009–2010) e `CONTADOR` (2006–2008, 2011+) são a mesma
  coluna com caixa diferente; o consumidor coalesce (`dplyr::coalesce`) se precisar.
  DuckDB `union_by_name` funde sozinho. Não é o número da DO — `NUMERODO` **não
  existe** nos arquivos públicos.
- `dores` = óbitos **não fetais** por UF de **residência**; fetais só em `dofet`
  (arquivo nacional, sem `uf=`).
- **Preliminares**: anos em `PRELIM/` do DATASUS entram no mesmo prefixo, marcados
  `source_status = "preliminar"` (metadado + manifesto + CSV de controle). Ano
  final N é publicado pelo Ministério em dez/N+1; até lá N e N+1 são preliminares
  e podem ser regravados a qualquer momento (o Parquet é substituído, sem
  histórico). Contrato com o `healthbR`: argumento `preliminary = FALSE` por
  padrão (exclui anos preliminares lendo o manifesto), aviso quando o retorno
  contém preliminar, coluna/atributo de status, função `*_status()` e vinheta
  com o calendário.

### 5.2 SINASC (`sinasc/`)
- 1994–95 renomeado para a nomenclatura moderna (documentado no card).
- 1994–95 **sem `NUMERODN`** desde 16/dez/2026: o DATASUS republicou os dois
  anos sem o número da declaração, e o canal acompanha a fonte. Os demais
  valores são idênticos (5.396.300 linhas conferidas, 27 UFs).
- 1994–95: a raça/cor está em `RACCOR`, como a fonte escreve, e não em `RACACOR`.
- Nenhum ano traz `NUMERODN`.
- Só anos definitivos. O último ano é o último da fonte: ler o manifesto, não
  fixar um ano no código.
- `contador`→`CONTADOR` unificado pelo pipeline **hoje**; decisão de 18/ago/2026:
  reverter para publicar como na fonte (igual SIM/SIH) — quando isso acontecer,
  os anos 1996–2017 passam a ter `contador` minúsculo. Consumidores devem
  coalescer as duas caixas desde já para não quebrar.

### 5.3 SIH (`sih/rd`, `sih/sp`)
- Transição 1998 (CID-9→10, datas AAMMDD→AAAAMMDD, `ANO_CMPT` 2→4 dígitos), SIGTAP
  em 2008, 113 colunas desde 2015; SP com 3 schemas (16/18/36 cols). Nada
  convertido. Ver `sih/exploration-pt.md`.

### 5.4 SI-PNI
- Microdados 2020+ da origem JSON (sem artefatos `.0`); agregados 1994–2019 estáticos.

## 6. O que o consumidor NÃO pode assumir

- Que o dado de uma partição é o mesmo de ontem: revisões da fonte substituem o
  Parquet (política sem versionamento). Cache local deve ser invalidado por
  `source_hash_md5`/`processing_timestamp` do manifesto, não por nome de arquivo.
- Que existe histórico de versões ou os arquivos-fonte no R2 (`_raw/` é
  transitório de bootstrap).
- Que a lista de colunas é a mesma entre anos (ver §3.3).
- Que o `sync-status.json` é histórico — é sobrescrito a cada rodada.

## 7. Como este contrato evolui

Mudanças aqui exigem: bump de `PIPELINE_VERSION` do(s) pipeline(s) afetado(s),
nota no card do dataset, entrada neste documento com data, e aviso no
`inst/healthbr-data-integration.md` do `healthbR`. Layout de partição e
"tudo string" não mudam.

*Última atualização: 09/out/2026 — §4 conferência por partição (`last_checked_at`,
`check_method`) e §4.1 resumo 1.1.0 com os dois campos anunciados em `summary.fields`;
anterior 10/set/2026.*
