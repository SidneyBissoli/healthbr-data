# Referência de Pipelines — healthbr-data

> Manual de operação dos pipelines de produção do projeto healthbr-data.
> Cada pipeline tem sua própria seção com arquitetura, números, comandos
> e particularidades. Novos pipelines devem ser documentados aqui ao
> final da Fase 4 (ver `strategy-expansion-pt.md`).
>
> Criado em 26/fev/2026, a partir do conteúdo operacional do
> `log/status-03.md`.

---

## 1. INFRAESTRUTURA COMPARTILHADA

Todos os pipelines usam a mesma infraestrutura base.

### Cloudflare R2

- Bucket: `healthbr-data`
- Endpoint: `https://5c499208eebced4e34bd98ffa204f2fb.r2.cloudflarestorage.com`
- Custo: ~$0.015/GB/mês, zero egress
- Token: criado em R2 → Manage R2 API Tokens → scope específico ao bucket
- Prefixos por sistema: `sipni/`, `sipni/covid/`, `sim/`, `sinasc/`, `sih/`

### Hetzner VPS

- Bootstrap pesado: CPX42 (8 vCPU, 16 GB RAM, x86 AMD) — $21.99/mês
- Manutenção mensal: CX22 ($3.99/mês) ou criar/destruir sob demanda (~$0.50)
- Location: Nuremberg, Alemanha
- Image: Ubuntu 24.04
- Acesso: SSH com chave ed25519 (`ssh-keygen -t ed25519`)
- **Sempre x86, nunca ARM** — binários pré-compilados para Arrow, polars, etc.

### Conexão Hetzner ↔ R2

- rclone configurado com remote `r2` tipo S3/Cloudflare
- Configuração: `rclone config create r2 s3 provider Cloudflare access_key_id XXX secret_access_key YYY endpoint https://...`
- Teste: `rclone lsd r2:healthbr-data`

---

## 2. COMANDOS ESSENCIAIS

### Setup do servidor (tudo de uma vez)

```bash
apt update && apt install -y r-base r-base-dev libcurl4-openssl-dev libssl-dev libxml2-dev jq python3-pip && curl https://rclone.org/install.sh | bash && pip3 install polars --break-system-packages && apt install -y -V ca-certificates lsb-release wget && wget https://apache.jfrog.io/artifactory/arrow/$(lsb_release --id --short | tr 'A-Z' 'a-z')/apache-arrow-apt-source-latest-$(lsb_release --codename --short).deb && apt install -y ./apache-arrow-apt-source-latest-$(lsb_release --codename --short).deb && apt update && apt install -y libarrow-dev libparquet-dev libarrow-dataset-dev libarrow-acero-dev && Rscript -e "install.packages(c('pacman','here','arrow','dplyr','readr','jsonlite','fs','glue','curl','digest'), repos='https://cloud.r-project.org')" && echo "=== TUDO INSTALADO ==="
```

### Configurar rclone

```bash
rclone config create r2 s3 provider Cloudflare access_key_id XXX secret_access_key YYY endpoint https://5c499208eebced4e34bd98ffa204f2fb.r2.cloudflarestorage.com
```

### Enviar arquivos do PC para servidor

```powershell
scp "caminho\local\arquivo" root@IP:/root/
```

### Se recriar servidor com mesmo IP

```powershell
ssh-keygen -R IP
```

---

## 3. PIPELINE SI-PNI (ROTINA): JSON → Parquet → R2

### Objetivo

Baixar microdados de vacinação do SI-PNI (2020–2026) do S3 do Ministério
da Saúde (OpenDATASUS), converter de JSON para Parquet particionado
(ano/mes/uf), e armazenar no Cloudflare R2 para redistribuição.

### Arquitetura

```
S3 do Ministério (JSON zips)
        ↓ download
VPS Hetzner (processamento temporário)
        ↓ jq (C) + polars (Rust) + Python orquestrador
        ↓ upload via rclone
Cloudflare R2 (armazenamento permanente)
        ↓ leitura via Arrow
Pesquisadores (pacote R sipni)
```

### Números finais

| Métrica | Valor |
|---------|-------|
| Série | jan/2020 – fev/2026 (73 meses) |
| Total de registros | **736.069.544** |
| Tempo de bootstrap | **21,7 horas** (1.303,5 minutos) |
| Taxa | ~33,9M registros/hora |
| Dados fonte | ~130 GB (JSON zips) |
| Estrutura no R2 | `sipni/microdados/ano=YYYY/mes=MM/uf=XX/*.parquet` |
| Script | `scripts/pipeline/sipni-pipeline-python.py` |
| Controle | `data/controle_versao_microdata.csv` |

### Estado atual (16 de dezembro de 2026)

| Métrica | Valor |
|---------|-------|
| Série | jan/2020 – dez/2026 (84 meses) |
| Total de registros | **1.477.492.841** |

O total dobrou porque a fonte mudou, não por duplicação nossa. Em 2026 o
Ministério republicou os arquivos mensais (os que reprocessamos de agosto a outubro), e os de 2021 em
diante passaram a trazer também as doses de COVID-19 (jul/2021: de 2,2 para
9,6 GB, de 12,5 para 53,4 milhões de registros). Conferido em nove amostras
UF/mês: nenhum `co_documento` repetido; em quatro delas, mais de 99% das doses
de COVID têm o mesmo `co_documento` em `sipni/covid/microdados/`. **Somar as
duas bases conta a mesma dose duas vezes.** Maio/2025 encolheu na fonte
(de 31 para 5,9 milhões, republicado em 15/08/2026).

### Evolução do pipeline (lições aprendidas)

#### Versão 1: R no PC local

- **Problema:** R single-threaded, `jsonlite::fromJSON()` lento, parsing de 800MB JSON levava ~4 min por parte
- **Problema:** `unzip()` do R extremamente lento no Windows para arquivos grandes
- **Problema:** OneDrive travava deleção de arquivos temporários (EPERM) → solução: DIR_TEMP fora do OneDrive (`%TEMP%/sipni_pipeline`)
- **Problema:** Espaços no caminho do Windows quebravam `system2("rclone", ...)` → solução: `shQuote()`
- **Problema:** RStudio consumia ~500MB RAM só existindo → solução: rodar via `Rscript` no terminal
- **Velocidade:** ~53 min/mês

#### Versão 2: R no Hetzner (ARM)

- Servidor ARM (CAX21, 8GB) escolhido por custo
- **Problema:** Arrow C++ não tem binário pré-compilado para ARM, compilação demorou >30 min e falhou várias vezes
- **Solução:** Instalar libarrow-dev + libparquet-dev + libarrow-dataset-dev + libarrow-acero-dev via apt, depois `ARROW_USE_PKG_CONFIG=true` para o pacote R detectar
- **Velocidade:** ~42 min/mês (gargalo era parsing JSON no R, não rede)

#### Versão 3: Python no Hetzner (x86) — VERSÃO FINAL

- Servidor x86 (CPX42, 16GB) para ter binários pré-compilados
- **Stack:** jq (C) para parsing JSON + polars (Rust) para DataFrame/Parquet + Python para orquestração
- **Problema:** `jq -c '.[]'` carrega JSON inteiro em memória (~4GB por arquivo de 800MB). Com múltiplos workers, estoura RAM
- **Solução:** `jq -cn --stream 'fromstream(1|truncate_stream(inputs))'` usa memória constante
- **Problema:** polars infere tipo NULL para colunas vazias no início → `got non-null value for NULL-typed column`
- **Solução:** Função `read_ndjson_safe()` que lê a primeira linha, extrai schema, e força tudo como Utf8
- **Velocidade:** ~12 min/mês (4.4x mais rápido que R local)

### Descoberta crítica: múltiplas partes por ZIP

Os ZIPs do Ministério contêm **múltiplos JSONs** paginados em partes de ~400K registros:

- `vacinacao_jan_2021_00001.json` (800MB, 400K registros)
- `vacinacao_jan_2021_00002.json` (800MB, 400K registros)
- ...
- `vacinacao_jan_2021_00017.json` (589MB, ~360K registros)

Um mês pode ter 1 parte (2025+, arquivo único grande) ou 30+ partes (pico COVID 2022). O primeiro pipeline R pegava apenas `list.files(...)[1]`, resultando em dados com apenas 400K registros por mês em vez de milhões. **Sempre listar TODOS os arquivos dentro do zip.**

Para verificar: `unzip(zip_path, list = TRUE)` em R ou `zipfile.ZipFile(path).namelist()` em Python.

### Padrões de URL do Ministério

Dois padrões coexistem no S3:

```
https://s3.sa-east-1.amazonaws.com/ckan.saude.gov.br/PNI/json/vacinacao_{mes}_{ano}.json.zip
https://s3.sa-east-1.amazonaws.com/ckan.saude.gov.br/PNI/json/vacinacao_{mes}_{ano}_json.zip
```

O script tenta ambos via HEAD request. O S3 retorna 403 (não 404) para URLs inexistentes.

### Lógica de sincronização

1. HEAD request em cada mês → obtém ETag + Content-Length
2. Compara com controle CSV local
3. Classifica: novo, atualizado, inalterado, indisponível
4. Processa apenas novos/atualizados
5. Controle CSV persiste entre execuções → retoma de onde parou

### Controle de versão (CSV)

Colunas: `arquivo, etag_servidor, content_length, hash_md5_zip, n_registros, n_partes_json, data_processamento, ano, mes, url_origem`

### Gerenciamento de disco

Nenhum arquivo permanece localmente após processamento:

1. Baixa zip → temp
2. Extrai uma parte → temp
3. Processa → Parquet em staging
4. Upload staging → R2
5. Deleta tudo local

Pico de disco: ~4GB (zip + 1 JSON extraído). Se crashar, zip sobrevive como cache e é reaproveitado.

### Rodar e monitorar

```bash
# Rodar
nohup python3 -u /root/pipeline_rapido.py > /root/pipeline.log 2>&1 &

# Monitorar
tail -f /root/pipeline.log
tail -30 /root/pipeline.log
grep "✓" /root/pipeline.log
cat /root/data/controle_versao_microdata.csv
```

---

### Upload substitui o mês (1.2.2, 18/ago/2026)

Até a 1.2.1 o upload era `rclone copy` do staging: um reprocessamento cujo
conjunto de arquivos difere do anterior (ex.: fev/2026 gerou `part-00001`,
ago/2026 gerou `part-01-00001` para os mesmos meses) deixava os antigos no
R2 e o mês passava a ter linhas duplicadas — aconteceu com 2025-01…2026-02
(8.937 órfãos, apagados à mão em 18/ago após o backfill de metadado). Desde
a 1.2.2 o pipeline faz `rclone sync` do diretório `ano=/mes=` do zip (apaga o
que a nova fonte não gerou) e `copy` para eventuais outros meses no staging.
Metadado: os 79 meses têm o registro `healthbr` (60 por backfill 1.0.0, 19
completados) — ver política §5.

## 4. PIPELINE SI-PNI COVID: CSV → Parquet → R2

### Objetivo

Baixar microdados de vacinação COVID-19 do OpenDATASUS (CSVs por UF no S3),
converter para Parquet particionado (ano/mes/uf), e armazenar no Cloudflare R2.

### Arquitetura

```
S3 do Ministério (CSVs por UF, descompactados)
        ↓ download direto
VPS Hetzner (processamento temporário)
        ↓ polars (Rust) + Python orquestrador
        ↓ upload via rclone
Cloudflare R2 (armazenamento permanente)
        ↓ leitura via Arrow
Pesquisadores (pacote R sipni)
```

### Números finais

| Métrica | Valor |
|---------|-------|
| Unidades | 27 UFs × 5 partes = 135 arquivos CSV |
| Total de registros | **608.311.394** |
| Dados fonte | **291,8 GB** (CSV bruto, descompactado) |
| Tempo de bootstrap | **7,8 horas** (467,2 minutos) |
| Taxa | ~78,0M registros/hora |
| Estrutura no R2 | `sipni/covid/microdados/ano=YYYY/mes=MM/uf=XX/*.parquet` (+ `ano=_invalid/` para datas fora de 2021–presente) |
| Script | `scripts/pipeline/sipni-covid-pipeline.py` |
| Controle | `data/controle_versao_covid.csv` |

### Fonte: portal novo e hash de publicação (18/ago/2026)

O `opendatasus.saude.gov.br` passou a redirecionar para
**dadosabertos.saude.gov.br** (app JS, sem API CKAN). Os CSVs continuam no
S3 (`s3.sa-east-1.amazonaws.com/ckan.saude.gov.br/SIPNI/COVID/uf/uf%3D<UF>/
part-0000N-<HASH>.c000.csv`, 5 partes por UF), mas o `<HASH>` muda a cada
republicação e a publicação anterior **some** (403): mar/2026 `f58e39ef-…`
→ 23/jul/2026 `0656f017-…`. Como o sync-check do COVID conta registros via
Elasticsearch (não olha o S3), a troca passou despercebida até a tentativa de
reprocessamento de 18/ago (135 HEAD 403 → "nada a fazer", rc=0). Desde a
1.2.1 o pipeline resolve o hash em ordem: env `SIPNI_COVID_HASH_PUB` → páginas
de recurso do portal (renderizadas no servidor; regex nos links do S3; ids
em `PORTAL_RECURSOS`) → constante `HASH_PUB_DEFAULT`; imprime a origem no
cabeçalho do log; e **falha** (exit 1) se as 27 UFs estiverem inacessíveis,
em vez de concluir com sucesso. Também desde a 1.2.1 os dois pipelines
Python gravam `pipeline_version`/`git_commit` no CSV de controle (política:
os três artefatos concordam). 

Desde 16/dez/2026 (sync_check 1.6.0) o sync-check também olha o S3: compara
os ETags das 5 partes de cada UF com os do manifesto. O hash vem do portal;
sem portal, do `source_url` do manifesto, e se esses arquivos sumiram é porque
há publicação nova. A API Elasticsearch foi desligada (404): a checagem caía
numa contagem de 10/mar/2026, dizia "27 desatualizadas" sempre e ligava a VPS
a cada rodada. O `veredito.py` voltou a cobrar o atraso do COVID.

### Diferenças em relação ao pipeline de rotina

| Aspecto | Rotina (SI-PNI) | COVID |
|---------|-----------------|-------|
| Formato fonte | JSON array em ZIP | CSV direto (sem compactação) |
| Organização fonte | Por mês (1 ZIP = todos os estados) | Por UF (5 CSVs = todos os meses) |
| Ferramenta de parsing | jq (C) → JSONL → polars | polars direto (`read_csv`) |
| Colunas | 56 | 32 |
| Dependência de jq | Sim | Não |
| Etapa de descompactação | Sim (ZIP) | Não |

### Por que o COVID foi 2,3x mais rápido (registros/hora)

A diferença de performance não é qualidade de código — ambos os pipelines
são bem estruturados. Os fatores, em ordem de impacto:

1. **CSV vs JSON.** polars lê CSV direto em Rust puro, multi-threaded, sem
   intermediários. O JSON exige jq (processo externo em C) para converter
   JSON array → JSONL antes do polars conseguir ler.

2. **Sem descompactação.** Os CSVs COVID estão soltos no S3. O pipeline de
   rotina precisa baixar ZIP, descompactar (~800MB por parte), e só então
   processar.

3. **Menos colunas.** 32 vs 56 campos por registro — menos I/O e parsing.

4. **Sem overhead de paralelismo.** O pipeline de rotina usa
   ProcessPoolExecutor com 3 workers (serialização entre processos,
   contenção de I/O no ZIP). O COVID processa sequencialmente, mas cada
   operação individual é tão rápida que a simplicidade ganha.

### Rodar e monitorar

```bash
# Rodar
nohup python3 -u /root/pipeline_covid.py > /root/pipeline_covid.log 2>&1 &

# Monitorar
tail -f /root/pipeline_covid.log
cat /root/data/controle_versao_covid.csv
```

---

## 5. PIPELINE SI-PNI AGREGADOS DOSES: DBF → Parquet → R2

### Objetivo

Baixar dados agregados de doses aplicadas do antigo SI-PNI (1994–2019)
do FTP do DATASUS (arquivos .dbf), converter para Parquet particionado
(ano/uf), e armazenar no Cloudflare R2 para redistribuição.

### Arquitetura

```
FTP do DATASUS (arquivos .dbf por UF e ano)
        ↓ download via curl
VPS Hetzner (processamento temporário)
        ↓ R: foreign::read.dbf + arrow::write_parquet
        ↓ upload via rclone
Cloudflare R2 (armazenamento permanente)
        ↓ leitura via Arrow
Pesquisadores (pacote R sipni)
```

### Números finais

| Métrica | Valor |
|---------|-------|
| Série | 1994–2019 (26 anos) |
| Arquivos processados | **674** (de 702 possíveis: 27 UFs × 26 anos) |
| Arquivos indisponíveis | 12 (UFs ausentes em 1994–1996) |
| Arquivos vazios | 16 (.dbf esqueleto retornado pelo FTP) |
| Total de registros | **84.022.233** |
| Tempo de bootstrap | **4h40 (279,9 minutos)** |
| Taxa | ~300K registros/hora |
| Dados fonte | ~1,5 GB (.dbf via FTP) |
| Estrutura no R2 | `sipni/agregados/doses/ano=YYYY/uf=XX/part-0.parquet` |
| Script | `scripts/pipeline/sipni-agregados-doses-pipeline-r.R` |
| Controle | `data/controle_versao_sipni_agregados_doses.csv` |

### Diferenças em relação aos pipelines de microdados

| Aspecto | Microdados (rotina/COVID) | Agregados doses |
|---------|--------------------------|------------------|
| Linguagem do pipeline | Python (jq + polars) | **R puro** (foreign + arrow) |
| Formato fonte | JSON/CSV (centenas de MB por arquivo) | .dbf (KB a poucos MB por arquivo) |
| Protocolo de download | HTTPS (S3) | **FTP** |
| Número de colunas | 56 (rotina) / 32 (COVID) | 7 ou 12 (conforme era) |
| Schemas | Único | **Múltiplos** (7 cols na Era 1, 12 cols na Era 2–3) |
| Particionamento | ano/mes/uf | **ano/uf** (sem mês: Era 1 não tem) |
| Gargalo de performance | Parsing (JSON) / I/O (CSV) | **Download FTP** |

### Por que R e não Python

Os arquivos .dbf dos agregados são pequenos individualmente (KB a poucos
MB). O gargalo é o download sequencial do FTP do DATASUS, não o parsing
ou conversão. Nesse contexto, a simplicidade de um pipeline R puro
(`foreign::read.dbf` + `arrow::write_parquet`) supera a vantagem de
performance do Python+polars. A decisão é reversível se necessário.

### Schemas por era

Os dados são publicados com o schema original de cada era, sem fabricar
colunas inexistentes:

- **Era 1 (1994–2003):** 7 colunas — ANO, UF, MUNIC, FX_ETARIA, IMUNO, DOSE, QT_DOSE
- **Era 2–3 (2004–2019):** 12 colunas — + ANOMES, MES, DOSE1, DOSEN, DIFER

`open_dataset(unify_schemas = TRUE)` do Arrow preenche automaticamente
com `null` as colunas ausentes da Era 1. A harmonização fica no pacote R.

### Consolidados excluídos

Os arquivos consolidados (DPNIUF, DPNIBR, DPNIIG) foram excluídos do
pipeline após validação:

- **DPNIIG:** não existe no FTP (status 550)
- **DPNIBR:** redundante — validado com diferença zero contra soma dos
  27 estaduais (DPNIBR98: 976.481 linhas = soma dos estaduais de 1998)
- **DPNIUF:** schema diferente (6 cols, sem MUNIC) e redundante
  (agregação trivial dos dados municipais)

Racional completo em `docs/sipni-agregados/exploration-pt.md`, decisão 9.9.

### Comportamento do FTP do DATASUS

Duas descobertas operacionais:

1. **UFs ausentes não retornam erro.** O FTP entrega um .dbf válido mas
   vazio (0 linhas, ~257 bytes de header). Pipeline detecta por
   `nrow(df) == 0`.

2. **`ftp_response_timeout` não existe no libcurl 8.5 do Ubuntu 24.**
   A opção causava erro silencioso (é engolido pelo tryCatch), fazendo
   todos os downloads falharem. Removida do handle.

### Lógica de sincronização

1. Para cada combinação ano × UF, verifica controle CSV
2. Se já processado → pula
3. Se não → baixa .dbf, lê, converte para character, grava Parquet
4. Upload por lote anual (27 UFs de cada vez)
5. Checkpoint no controle CSV após cada ano → retomável

### Controle de versão (CSV)

Colunas: `arquivo, ano, uf, n_registros, n_colunas, hash_md5,
tamanho_bytes, data_processamento`

### Rodar e monitorar

```bash
# Rodar
nohup Rscript /root/sipni-agregados-doses-pipeline-r.R > /root/pipeline_agregados.log 2>&1 &

# Monitorar
tail -f /root/pipeline_agregados.log
grep "^ANO " /root/pipeline_agregados.log
grep -i "erro" /root/pipeline_agregados.log
cat /root/data/controle_versao_sipni_agregados_doses.csv
```

---

## 6. PIPELINE SI-PNI AGREGADOS COBERTURA: DBF → Parquet → R2

### Objetivo

Baixar dados agregados de cobertura vacinal do antigo SI-PNI (1994–2019)
do FTP do DATASUS (arquivos .dbf), converter para Parquet particionado
(ano/uf), e armazenar no Cloudflare R2 para redistribuição. Adaptado
diretamente do pipeline de doses (seção 5).

### Arquitetura

```
FTP do DATASUS (arquivos .dbf por UF e ano)
        ↓ download via curl
VPS Hetzner (processamento temporário)
        ↓ R: foreign::read.dbf + arrow::write_parquet
        ↓ upload via rclone
Cloudflare R2 (armazenamento permanente)
        ↓ leitura via Arrow
Pesquisadores (pacote R sipni)
```

### Números finais

| Métrica | Valor |
|---------|-------|
| Série | 1994–2019 (26 anos) |
| Arquivos processados | **686** (de 702 possíveis: 27 UFs × 26 anos) |
| Arquivos vazios | 16 (UFs ausentes em 1994–1996) |
| Total de registros | **2.762.327** |
| Tempo de bootstrap | **44 minutos** |
| Taxa | ~3,8M registros/hora |
| Dados fonte | ~50 MB (.dbf via FTP) |
| Estrutura no R2 | `sipni/agregados/cobertura/ano=YYYY/uf=XX/part-0.parquet` |
| Script | `scripts/pipeline/sipni-agregados-cobertura-pipeline-r.R` |
| Controle | `data/controle_versao_sipni_agregados_cobertura.csv` |

### Diferenças em relação ao pipeline de doses (seção 5)

Este pipeline é uma adaptação direta do pipeline de doses. As diferenças
são apenas nos dados, não na lógica:

| Aspecto | Doses (DPNI) | Cobertura (CPNI) |
|---------|:------------:|:----------------:|
| Prefixo arquivo | DPNI | CPNI |
| Eras (schemas) | 3 (7→12→12 cols) | **2** (9→7 cols) |
| Campos exclusivos | ANOMES, MES, DOSE1, DOSEN, DIFER | **POP, COBERT** |
| Dicionário IMUNO | IMUNO.CNV (vacinas individuais) | IMUNOCOB.DBF (indicadores compostos) |
| Registros | 84 milhões | **2,8 milhões** (~30x menor) |
| Tempo de bootstrap | 4h40 | **44 min** (~6x mais rápido) |
| Destino R2 | `sipni/agregados/doses/` | `sipni/agregados/cobertura/` |

### Schemas por era

- **Era 1–2 (1994–2012):** 9 colunas — ANO, UF, MUNIC, FX_ETARIA, IMUNO,
  DOSE, QT_DOSE, POP, COBERT
- **Era 3 (2013–2019):** 7 colunas — ANO, UF, MUNIC, IMUNO, QT_DOSE, POP,
  COBERT (FX_ETARIA e DOSE desaparecem)

`open_dataset(unify_schemas = TRUE)` do Arrow preenche automaticamente
com `null` as colunas ausentes da Era 3.

### Campo COBERT: formato preservado

O campo COBERT (cobertura pré-calculada pelo MS) muda de formato na
transição de 2012 para 2013:

| Período | Tipo no .dbf | Valor no Parquet | Exemplo |
|:-------:|:------------:|:----------------:|:-------:|
| 1994–2012 | numeric (ponto) | `"39.87"` | `as.character(39.87)` |
| 2013–2019 | character (vírgula) | `"64,86"` | preservado como está |

Ambos ficam como string no Parquet, mas com separadores decimais
diferentes. Esta inconsistência é da fonte, documentada para que
pesquisadores saibam. Normalização ficará no pacote R.

### Consolidados excluídos

Mesmo racional do pipeline de doses:

- **CPNIIG:** não existe no FTP ou é vazio (0 linhas)
- **CPNIBR:** redundante — validado com diferença zero contra soma dos
  27 estaduais (CPNIBR98: 49.561 linhas = soma dos estaduais de 1998)
- **CPNIUF:** schema diferente (8 cols, sem MUNIC) e redundante
- **CPNIBR contém dados divergentes:** valores de DOSE extras (D1, D3,
  SD) não presentes nos estaduais, sugerindo processamento adicional

Racional completo em `docs/sipni-agregados/exploration-cobertura-pt.md`,
decisão 9.8.

### Rodar e monitorar

```bash
# Rodar
nohup Rscript /root/sipni-agregados-cobertura-pipeline-r.R > /root/pipeline_cobertura.log 2>&1 &

# Monitorar
tail -f /root/pipeline_cobertura.log
grep "^ANO " /root/pipeline_cobertura.log
grep -i "erro" /root/pipeline_cobertura.log
cat /root/data/controle_versao_sipni_agregados_cobertura.csv
```

---

## 7. COMPARAÇÃO DOS PIPELINES

| Métrica | SI-PNI (rotina) | SI-PNI COVID | Agregados Doses | Agregados Cobertura | **SINASC** |
|---------|-----------------|--------------|-----------------|---------------------|------------|
| Tempo total | 21,7 horas | 7,8 horas | 4,7 horas | 44 min | **117 min** |
| Registros | 736 milhões | 608 milhões | 84 milhões | 2,8 milhões | **85 milhões** |
| Dados brutos | ~130 GB (ZIP) | 292 GB (CSV) | ~1,5 GB (.dbf) | ~50 MB (.dbf) | **~5,4 GB (.dbc)** |
| Taxa | ~33,9M reg/hora | ~78,0M reg/hora | ~300K reg/hora | ~3,8M reg/hora | **~43,6M reg/hora** |
| Formato fonte | JSON em ZIP | CSV direto | .dbf (FTP) | .dbf (FTP) | **.dbc (FTP)** |
| Dependências | Python + jq + polars + rclone | Python + polars + rclone | R + foreign + arrow + rclone | R + foreign + arrow + rclone | **R + read.dbc + arrow + rclone** |

O COVID processou 2,3x mais registros por hora apesar de lidar com 2,2x
mais dados brutos em volume. **Lição: o formato da fonte é o fator
dominante na performance do pipeline**, mais do que volume de dados, número
de colunas, ou estratégia de paralelismo.

Os agregados têm taxa inferior aos microdados porque o gargalo é o
protocolo FTP: conexão sequencial, sem paralelismo, servidores do DATASUS
no Brasil com latência alta desde a Alemanha. O pipeline de cobertura
foi ~10x mais rápido que o de doses apesar de usar a mesma lógica porque
os arquivos CPNI são muito menores (~50 MB total vs ~1,5 GB) e o FTP
responde mais rápido para arquivos pequenos.

---

## 8. VALOR DO PARTICIONAMENTO NO R2

Os dados no R2 estão particionados por `ano/mes/uf`, o que permite queries
filtradas que baixam apenas o necessário. Comparação para obter todos os
dados de uma UF (exemplo: Acre):

| Via | SI-PNI rotina | SI-PNI COVID |
|-----|---------------|--------------|
| **Ministério** | ~131 GB (todos os 73 ZIPs mensais) → **~6h** | ~920 MB (5 CSVs do AC) → **~5-10 min** |
| **R2** | ~200-400 MB Parquet → **~1-2 min** | ~30-60 MB Parquet → **~15 seg** |

Para recortes mais finos (um mês + uma UF), a diferença é ainda mais brutal:
o Ministério não permite filtro server-side, enquanto o R2 com Arrow lê
apenas a partição exata.

---

## 9. DECISÕES ESTRATÉGICAS DE PIPELINE

Decisões que se aplicam a todos os pipelines:

1. **Bucket único `healthbr-data`:** Prefixos para cada sistema (sipni/,
   sipni/covid/, sim/, sinasc/, sih/). Um token, uma config rclone, Arrow
   navega transparentemente.

2. **Publicar dados exatamente como o governo fornece:** Sem decodificar
   campos — dicionários separados. Pesquisadores podem rastrear até a
   fonte original.

3. **Servidor temporário:** Bootstrap pesado em servidor potente, depois
   destroi. Manutenção mensal em servidor mínimo ou sob demanda.

4. **Linguagem do pipeline conforme o gargalo:** Microdados grandes usam
   Python+jq+polars (velocidade de parsing). Agregados pequenos usam R
   puro (simplicidade, gargalo é download FTP). Pacote de consumo será
   em R (público-alvo).

Decisões específicas por pipeline:

5. **JSON em vez de CSV (rotina):** CSVs de 2020-2024 têm artefatos de
   exportação (floats com `.0`, zeros à esquerda perdidos). JSON preserva
   dados originais. *Em retrospecto, CSV com correção dos 5 campos afetados
   teria sido mais eficiente — ver `strategy-expansion-pt.md`, seção sobre
   checklist de trade-offs.*

6. **CSV direto (COVID):** CSVs COVID não têm artefatos de float (tudo entre
   aspas, zeros preservados). Sem alternativa JSON disponível.

---

## 10. TEMPLATE PARA NOVOS PIPELINES

Ao documentar um novo pipeline neste arquivo, usar esta estrutura:

```markdown
## N. PIPELINE [SISTEMA]: [formato] → Parquet → R2

### Objetivo
[Uma frase]

### Arquitetura
[Diagrama ASCII]

### Números finais
[Tabela com série, registros, tempo, taxa, dados fonte, estrutura R2]

### Particularidades
[O que é diferente dos pipelines anteriores]

### Rodar e monitorar
[Comandos bash]
```

---

## 11. SISTEMA DE SINCRONIZAÇÃO (MANIFEST)

Todos os 4 pipelines atualizam automaticamente o `manifest.json` no R2
após cada upload. Isso alimenta o dashboard de sincronização e permite
verificação contínua de integridade.

### Pipelines Python (microdados rotina + COVID)

Usam o módulo compartilhado `scripts/pipeline/manifest_utils.py`:
- `get_r2_client()` — cria cliente boto3 para R2 via variáveis de ambiente
- `update_manifest_partition()` — carrega manifest, atualiza partição, faz upload
- `sha256_file()` — hash SHA-256 dos Parquets de saída
- `collect_output_files()` — varre staging e coleta metadados

Variáveis de ambiente necessárias no Hetzner:
```bash
export R2_ENDPOINT="https://...r2.cloudflarestorage.com"
export R2_ACCESS_KEY_ID="..."
export R2_SECRET_ACCESS_KEY="..."
```

Se as variáveis não existirem, o manifest é silenciosamente ignorado —
os dados são processados normalmente.

### Pipelines R (agregados doses + cobertura)

Usam função `update_manifest_r2()` definida em cada script:
- Carrega manifest existente via `rclone cat`
- Atualiza partições do ano processado
- Faz upload via `rclone copyto`
- Usa `digest::digest(algo = "sha256")` para hash dos Parquets

Não depende de variáveis de ambiente — usa o rclone já configurado.

### Manifests no R2

| Dataset | Caminho no R2 |
|---------|---------------|
| Microdados rotina | `sipni/manifest.json` |
| COVID | `sipni/covid/manifest.json` |
| Agregados doses | `sipni/agregados/doses/manifest.json` |
| Agregados cobertura | `sipni/agregados/cobertura/manifest.json` |

### GitHub Actions

Workflow semanal (`.github/workflows/sync-check.yml`) roda toda segunda
às 3h UTC:
1. Lê manifests do R2
2. Consulta fontes oficiais (HEAD requests)
3. Gera `sync-status.json`
4. Atualiza R2 e HF Space

Dashboard: https://huggingface.co/spaces/SidneyBissoli/healthbr-sync-status

---

## 12. PIPELINE SI-PNI DICIONÁRIOS: CNV/DBF → Parquet → R2

### Objetivo

Converter os dicionários de dados do SI-PNI (arquivos auxiliares do DATASUS)
para Parquet, e publicar junto com os originais no R2 para permitir
decodificação programática dos datasets agregados.

### Arquitetura

```
FTP DATASUS (PNI/AUXILIARES/)
  ↓ curl (download direto, 18 arquivos: 17 .cnv + 1 .dbf)
  ↓ parse_cnv() — parser R para formato TabWin proprietário
  ↓ foreign::read.dbf() — para IMUNOCOB.DBF
  ↓ arrow::write_parquet() — tudo como string, UTF-8
  ↓ rclone copy → R2
```

Linguagem: R puro (arrow, foreign, curl).
Servidor: local (arquivos pequenos, < 1 MB total).

### Números finais

| Métrica | Valor |
|---------|-------|
| Arquivos fonte | 18 (17 .cnv + 1 .dbf) |
| Parquets gerados | 6 (imuno, imunocob, dose, fxet, ano, mes) |
| Originais preservados | 18 (em `originais/`) |
| Tamanho total no R2 | ~84 KB |
| Tempo de execução | < 5 segundos |
| Pipeline | `scripts/pipeline/sipni-dicionarios-pipeline-r.R` |

### Particularidades

- **Formato .cnv (TabWin):** formato proprietário de largura fixa.
  Header declara número de entradas e largura do campo código. Dados
  posicionais: código em posição fixa, label preenchido com espaços,
  source_codes no final (vírgula-separados para mapeamento muitos-para-um).
- **Encoding:** Arquivos fonte em Latin-1; conversão para UTF-8 via
  `rawToChar()` + `iconv()` no nível do arquivo inteiro (antes do
  parsing posicional, para evitar corrupção de caracteres multibyte).
- **Mapeamento muitos-para-um:** O campo `source_codes` pode conter
  múltiplos códigos separados por vírgula (ex.: `88,45` para Hepatite A).
  Reflete mudanças de codificação de vacinas ao longo do tempo.
- **.def excluídos:** 61 arquivos .def são configuração de interface
  TabWin/TabNet, não dicionários de dados. Não publicados.
- **Sem manifesto:** módulo estático (fonte de 2019, sem atualização
  recorrente). Não justifica manifest.json nem sincronização.
- **Sem controle de versão CSV:** pela mesma razão — dados estáticos.

### Rodar e monitorar

```r
# No RStudio, com working directory na raiz do projeto:
source("scripts/pipeline/sipni-dicionarios-pipeline-r.R")
```

Depois, no terminal:

```bash
rclone copy data/exploration/auxiliares/r2_staging/sipni/dicionarios \
  r2:healthbr-data/sipni/dicionarios/ \
  --transfers 16 --checkers 32 --progress

# Verificar
rclone ls r2:healthbr-data/sipni/dicionarios/ --transfers 16 --checkers 32
```

---

## 13. PIPELINE SINASC: DBC → Parquet → R2

### Objetivo

Baixar microdados de nascidos vivos do SINASC (1994 em diante) do FTP do
DATASUS (arquivos .dbc), aplicar schema unificado para harmonizar 12
schemas históricos, converter para Parquet particionado (ano/uf), e
armazenar no Cloudflare R2 para redistribuição.

### Arquitetura

```
FTP do DATASUS (arquivos .dbc por UF e ano)
        ↓ download via curl
VPS Hetzner (processamento temporário)
        ↓ R: read.dbc::read.dbc() + schema unificado + arrow::write_parquet
        ↓ upload via rclone
Cloudflare R2 (armazenamento permanente)
        ↓ leitura via Arrow
Pesquisadores (pacote R healthbR)
```

### Números finais (bootstrap de março de 2026)

| Métrica | Valor |
|---------|-------|
| Série | 1994–2022 (29 anos) |
| Arquivos processados | **783** (de 843 na grade: 29 UFs × 29 anos) |
| Arquivos indisponíveis/vazios | 60 (UFs/anos sem dados no FTP) |
| Total de registros | **85.033.402** |
| Tempo de bootstrap | **117 minutos (~2 horas)** |
| Taxa | ~43,6M registros/hora |
| Dados fonte | ~5,4 GB (.dbc via FTP) |
| Estrutura no R2 | `sinasc/ano=YYYY/uf=XX/part-0.parquet` |
| Script | `scripts/pipeline/sinasc-pipeline-r.R` |
| Controle | `data/controle_versao_sinasc.csv` |

### Estado atual (16 de dezembro de 2026)

| Métrica | Valor |
|---------|-------|
| Série | 1994–2025 (32 anos) |
| Arquivos | **864** (27 UFs × 32 anos, sem lacunas) |
| Total de registros | **92.418.693** (linhas lidas nos Parquets publicados) |
| Conjuntos de colunas distintos | 17, de 20 a 61 colunas |
| Volume | 3,56 GB em .dbc; 1,95 GiB em Parquet |

Os 60 "indisponíveis" do bootstrap não eram lacunas da fonte: a conta dele
somava cópias com nome curto em `ANT/DNRES/` (55) e arquivos `DNBR`/`DNEX`
em `NOV/DNRES/` (5). Os 783 já eram as 27 UFs em todos os 29 anos.

### Diferenças em relação aos pipelines anteriores

| Aspecto | SI-PNI Agregados (.dbf) | SINASC (.dbc) |
|---------|:-----------------------:|:-------------:|
| Formato fonte | .dbf (DBF puro) | **.dbc** (DBF comprimido DATASUS) |
| Ferramenta de leitura | `foreign::read.dbf()` | `read.dbc::read.dbc()` |
| Schemas históricos | 2–3 eras | **12 schemas distintos** |
| Schema unificado | Não (publicação por era) | **Sim** (rename 1994–1995 → moderno) |
| Conversão de datas | Não | **Sim** (YYYYMMDD → DDMMYYYY na era 1994–1995) |
| Volume | ~1,5 GB (doses), ~50 MB (cobertura) | **~5,4 GB** |
| Registros | 84M (doses), 2,8M (cobertura) | **85M** |
| Diretórios FTP | 1 (`PNI/DADOS/`) | **2** (`1996_/Dados/DNRES/` + `1994_1995/Dados/DNRES/`) |
| Prefixo de arquivo | DPNI/CPNI (fixo) | **DN** (moderna) / **DNR** (1994–1995) |

Este é o **primeiro pipeline com formato .dbc** e o primeiro fora do
ecossistema SI-PNI, validando o método de expansão modular definido no
`strategy-expansion-pt.md`.

### Particularidades

**Formato .dbc:** Formato proprietário do DATASUS — compressão sobre DBF.
Leitura via `read.dbc::read.dbc()` (R). O pacote precisa ser instalado
separadamente: `install.packages("read.dbc")`.

**12 schemas históricos:** A DNV (Declaração de Nascido Vivo) evoluiu de
30 campos (1994–1995) para 61 campos (2018 em diante), passando por 12
configurações distintas. Os dados são publicados com o schema original
de cada era — `open_dataset(unify_schemas = TRUE)` do Arrow preenche
automaticamente colunas ausentes com `null`.

**Schema unificado (era 1994–1995):** Os arquivos da era antiga usam
nomenclatura diferente (ex: `LOCAL_OCOR` → `LOCNASC`, `MUNI_OCOR` →
`CODMUNNASC`). O pipeline aplica rename de 20 campos + conversão de
datas (YYYYMMDD → DDMMYYYY) para harmonizar com a era moderna. Campos
locais sem equivalente nacional são mantidos como colunas extras; campos
de controle interno (ETNIA, FIL_ABORT, NUMEXPORT, CRITICA) são
descartados. Mapeamento documentado em `docs/sinasc/exploration-pt.md`,
seção 9.5.

**Dois diretórios FTP:** Era antiga em `1994_1995/Dados/DNRES/` (prefixo `DNR`),
era moderna em `1996_/Dados/DNRES/` (prefixo `DN`). O pipeline seleciona
automaticamente via `info_arquivo(uf, ano)`.

**A pasta `NOV/DNRES/` está congelada (16/dez/2026):** o pipeline e o
sync-check liam dela, com o ano final fixo em 2022. O DATASUS passou a
publicar só em `1996_/Dados/DNRES/`, e 2023, 2024 e 2025 ficaram de fora
enquanto o painel dizia "em dia". A pasta viva também traz 2013 e 2016
revisados: em AC, RR e SE, 2013 ganhou `CONSPRENAT` e teve poucas correções
em `CODANOMAL`; 2016 teve `CODOCUPMAE` e `DTRECORIGA` corrigidos. Os demais
anos de 1996 a 2022 têm o mesmo tamanho nas duas pastas.

**1994–1995 sem `NUMERODN` (decisão do mantenedor, 16/dez/2026):** o DATASUS
republicou os dois anos em `1994_1995/Dados/DNRES/` sem `CODIGO`, o número da
declaração de nascido vivo, que o pipeline publicava como `NUMERODN`; no lugar
há um `contador`. Publicamos o que o Ministério publica hoje, e a coluna saiu
desses dois anos. `ANT/DNRES/` ainda traz o número: não voltar a ler dela.

**`RACCOR` e `NUM_EXPORT` em 1994–1995 (achado de 16/dez/2026):** a fonte
escreve assim nas duas pastas, mas o mapeamento procurava `RACACOR` e
`NUMEXPORT`. Por isso, desde o bootstrap, a raça/cor desses dois anos está
publicada como `RACCOR` (preenchida em 560 de 5.396.300 registros), e
`NUM_EXPORT` não foi descartada (preenchida em 299.872).

**Preliminares:** `PRELIM/DNRES/` (hoje só 2026) não é lido.

**O que baixar vem da listagem do FTP,** sem teto de ano. Saídas: 75 (FTP fora
do ar) e 76 (arquivo publicado que não entrou). Ano cujo upload ou manifesto
falha não entra no controle. Testes: `Rscript scripts/pipeline/sinasc-ftp-test.R`.

**Instalação do `read.dbc` no Hetzner:** O pacote depende de compilação
C. Ver `scripts/pipeline/install-read-dbc.R` para o procedimento de
instalação no servidor.

### Rodar e monitorar

```bash
# Instalar dependência read.dbc (uma vez)
Rscript /opt/sinasc/install-read-dbc.R

# Rodar
nohup Rscript /opt/sinasc/sinasc-pipeline-r.R > /root/pipeline_sinasc.log 2>&1 &

# Monitorar
tail -f /root/pipeline_sinasc.log
grep "^ANO " /root/pipeline_sinasc.log
grep -c "registros" /root/pipeline_sinasc.log
grep -i "erro\|indisponivel" /root/pipeline_sinasc.log
cat /root/data/controle_versao_sinasc.csv | wc -l
```

---

## 14. PIPELINE SIH — RD (AIH REDUZIDA) E SP (SERVIÇOS PROFISSIONAIS)

### Visão geral

O SIH é um **namespace** no R2 (`sih/`), como o `sipni/`: cada tipo de
arquivo do FTP vira um submódulo com prefixo curto, controle de versão,
manifesto e card próprios. Um único script atende todos, selecionado por
`SIH_TIPO`.

| Propriedade | Valor |
|-------------|-------|
| Script | `scripts/pipeline/sih-pipeline-r.R` (env `SIH_TIPO=RD` (default) ou `SP`) |
| Linguagem | R puro (read.dbc + arrow + curl + rclone) |
| Fonte | FTP DATASUS — `.dbc` (era moderna `200801_/Dados/` + era antiga `199201_200712/Dados/`); nome `{TIPO}{UF}{AAMM}.dbc` nas duas eras |
| Submódulos | **RD** — AIH Reduzida: 1 linha = 1 internação, 1992–presente → `sih/rd/`, `data/controle_versao_sih_rd.csv`, id `sih-rd` |
| | **SP** — Serviços Profissionais: 1 linha = 1 ato/procedimento dentro da internação (~11 linhas por AIH; chave `SP_NAIH` = `N_AIH` do RD), 1997–presente → `sih/sp/`, `data/controle_versao_sih_sp.csv`, id `sih-sp` |
| | RJ (AIH rejeitada) e ER (erros) — pequenos, expansões futuras (`sih/rj/`, `sih/er/`) |
| Índice | `sih/README.md` aponta para os submódulos; **não** abrir `s3://healthbr-data/sih/` direto no Arrow (recursaria em rd/ e sp/, schemas diferentes) |
| Particionamento | `sih/<tipo>/ano=YYYY/mes=MM/uf=XX/part-0.parquet` |
| Tipos no Parquet | Tudo string (padrão do projeto) |
| Estratégia de schema | Schema original por arquivo — sem unificação, sem NAs fabricados |

**Histórico:** até 17/ago/2026 o RD morava direto em `sih/ano=…`. Foi
movido (server-side, sem egress) para `sih/rd/` ao iniciar o SP, para
manter o padrão de namespace do `sipni/` antes de a base de usuários
crescer. Quem usava `sih/ano=…` precisa trocar para `sih/rd/ano=…`.

### Números do bootstrap

| Métrica | Sprint 1 (2008–2026) | Sprint 2 (1992–2007) | Total |
|---|---|---|---|
| Arquivos processados | 5.856 | 5.155 | **11.011** |
| Registros | 217.800.186 | 197.572.316 | **415.372.502** |
| Tamanho no R2 | — | — | **16,1 GiB** |
| Tempo | 1.084,7 min (~18h) | ~12–15h | **~30–33h** |
| Schemas distintos | 4 (86, 93, 95, 113 cols) | 10 (35, 39, 41, 42, 52, 60, 68, 69, 75, 86 cols) | **14** |
| Lacunas (indisponíveis no FTP) | 300 (meses futuros 2025–2026) | 19 (Roraima 1995–2000, AC 1994, AP 2007) | 319 |

### Evolução do schema

| Período | Cols | Marco |
|---------|:----:|-------|
| 1992–1993 | 35 | Início da informatização |
| 1994 | 39 | |
| 1995–1997 | 41–42 | CID-9, datas YYMMDD, ANO_CMPT 2 dígitos |
| 1998 | 41 | **Transição:** CID-10, datas YYYYMMDD, ANO_CMPT 4 dígitos |
| 1999–2001 | 52–60 | +UTI, +gestão |
| 2002–2005 | 68–69 | +CNES (2004) |
| 2006–2007 | 75 | |
| 2008–2010 | 86 | **Troca de era FTP**, SIGTAP (10 dígitos), +RACA_COR |
| 2011–2012 | 93 | |
| 2013 | 95 | |
| 2014–2026 | 113 | **Estabilizado** — +DIAGSEC1-9 |

### Particularidades

**Dados preservados como publicados pelo MS:** O pipeline não converte
datas (YYMMDD permanece YYMMDD na era antiga), não remapeia CID-9 para
CID-10, e não normaliza ANO_CMPT de 2 para 4 dígitos. Cada arquivo
Parquet tem exatamente as colunas que o `read.dbc()` retorna.

**Sprints independentes:** A variável `SPRINT` no script controla o
escopo (1 = era moderna 2008+, 2 = era antiga 1992–2007, 3 = full).
Sobrescrevível pela env var `SIH_SPRINT` (a manutenção automatizada usa 3).
O Sprint 2 acumula no mesmo controle de versão e manifesto do Sprint 1.

**Paralelismo por UF (`SIH_WORKERS`):** por padrão (1) o pipeline processa
um `.dbc` por vez — é o modo da manutenção mensal, onde poucos arquivos por
rodada e o FTP lento dominam. Com `SIH_WORKERS=N` (unix; no Windows cai para
1) as UFs pendentes de cada mês são processadas em N workers forkados
(`parallel::mclapply`, `mc.preschedule = FALSE`); cada worker devolve o
mesmo resultado do caminho sequencial e só o processo pai atualiza
contadores, controle e circuit breaker (o motivo do download volta no
resultado). A persistência continua sequencial no pai, uma vez por mês.
Vale para bootstraps/backfills a partir do espelho R2, onde
`read.dbc` + `write_parquet` (CPU) dominam: o bootstrap do SP (18/ago/2026)
fez ~9.400 arquivos em ~8 h single-thread numa cpx42 (8 vCPU). Memória:
cada worker segura o data frame de um arquivo (SP do estado de SP moderno
≈ 2–3 GB de pico) — manter ≤ 4 em 16 GB. Um worker que morrer (OOM, falha
no `read.dbc`) aparece no log como `ERROR in worker` e conta em `n_erros`;
o arquivo fica pendente para a próxima rodada.

**Nomenclatura de arquivos .dbc:** Padrão `{TIPO}{UF}{AA}{MM}.dbc` onde
`AA` = ano com 2 dígitos (ex: `RDDF2401.dbc` = DF, jan/2024;
`SPDF9708.dbc` = SP, DF, ago/1997). Ambas as eras usam o mesmo padrão de
nome, diferindo apenas no diretório FTP. O FTP (IIS) é case-insensitive:
270 arquivos SP da era antiga aparecem em minúsculas na listagem
(`spac0604.dbc`) mas resolvem pelo nome em maiúsculas.

**Submódulo SP (Serviços Profissionais):** medido no FTP em 17/ago/2026:
5.992 arquivos / 45,2 GiB na era moderna (2008–2026, ~3× o RD) + 3.420 /
9,2 GiB na era antiga (jul/1997–2007; o SP **não existe** para 1992–1996).
Três schemas: 16 cols (1997–~2005: `SP_CGCHOSP`, `SP_PTSP_NF`), 18 cols
(~2006–2007: `SP_GESTOR`+`SP_CNES` substituem o CGC; `SP_PTSP`/`SP_NF`
separados) e 36 cols (2008+, estável: +CBO/documento do profissional,
`SP_CIDPRI`/`SP_CIDSEC`, complexidade, financiamento, `SEQUENCIA`/`REMESSA`).
Amostra AC jan/2024: 4.315 AIH → 49.338 linhas (11,4 por AIH).

**Bootstrap via espelho bruto (`SIH_FONTE=r2`):** medido em 17/ago/2026, o
FTP do DATASUS entrega ~2,7 MiB/s e conecta sempre a partir do Brasil, mas
~0,85 MiB/s com timeouts frequentes a partir da VPS em Nuremberg (a rodada
de manutenção daquele dia queimou 9 h em 780 tentativas). Para o SP (54 GiB)
o bootstrap usa duas etapas: (1) no PC, `scripts/maintenance/mirror-sih-raw.sh SP`
lista o FTP, baixa em paralelo, confere tamanho e sobe para
`r2:healthbr-data/_raw/sih/sp/` (retomável; ~7,5 MiB/s ponta a ponta,
upload sobreposto ao download do lote seguinte); (2) na VPS,
`SIH_TIPO=SP SIH_SPRINT=3 SIH_FONTE=r2 Rscript sih-pipeline-r.R` lê os
`.dbc` do espelho via `rclone copyto` em vez do FTP — mesma lógica de
retry/breaker, `source_url` e MD5 continuam os do arquivo original. O
espelho pode ser apagado após o bootstrap (`rclone purge r2:healthbr-data/_raw/sih/sp`);
a manutenção mensal segue no modo `ftp` (poucos arquivos por rodada).

**Lacunas históricas:** 19 arquivos da era antiga não existem no FTP.
15 são de Roraima (jul/1995–mai/2000), estado com informatização tardia.
Os demais são AC fev/1994 e AP out/2007. Essas lacunas são do próprio
Ministério, não falhas do pipeline.

### Rodar e monitorar

```bash
# RD — Sprint 1 (era moderna, 2008–presente)
nohup Rscript sih-pipeline-r.R > sih-sprint1.log 2>&1 &
tail -f sih-sprint1.log

# RD — Sprint 2 (era antiga, 1992–2007) — após Sprint 1
SIH_SPRINT=2 nohup Rscript sih-pipeline-r.R > sih-sprint2.log 2>&1 &

# SP — bootstrap completo (1997–presente) a partir do espelho bruto no R2
#   (antes, no PC: bash scripts/maintenance/mirror-sih-raw.sh SP)
SIH_TIPO=SP SIH_SPRINT=3 SIH_FONTE=r2 SIH_WORKERS=4 nohup Rscript sih-pipeline-r.R > sih-sp.log 2>&1 &
tail -f sih-sp.log

# Monitorar
grep -c "rows" sih-sprint1.log
grep "Upload" sih-sprint1.log | tail -5
ps aux | grep sih-pipeline
```

---

## 15. MANUTENÇÃO AUTOMATIZADA (VPS SOB DEMANDA)

Fecha o ciclo entre detecção de deriva e atualização dos dados: o
sync-check semanal detecta partições `missing`/`outdated` e dispara
automaticamente uma VPS efêmera que roda os pipelines incrementais.

### Arquitetura

```
Segunda 03:00 UTC — sync-check.yml (GitHub Actions, já existente)
  ↓ comparison engine → sync-status.json → R2 + HF Space
  ↓ se missing/outdated > 0 em dataset automatizado
maintenance.yml (GitHub Actions — lançar-e-sair, ~2 min)
  ↓ job guard: se já existir VPS de manutenção ativa, pula o launch e o run
  │   fica VERDE com aviso (dispatch redundante não é falha; desde 07/out/2026)
  ↓ cria VPS Hetzner (cpx42, Nuremberg) a partir do snapshot
  │   rotulado healthbr=maintenance — e TERMINA (não espera: o teto
  │   de 6h/job do GitHub não pode limitar a duração da rodada)
scripts/maintenance/run-maintenance.sh (na VPS, via cloud-init)
  ↓ prepare_maintenance.py: decide pipelines a rodar; poda do controle
  │   de versão as partições outdated de sih/sinasc (pipelines FTP pulam
  │   arquivos já registrados — sem a poda, revisões retroativas do
  │   Ministério nunca seriam reprocessadas)
  ↓ roda pipelines incrementais (sinasc → sipni-microdados →
  │   sipni-covid → sih)
  ↓ commita data/controle_versao_*.csv de volta ao GitHub (PAT)
  │   └── esse push re-dispara o sync-check → dashboard atualizado
  ↓ grava maintenance/last-run.json + last-run.log no R2
  ↓ AUTO-DELEÇÃO: hcloud server delete $(hostname)
maintenance-reaper.yml (cron a cada 3h — backstop)
  ↓ deleta VPS de manutenção desligada ou com > 48h de vida
```

### Datasets automatizados

| Dataset | Detecção de atualização | Forçar reprocessamento |
|---------|------------------------|------------------------|
| sinasc | poda do controle (FTP não tem ETag) | via prepare_maintenance.py |
| sih | poda do controle (idem; `SIH_SPRINT=3`) | via prepare_maintenance.py |
| sipni-microdados | o próprio pipeline (ETag por mês) | automático |
| sipni-covid | o próprio pipeline (ETag por UF) | automático |

Agregados (1994–2019) e dicionários são estáticos e ficam fora da
automação — deriva neles é anômala e pede inspeção manual.

### Metadados de proveniência embutidos (pipeline_version 1.1.0 / 1.2.0)

Desde a versão 1.1.0, cada Parquet gravado pelos 4 pipelines dinâmicos
carrega, no schema metadata do Arrow (chave `healthbr`, valor JSON):
`dataset`, `source_url`, `source_file`, hash MD5 da fonte,
`source_size_bytes`, `download_date`, `pipeline_script` e
`pipeline_version`. Desde a 1.2.0 (18/ago/2026) também `git_commit`, e o
manifesto e o CSV de controle passam a registrar `source_hash_md5`,
`pipeline_script`, `pipeline_version` e `git_commit` por partição/arquivo —
política completa em `docs/policy-reproducibility-pt.md` (reprodutibilidade
obrigatória; sem versionamento de dados; sem retenção de brutos). Arquivos
do bootstrap 1.0.0 do SIH RD e do SINASC receberam o metadado por backfill
em 18/ago/2026 (`scripts/maintenance/backfill-metadata.py`: regrava só o
schema metadata, `git_commit` inferido e marcado `git_commit_inferred`,
manifesto/CSV sincronizados — detalhes na política §5); os do SI-PNI 1.0.0
ganham no reprocessamento natural das revisões da fonte. Leitura:

```r
arrow::read_parquet("part-0.parquet", as_data_frame = FALSE)$metadata$healthbr
```

```python
pl.read_parquet_metadata("part-0.parquet")["healthbr"]
# ou: pyarrow.parquet.read_metadata(f).metadata[b"healthbr"]  — NÃO read_schema():
# nos arquivos escritos pelo polars o registro fica só no key-value do rodapé
```

Todos os dataset cards (`guides/dataset-cards/`) trazem a seção
"Reproducibility & provenance" apontando para a política (18/ago/2026). Os
cards são publicados no HF (README do repo de dataset) e no R2
(`<prefixo>/README.md`) por `scripts/maintenance/publish-cards.py <ids>|--all`
(`--only hf|r2`, `--dry-run`); o mapeamento id → repo HF / prefixo R2 está no
próprio script.

**Período não se digita** (16/dez/2026). `scripts/maintenance/coverage_texts.py`
tira dos CSVs de controle o período do SINASC, do SIH RD, do SIH SP e dos cubos,
e os totais do SINASC, do SIH, do SI-PNI rotina e das doses agregadas, e os escreve nas fichas e nos READMEs. O
`production-health.yml` roda `--strict` todo dia e fica vermelho quando um texto
está atrás dos dados, quando uma frase foi reescrita e a regra não a acha mais,
ou quando a fonte muda o número de colunas. Quem mantém em
dia é o `coverage-texts.yml`, depois de cada sync-check e rebuild dos cubos:
escreve, publica as fichas mudadas no HF e no R2 e commita. O painel do Hugging
Face e a página-índice (`workers/data-index`) calculam o período na hora.

### Setup (uma vez)

1. **Snapshot da imagem base:** seguir o cabeçalho de
   `scripts/maintenance/setup-snapshot.sh` (criar VPS builder → rodar o
   script → snapshot com label `healthbr=maintenance` → deletar builder).
   Refazer o snapshot quando a stack mudar (novo pacote R, etc.).
2. **Secrets no GitHub** (Settings → Secrets → Actions), além dos já
   usados pelo sync-check (`R2_*`, `HF_TOKEN`):
   - `HCLOUD_TOKEN` — Hetzner Cloud Console → projeto → Security →
     API Tokens → Generate (Read & Write).
   - `MAINT_GH_PAT` — fine-grained PAT com Contents: Read and write
     neste repo (para o commit dos controles de versão pela VPS).

### Operação

- **Rodada manual:** Actions → "Maintenance (on-demand VPS)" →
  Run workflow. Ou apenas rodar o sync-check, que dispara se necessário.
- **Acompanhar uma rodada:** `r2:healthbr-data/maintenance/last-run.json`
  (resumo; `started` → em andamento ou morta) e `last-run.log` (log
  completo, gravado ao final). O commit dos controles pelo bot e o
  sync-check subsequente confirmam a conclusão.
- **Sinal de rodada morta:** `last-run.json` parado em
  `{"status": "started"}` com a VPS já removida pelo reaper.
- **Checkpoints (retomada após interrupção):** cada pipeline sobe seu
  controle de versão para `maintenance/checkpoints/` no R2 a cada lote
  concluído (SIH/SINASC: por ano; microdados/COVID: por mês/UF). Uma
  rodada nova restaura os checkpoints existentes antes de começar — só
  refaz o lote em andamento no momento da morte, não a rodada inteira.
  Após uma rodada 100% concluída e commitada, o diretório é limpo.
- **Downloads FTP paralelos (SIH):** `prefetch_mes()` baixa os .dbc
  pendentes do mês com 4 conexões concorrentes (`parallel::mclapply`,
  só em unix) antes do processamento sequencial — o gargalo do SIH é a
  latência do FTP, não a CPU. Arquivos cujo prefetch falhar caem no
  download sequencial com retry de sempre.
- **Conferência por partição (S2, 09/out/2026; sih/rd):** o sync-check não é
  mais só leitura do manifesto. Para cada partição que o LIST do FTP mostrou
  com o **mesmo tamanho** registrado, ele grava em `sih/rd/manifest.json`
  `last_checked_at` (instante do LIST, ISO UTC) e `check_method = "size"`;
  o pipeline SIH, ao (re)processar uma partição, grava `check_method = "md5"`
  (o `.dbc` foi baixado e hasheado agora). Partição `outdated`, `missing` ou
  sem tamanho registrado, e qualquer rodada com o FTP fora do ar, **não
  ganham instante** — o campo afirma conferência feita, nunca tentativa.
  A gravação é condicional (`If-Match` no ETag lido; 412 = o pipeline
  reescreveu o manifesto no meio → relê e reaplica, até 3×), nunca toca
  `last_updated` (edição dos dados, contrato do resumo) e, se falhar, não
  derruba a rodada: fica em `check_marks` do `sync-status.json`. O passo
  seguinte do workflow, `manifest_summary.py`, copia os dois campos para o
  resumo (1.1.0) e os anuncia em `summary.fields` — é o que o `sih-br-mcp` e
  o vigia do portfolio-monitor leem. Por que só o tamanho na rodada semanal:
  conferir o MD5 exige baixar os ~11 mil `.dbc` (dezenas de GB) toda segunda;
  o tamanho sai de um LIST. Datasets habilitados: `CHECK_MARK_DATASETS` em
  `sync_check.py`. Testes: `python scripts/sync/sync_check_marks_test.py`.
  Contrato para o consumidor: `docs/contract-consumers-pt.md` §4 e §4.1.
- **Persistência por mês (SIH):** o pipeline sobe dados + manifesto +
  controle ao fim de **cada mês** (não de cada ano). O SIH é publicado
  mensalmente e o FTP do DATASUS é frequentemente lento: com consolidação
  anual, uma rodada morta dentro de um ano incompleto perdia todas as
  horas gastas nele (aconteceu 3× em ago/2026). Agora cada mês concluído
  é durável imediatamente e a rodada seguinte retoma do mês exato.
  `update_manifest_r2()` aceita `mes` para atualizar só as partições
  daquele mês.
- **FTP fora do ar (SIH) — circuit breaker:** o pipeline classifica cada
  falha de download: *missing* (o servidor respondeu "arquivo não existe" —
  meses futuros, lacunas históricas; desiste na primeira resposta, sem
  retries) ou *transient* (timeout, conexão recusada; retry com backoff).
  Após `SIH_FTP_FALHAS_LIMIAR` (6) arquivos seguidos falhando por motivo
  transitório, sonda o FTP `SIH_FTP_PROBE_TENTATIVAS` (3) vezes com
  `SIH_FTP_PROBE_ESPERA` (300 s) entre elas; se continuar mudo, persiste o
  mês parcial e encerra limpo com **exit 75** (EX_TEMPFAIL). O orquestrador
  registra `sih(ftp-indisponivel)` em `failures`, preserva os checkpoints e
  a rodada seguinte retoma do ponto exato — em vez de queimar horas de
  timeouts até o watchdog de 14h (a rodada de 17/ago gastou >900
  tentativas falhas). O prefetch paralelo devolve o veredito por UF, e o
  fallback sequencial não insiste em arquivos já dados como inexistentes.
  Testes: `Rscript scripts/pipeline/sih-ftp-breaker-test.R`.
- **O que baixar vem da listagem do FTP (SIH, 16/dez/2026):** o pipeline lê
  uma vez os dois diretórios e só pede o que existe e não está no controle.
  Antes ele pedia toda combinação ano × mês × UF ausente do controle: 199
  arquivos do SP e 74 do RD que o DATASUS nunca publicou (SP de 1997-01 a
  1997-05, RR dos anos 90, meses por vir). Na rodada de 14/dez isso custou
  5h07 ao sih-sp antes do primeiro arquivo, e ele morreu no teto de 14 h. As
  conexões também passaram a ser reusadas (uma por worker, não uma por
  arquivo), com 20 s de espera em vez de 60.
- **Rodada incompleta não é sucesso (SIH, 16/dez/2026):** se algum arquivo
  publicado na fonte não entrou, o pipeline sai com **76**. Antes ele saía com
  0: na mesma rodada o sih-rd deixou 20 arquivos para trás e constou como OK.
  Lote cujo upload ou manifesto falha sai do controle e é refeito; e uma
  leitura falha do manifesto aborta o lote, em vez de recomeçar o arquivo.
- **Passadas:** o que falhar é refeito na mesma VPS, 30 min depois, dentro do
  teto de 44 h: até 4 passadas (`PASSADAS`) quando a causa é passageira (75,
  76 ou tempo esgotado) e 2 quando o próprio pipeline quebrou. Eram 2 para
  tudo, e o SINASC tinha teto próprio de 4 h; em 16/dez/2026, com 183 arquivos
  a buscar e o FTP ignorando conexões, ele estourou o teto na primeira e ainda
  deixou arquivos para trás na segunda. `failures` traz o motivo:
  `ftp-indisponivel`, `incompleto`, `tempo-esgotado`, `erro-N`, `sem-tempo`.
- **Vigilância diária (production-health.yml, 16/dez/2026):** a VPS se apaga
  ao terminar e não deixa run vermelho; por isso a falha do sih-sp só existia
  no `last-run.json`. O workflow roda `scripts/maintenance/veredito.py` e
  reprova rodada falha ou morta, sync-check parado, dataset sem medição ou
  partição atrás da fonte há mais de 10 dias (`last_measured_at` e
  `behind_since` do `sync-status.json`). FTP fora do ar numa rodada é só
  aviso. O mesmo workflow roda todo dia a chamada do gate dos cubos
  (`consumer-smoke.sh`), que em dez/2026 ficou 11 dias quebrada sem rodar.
- **Vazios na fonte:** `SPAP0710.dbc` e `SPAC0909.dbc` existem no FTP sem
  nenhum registro; `SIH_EMPTY_AT_SOURCE` (sync_check.py) os tira de
  `missing`, por nome e tamanho.
- **Inspecionar uma rodada:** `bash scripts/maintenance/inspect-last-run.sh`
  resume `last-run.json` + `last-run.log` + checkpoints do R2 (VPS ativa,
  plano, uma linha por pipeline com início/fim/duração/resultado, lotes
  persistidos, tentativas FTP falhas, sinais de kill, fechamento).
  `--live` lê o log direto da VPS em execução (hcloud + ssh); `--file`
  analisa um log local.
- **Custo por rodada:** cpx42 por hora (~€0,04/h × duração) + centavos
  de snapshot/mês. Sem rodadas quando não há deriva.
- **SINASC — anos novos:** entram sozinhos (16/dez/2026): o último ano é o da
  listagem do FTP. Se o DATASUS mudar de pasta outra vez, o
  `production-health.yml` fica vermelho: a partir de julho, o último ano da
  fonte (`last_source_year` do `sync-status.json`) tem de ser pelo menos o
  ano corrente menos 2.
- **sipni-covid:** só roda se `data/controle_versao_covid.csv` existir
  no repo (sem ele o pipeline reprocessaria os ~272 GB do zero). O
  controle do bootstrap vive na VPS antiga em `/root/data/` — commitá-lo
  ao repo habilita a automação para esse dataset.

## 16. PIPELINE SIH-CUBOS: `sih/rd/` (Parquet) → cubos anuais → R2

Dataset **derivado** — a exceção do bucket (docs/project-pt.md §9 vale para
redistribuição; aqui há agregação, decodificação da CID-9 por tabela e
classificação ICSAP). Veio do `sih-br-mcp` em 2026-09-08 (workflow
`rebuild-cubes.yml`, commit `a3284c0`), onde rodou em produção de 06 a 08/09/2026
e produziu os 34 anos (1992–2025, 420,1 M internações, 1,58 GB) hoje no canal.
Receita completa: `scripts/pipeline/sih-cubos/README.md`; card:
`guides/dataset-cards/sih-cubos-README.md`.

### O que produz

Por ano de internação: `sih_causas_<ano>.parquet`, `sih_series_<ano>.parquet`,
`sih_icsap_<ano>.parquet` e o sidecar `sih_provenance_<ano>.json` (partições de
`sih/rd/` lidas com URL/MD5/tamanho/data de download de cada `.dbc`, totais,
versão e commit do builder, eras, moedas). Mais `manifest.json` (SHA-256 de
cada arquivo, das tabelas e dos denominadores) e `tables/*.json` (contrato de
classificação: CID-9 → categoria/capítulo, ICSAP CID-10 e CID-9, universo
csapAIH). Base: `https://data.sidneybissoli.com/sih/cubos/`.

### Denominadores populacionais (`build-population.R`, `build-sih-population.yml`)

Desde 2026-09-08 (item `sih:populacao-no-canal`) o mesmo prefixo traz os
denominadores das taxas por 100 mil do consumidor, assinados no bloco
`population` do manifesto (manifesto 1.2.0): `pop_uf.parquet` (IBGE, Projeção
da População Revisão 2024 — planilha oficial do FTP do IBGE; UF × sexo × idade
simples, 2000..último cubo FECHADO), `pop_municipios.parquet` (DATASUS
POPBR/POPSVS 1991–2024 via `csapAIH::ler_popbr`; município × sexo × faixa
etária), `pop_uf_agregado.parquet` (soma por UF, 1991–1999) e o sidecar
`pop_provenance.json` (`built_at`, `last_year`, fontes, contagens, pacotes).
Regras: nada interpolado; nunca além do último cubo fechado (`POP_UF_ULTIMO_ANO`
constante no script, conferida pelo workflow contra `window_complete` do
canal); município → UF só por soma. Workflow só à mão (`workflow_dispatch`,
~4 min, mesmo concurrency group dos cubos): R + `fulvionedel/csapAIH` (GitHub)
→ gates (34 anos de POPBR, planilha conferida, regra do cubo fechado,
contagens, smoke do consumidor com a população nova, `--verify` com DuckDB)
→ `publish-cubes.sh none "" "" <pasta>`. O `rebuild-sih-cubes.yml` herda o
bloco `population` do manifesto anterior e não o toca. Antes disso a população
só existia na pasta `data/` local do sih-br-mcp e o servidor instalado pelo
npm respondia "Execute build_population.R primeiro" nas taxas.

### Como roda (`.github/workflows/rebuild-sih-cubes.yml`, runner do GitHub)

- **Gatilhos:** cron terça 06:00 UTC (a manutenção de segunda já assentou);
  `workflow_dispatch` com `years`, `ufs`, `force`; e o `sync-check.yml` dispara
  (`gh workflow run`) no evento push dos CSVs de controle — fim da manutenção.
- **Estado = o canal.** Nenhum sidecar no git: `canal-state.mjs` baixa
  manifesto + sidecars publicados; o sidecar anterior é o "antes" do delta e a
  origem das UFs de arquivo. O único commit por run é a linha em
  `data/controle_versao_sih_cubos.csv` (histórico; a carga inicial de 34 linhas
  veio dos sidecars publicados em 08/09/2026).
- **`decide`:** frescor de cada cubo frente a `sih/rd/manifest-summary.json`,
  medido com o `scripts/freshness-check.mjs` do consumidor de referência
  (checkout de `SidneyBissoli/sih-br-mcp`, público); autoteste do gate de
  delta; escolhe os anos (manual > force > atrás > nada; 2 por rodada).
- **`build`:** R + healthbR main + arrow (RSPM); `rebuild-cubes.R`; gate 1
  (contagem por partição = manifesto de `sih/rd/`); gate 2 `cube-delta.mjs`
  (partição perdida sem retirada, queda > 1 %, janela regredida, escopo);
  gate 3 smoke stdio do sih-br-mcp sobre os cubos novos; `publish-cubes.sh`
  (`cubes-manifest.mjs --verify` com DuckDB; cubos → tabelas → manifesto por
  último; `Content-Length` conferido pelo domínio).
- **Limites:** 2 anos por run (memória), 20–35 min por par; fila 1 + 1.
- **Segredos:** `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`, `R2_ENDPOINT` (os
  do sync-check). Nenhum PAT: o consumidor é público.

### Reprodução das tabelas

```bash
cd scripts/pipeline/sih-cubos
bash tables/generators/fetch-insumos.sh        # TAB_SIH_199201-199712.zip (canal ou FTP) → insumos/tab/
python tables/generators/estudo-1992-1997-cnv.py
python tables/generators/cid9-tables.py        # tables/cid9-codes.json, cid9-chapters.json
python tables/generators/csap-universe-tables.py
```

`csap-groups.json` (Portaria 221/2008) e `csap-groups-cid9.json` (lista CID-9
derivada) são de autoria, não gerados. O sih-br-mcp embarca cópias em
`src/data/` e confere o SHA-256 no CI contra `manifest.json.tables`.

# Rodar
gh workflow run rebuild-sih-cubes.yml -f years=2025             # um ano
gh workflow run rebuild-sih-cubes.yml -f years=2026 -f ufs=all  # ano NOVO
# Monitorar
gh run list --workflow rebuild-sih-cubes.yml --limit 5
node scripts/pipeline/sih-cubos/canal-state.mjs --out state     # o que está publicado

---

*Última atualização: 16/dez/2026 — §13 SINASC 1994–2025 completo, na pasta viva do FTP, sem teto de
ano; §15 SIH pela listagem do FTP, saída 76, até 4
passadas e production-health.yml; 09/out/2026 — §15 conferência por partição (S2): o sync-check
grava `last_checked_at`/`check_method` em `sih/rd/manifest.json` com `If-Match`, o
pipeline SIH grava `"md5"` ao reprocessar, o resumo 1.1.0 anuncia os campos;
07/out/2026 — §15 maintenance.yml: a guarda de VPS ativa
virou o job `guard`, que pula o `launch` em vez de sair com exit 1 (dispatch
redundante deixava o run vermelho); 08/set/2026: §16 denominadores populacionais no canal
(`build-population.R`, `build-sih-population.yml`, manifesto 1.2.0 com bloco
`population`); §16 pipeline `sih-cubos` (produtor dos
cubos anuais do SIH migrado do sih-br-mcp; estado = canal; tabelas de
classificação assinadas no manifesto; `controle_versao_sih_cubos.csv`;
sync-check dispara `rebuild-sih-cubes.yml` em vez do repository_dispatch);
18/ago: `SIH_WORKERS` (UFs de um mês em
paralelo, opt-in), `publish-cards.py`, seção de reprodutibilidade em todos os
cards, `backfill-metadata.py` (metadado nos Parquets 1.0.0 do SIH RD/SINASC),
COVID 1.2.1 (portal novo, hash de publicação descoberto, CSV com versão/commit),
1.2.2 nos dois pipelines Python (upload substitui a partição — órfãos duplicavam linhas),
backfill da rotina SI-PNI concluído;
17/ago: SIH vira namespace (`sih/rd/`,
`sih/sp/`), pipeline parametrizado por `SIH_TIPO`, submódulo SP; circuit
breaker do FTP no SIH + inspect-last-run.sh; SIH persiste por mês (11/ago); seção 15 (manutenção
automatizada); metadados de proveniência embutidos (pipelines 1.1.0);
`SPRINT` do SIH sobrescrevível via env var.*
