# ==============================================================================
# sih-pipeline-r.R — Pipeline: DBC (FTP DATASUS) → Parquet → R2
# ==============================================================================
#
# Production pipeline for SIH/SUS microdata (Sistema de Informações
# Hospitalares do SUS). One script, two file types, selected by SIH_TIPO:
#
#   RD — AIH Reduzida (default): one row per admission, 1992–present.
#        R2 prefix sih/rd/, control data/controle_versao_sih_rd.csv
#   SP — Serviços Profissionais: one row per act/procedure inside an
#        admission (~11 rows per AIH), 1997–present. R2 prefix sih/sp/,
#        control data/controle_versao_sih_sp.csv. Joins RD via SP_NAIH = N_AIH.
#
# For each UF × year × month combination:
#   1. Downloads .dbc from DATASUS FTP
#   2. Reads with read.dbc::read.dbc()
#   3. Converts all fields to character (project standard: all-string Parquet)
#   4. Writes as Hive-partitioned Parquet (ano=/mes=/uf=/)
#   5. Uploads to R2 via rclone
#   6. Updates version control CSV and manifest.json
#
# Schema evolution — RD (~14 distinct schemas, 35–113 columns):
#   1992–1997: 35–42 cols — CID-9, dates YYMMDD, ANO_CMPT 2-digit
#   1998:      41 cols    — CID-10, dates YYYYMMDD, ANO_CMPT 4-digit (major transition)
#   1999–2003: 52–60 cols — +UTI, +gestão fields
#   2004–2007: 69–75 cols — +CNES
#   2008:      86 cols    — Era change, SIGTAP (10-digit), +RACA_COR
#   2012:      93 cols
#   2015–2026: 113 cols   — Stabilized (+DIAGSEC1-9)
# Schema evolution — SP (3 distinct schemas, 16–36 columns):
#   1997–~2005: 16 cols   — SP_CGCHOSP (CGC do hospital), SP_PTSP_NF
#   ~2006–2007: 18 cols   — SP_GESTOR + SP_CNES replace SP_CGCHOSP; SP_PTSP/SP_NF split
#   2008–2026:  36 cols   — Era change: +CBO/doc do profissional, CID pri/sec,
#                            complexidade, financiamento, SEQUENCIA/REMESSA
#
# Strategy: Schema unificado by superset (Arrow unify_schemas). Columns
# absent in earlier eras appear as NULL. Data preserved exactly as published
# by the Ministry of Health — no date conversions, no CID remapping.
#
# Sprint approach:
#   Sprint 1 (default): Era moderna 2008–present (5,858 RD / 5,992 SP files)
#   Sprint 2:           Era antiga  1992–2007 RD (5,165) / 1997–2007 SP (3,420)
#   Sprint 3:           Both eras (used by the maintenance automation)
#   Set SPRINT below (or env SIH_SPRINT) to control scope.
#
# Runtime knobs (env): SIH_TIPO (RD|SP), SIH_SPRINT (1|2|3), SIH_FONTE
#   (ftp|r2 — raw mirror, bootstraps), SIH_WORKERS (1 = sequential; N =
#   UFs of each month processed in N forked workers, unix only), and the
#   FTP circuit breaker SIH_FTP_FALHAS_LIMIAR / SIH_FTP_PROBE_TENTATIVAS /
#   SIH_FTP_PROBE_ESPERA (see below).
#
# Sources (TIPO = RD | SP):
#   Era moderna: ftp://.../SIHSUS/200801_/Dados/{TIPO}{UF}{AAMM}.dbc
#   Era antiga:  ftp://.../SIHSUS/199201_200712/Dados/{TIPO}{UF}{AAMM}.dbc
#   The FTP (IIS) is case-insensitive: some legacy SP files are listed in
#   lowercase (spac0604.dbc) but resolve with the uppercase name.
#
# References:
#   - docs/sih/exploration-pt.md (exploration & decisions)
#   - docs/reference-pipelines-pt.md (shared infrastructure)
#   - docs/strategy-expansion-pt.md (module lifecycle)
#
# ==============================================================================

# --- Packages -----------------------------------------------------------------

if (!require("pacman")) install.packages("pacman")
pacman::p_load(
  read.dbc,
  arrow,
  dplyr,
  readr,
  fs,
  glue,
  curl,
  digest,
  jsonlite
)

# --- Configuration ------------------------------------------------------------

#' SPRINT: which era to process
#'   1 = Era moderna (2008–present) — default, run first
#'   2 = Era antiga  (1992–2007)    — run after Sprint 1
#'   3 = Full (1992–present)        — both eras in one run
#' Overridable via env var SIH_SPRINT (the maintenance automation uses 3).
SPRINT <- as.integer(Sys.getenv("SIH_SPRINT", "1"))

#' TIPO: which SIH file type this run processes (env var SIH_TIPO)
#'   RD = AIH Reduzida (default) — 1992–present
#'   SP = Serviços Profissionais   — 1997–present
TIPO <- toupper(Sys.getenv("SIH_TIPO", "RD"))
TIPO_CFG <- list(
  RD = list(label = "AIH Reduzida (RD)",           ano_inicio = 1992L,
            r2_prefix = "sih/rd", controle = "data/controle_versao_sih_rd.csv"),
  SP = list(label = "Serviços Profissionais (SP)", ano_inicio = 1997L,
            r2_prefix = "sih/sp", controle = "data/controle_versao_sih_sp.csv")
)
if (!TIPO %in% names(TIPO_CFG)) {
  stop(glue::glue("SIH_TIPO invalido: '{TIPO}' (use RD ou SP)"))
}
CFG <- TIPO_CFG[[TIPO]]

#' FONTE: where the .dbc files are fetched from (env var SIH_FONTE)
#'   ftp = DATASUS FTP directly (default; used by the monthly maintenance)
#'   r2  = raw mirror at r2:healthbr-data/_raw/sih/<tipo>/ — populated from a
#'         machine in Brazil by scripts/maintenance/mirror-sih-raw.sh. Used for
#'         bootstraps: the FTP throttles/drops connections from Europe (0.85
#'         MiB/s with frequent timeouts vs 2.7 MiB/s and instant connects
#'         from Brazil), while R2 → Hetzner is fast and reliable.
#'   Provenance is unaffected: source_url stays the FTP URL and the MD5 is
#'   the same file's.
FONTE <- tolower(Sys.getenv("SIH_FONTE", "ftp"))
if (!FONTE %in% c("ftp", "r2")) stop(glue::glue("SIH_FONTE invalido: '{FONTE}' (ftp|r2)"))

#' WORKERS: parallel processing of the UFs of a month (env var SIH_WORKERS)
#'   1 (default) = sequential, one .dbc at a time (what the monthly
#'       maintenance uses — few files per run, the FTP is the bottleneck).
#'   N > 1 = parallel::mclapply over the pending UFs of each month (unix
#'       only; forced to 1 on Windows). Worth it for bootstraps/backfills
#'       from the R2 mirror, where read.dbc + write_parquet (CPU) dominate:
#'       the SP bootstrap of 2026-08 ran ~9.400 files in ~8 h single-thread
#'       on a cpx42 (8 vCPU). Each worker holds one file's data frame in
#'       memory (a modern SP file for the state of SP peaks at ~2–3 GB), so
#'       keep it ≤ 4 on 16 GB. Persistence (upload, manifest, control CSV)
#'       stays sequential in the parent, once per month, unchanged.
WORKERS <- max(1L, suppressWarnings(as.integer(Sys.getenv("SIH_WORKERS", "1"))), na.rm = TRUE)
if (.Platform$OS.type != "unix") WORKERS <- 1L

#' Embedded in each Parquet's schema metadata and in the manifest.
#' 1.1.0: provenance metadata embedded in Parquet files.
#' 1.2.0: git_commit in Parquet metadata, manifest and control CSV;
#'        source MD5 + pipeline identity in the manifest (reproducibility).
PIPELINE_VERSION <- "1.2.0"

#' Commit git do código que gerou os dados (reprodutibilidade). Resolvido do
#' repo em que o script roda; a manutenção/bootstrap sempre clonam o repo,
#' então há commit. Fora de um repo, use a env HEALTHBR_GIT_COMMIT.
resolver_git_commit <- function() {
  env <- Sys.getenv("HEALTHBR_GIT_COMMIT", "")
  if (nzchar(env)) return(env)
  out <- tryCatch(suppressWarnings(system2("git", c("rev-parse", "HEAD"),
                                           stdout = TRUE, stderr = TRUE)),
                  error = function(e) character(0))
  if (length(out) >= 1 && grepl("^[0-9a-f]{40}$", out[1])) out[1] else "unknown"
}
GIT_COMMIT <- resolver_git_commit()

DIR_TEMP     <- file.path(tempdir(), "sih_pipeline")
CONTROLE_CSV <- CFG$controle

# FTP
FTP_MODERNA <- "ftp://ftp.datasus.gov.br/dissemin/publicos/SIHSUS/200801_/Dados/"
FTP_ANTIGA  <- "ftp://ftp.datasus.gov.br/dissemin/publicos/SIHSUS/199201_200712/Dados/"

# R2
RCLONE_REMOTE <- "r2"
R2_BUCKET     <- "healthbr-data"
R2_PREFIX     <- CFG$r2_prefix   # "sih/rd" | "sih/sp"
R2_RAW_PREFIX <- glue::glue("_raw/sih/{tolower(TIPO)}")   # espelho bruto (SIH_FONTE=r2)

# Period (adjusted by sprint; upper bound follows the current year so the
# maintenance automation picks up new months without editing this file)
if (SPRINT == 1) {
  ANO_INICIO <- 2008
  ANO_FIM    <- as.integer(format(Sys.Date(), "%Y"))
} else if (SPRINT == 2) {
  ANO_INICIO <- CFG$ano_inicio
  ANO_FIM    <- 2007
} else {
  ANO_INICIO <- CFG$ano_inicio
  ANO_FIM    <- as.integer(format(Sys.Date(), "%Y"))
}

# Months
MESES <- sprintf("%02d", 1:12)

# FTP health (circuit breaker) — see "FUNCTIONS: DOWNLOAD"
#   Após FTP_FALHAS_LIMIAR arquivos seguidos falhando por motivo transitório
#   (timeout, conexão recusada), o pipeline sonda o FTP até
#   FTP_PROBE_TENTATIVAS vezes com FTP_PROBE_ESPERA_S segundos entre elas.
#   Se o FTP continuar mudo, persiste o mês parcial e encerra limpo
#   (exit 75 = EX_TEMPFAIL) em vez de queimar horas até o watchdog.
FTP_FALHAS_LIMIAR     <- as.integer(Sys.getenv("SIH_FTP_FALHAS_LIMIAR", "6"))
FTP_PROBE_TENTATIVAS  <- as.integer(Sys.getenv("SIH_FTP_PROBE_TENTATIVAS", "3"))
FTP_PROBE_ESPERA_S    <- as.integer(Sys.getenv("SIH_FTP_PROBE_ESPERA", "300"))
EXIT_FTP_INDISPONIVEL <- 75L

# The run ended, but files the source publishes are still not redistributed
# (download or persistence failed). Never exit 0 in that case: on 2026-12-15
# sih-rd left 20 published files behind and was recorded as "OK".
EXIT_INCOMPLETO <- 76L

# Connection setup. From Europe the DATASUS FTP silently drops most SYNs; when
# it accepts, it accepts at once. A short timeout plus a connection kept open
# across files (see novo_handle_ftp) beats one 60 s attempt per file: the
# 2026-12-15/16 run spent 2.043 failed connections that way.
FTP_CONNECT_TIMEOUT_S  <- as.integer(Sys.getenv("SIH_FTP_CONNECT_TIMEOUT", "20"))
LISTAGEM_TENTATIVAS    <- as.integer(Sys.getenv("SIH_LISTAGEM_TENTATIVAS", "15"))
LISTAGEM_ESPERA_S      <- as.integer(Sys.getenv("SIH_LISTAGEM_ESPERA", "30"))

# UFs (27 states)
UFS <- c(
  "AC", "AL", "AM", "AP", "BA", "CE", "DF", "ES", "GO",
  "MA", "MG", "MS", "MT", "PA", "PB", "PE", "PI", "PR",
  "RJ", "RN", "RO", "RR", "RS", "SC", "SE", "SP", "TO"
)

# ==============================================================================
# FUNCTIONS: UTILITIES
# ==============================================================================

`%||%` <- function(x, y) if (is.null(x) || length(x) == 0) y else x

#' Build URL and filename for a given UF × year × month
#'
#' File pattern: {TIPO}{UF}{YY}{MM}.dbc  (TIPO = RD | SP)
#' YY = 2-digit year (e.g., "08" for 2008, "92" for 1992)
#' Era moderna (2008+): 200801_/Dados/
#' Era antiga  (1992–2007): 199201_200712/Dados/
info_arquivo <- function(uf, ano, mes) {
  yy   <- sprintf("%02d", ano %% 100)
  nome <- paste0(TIPO, uf, yy, mes, ".dbc")

  if (ano >= 2008) {
    url <- paste0(FTP_MODERNA, nome)
  } else {
    url <- paste0(FTP_ANTIGA, nome)
  }

  list(nome = nome, url = url, yy = yy)
}

#' Check rclone and bucket access
verificar_rclone <- function() {
  rclone_ok <- tryCatch({
    res <- system2("rclone", "--version", stdout = TRUE, stderr = TRUE)
    length(res) > 0
  }, error = function(e) FALSE)

  if (!rclone_ok) stop("rclone not found.")

  remotes <- system2("rclone", "listremotes", stdout = TRUE, stderr = TRUE)
  if (!any(grepl(paste0(RCLONE_REMOTE, ":"), remotes, fixed = TRUE))) {
    stop(glue("Remote '{RCLONE_REMOTE}' not found in rclone config."))
  }

  teste <- system2("rclone",
                    c("lsd", shQuote(glue("{RCLONE_REMOTE}:{R2_BUCKET}"))),
                    stdout = TRUE, stderr = TRUE)
  status <- attr(teste, "status")
  if (!is.null(status) && status != 0) {
    stop(glue("Bucket '{R2_BUCKET}' not accessible."))
  }

  cat(glue("  rclone OK: {RCLONE_REMOTE}:{R2_BUCKET}"), "\n")
}

# ==============================================================================
# FUNCTIONS: VERSION CONTROL
# ==============================================================================

carregar_controle <- function() {
  if (file_exists(CONTROLE_CSV)) {
    readr::read_csv(CONTROLE_CSV, show_col_types = FALSE) |>
      mutate(data_processamento = as.character(data_processamento))
  } else {
    tibble(
      arquivo            = character(),
      ano                = integer(),
      mes                = character(),
      uf                 = character(),
      n_registros        = integer(),
      n_colunas_fonte    = integer(),
      n_colunas_parquet  = integer(),
      hash_md5           = character(),
      tamanho_bytes      = numeric(),
      data_processamento = character()
    )
  }
}

salvar_controle <- function(df) {
  dir_create(dirname(CONTROLE_CSV))
  readr::write_csv(df, CONTROLE_CSV)
  # Checkpoint no R2: uma rodada interrompida retoma daqui em vez de refazer
  # horas de trabalho (restaurado por run-maintenance.sh; limpo após sucesso)
  invisible(tryCatch(
    system2("rclone",
            c("copyto", shQuote(CONTROLE_CSV),
              shQuote(glue("{RCLONE_REMOTE}:{R2_BUCKET}/maintenance/",
                           "checkpoints/{basename(CONTROLE_CSV)}")),
              "--s3-no-check-bucket"),
            stdout = FALSE, stderr = FALSE),
    error = function(e) NULL
  ))
}

# ==============================================================================
# FUNCTIONS: DOWNLOAD
# ==============================================================================

#' Classify a curl/FTP error message
#'
#' "missing"   — the server answered and the file does not exist (FTP 550).
#'               Retrying is pointless: future months and historical gaps.
#' "transient" — timeout, refused/reset connection, stall: worth retrying,
#'               and the signal the circuit breaker watches.
classificar_erro_ftp <- function(msg) {
  if (grepl("not found|does not exist|no such file|\\b550\\b",
            msg, ignore.case = TRUE)) "missing" else "transient"
}

#' Fetch one .dbc from the raw R2 mirror (SIH_FONTE=r2). Returns NULL on
#' success or an error message shaped so classificar_erro_ftp() understands
#' it ("not found" → missing; anything else → transient).
baixar_dbc_r2 <- function(nome, destino) {
  origem <- glue("{RCLONE_REMOTE}:{R2_BUCKET}/{R2_RAW_PREFIX}/{nome}")
  out <- suppressWarnings(system2("rclone", c("copyto", shQuote(origem), shQuote(destino),
                                              "--retries", "3", "--low-level-retries", "5"),
                                  stdout = TRUE, stderr = TRUE))
  st <- attr(out, "status") %||% 0L
  if (st == 0L && file_exists(destino) && file.info(destino)$size > 0) return(NULL)
  msg <- paste(out, collapse = " ")
  # rclone copyto de objeto inexistente sai com 0 em silêncio (v1.7x):
  # confirmar a ausência com lsf antes de classificar
  if (st == 0L || grepl("not found", msg, ignore.case = TRUE)) {
    ls <- suppressWarnings(system2("rclone", c("lsf", shQuote(origem)),
                                   stdout = TRUE, stderr = TRUE))
    if (length(ls) == 0 || !nzchar(ls[1])) {
      return(glue("Remote file not found [r2 mirror]: {nome} does not exist"))
    }
  }
  glue("rclone copyto failed (status {st}): {substr(msg, 1, 200)}")
}

#' Download .dbc (FTP, or R2 mirror when SIH_FONTE=r2) with retry
#'
#' Returns list(ok = logical, motivo = "ok" | "missing" | "transient").
#' A "missing" answer aborts the retry loop immediately.
#' `handle` is meant to be reused across files: libcurl keeps the FTP control
#' connection open inside it, so only the first file pays for the connection.
novo_handle_ftp <- function() {
  curl::new_handle(
    connecttimeout  = FTP_CONNECT_TIMEOUT_S,
    timeout         = 600,
    low_speed_limit = 1000,
    low_speed_time  = 120
  )
}

baixar_dbc <- function(url, destino, tentativas = 5, handle = novo_handle_ftp()) {
  motivo <- "transient"
  for (i in seq_len(tentativas)) {
    erro <- NULL
    if (FONTE == "r2") {
      erro <- baixar_dbc_r2(basename(url), destino)
    } else {
      tryCatch({
        curl::curl_download(url, destino, quiet = TRUE, handle = handle)
      }, error = function(e) erro <<- e$message)
    }

    if (is.null(erro) && file_exists(destino) && file.info(destino)$size > 0) {
      return(list(ok = TRUE, motivo = "ok"))
    }
    if (is.null(erro)) erro <- "empty download"

    motivo <- classificar_erro_ftp(erro)
    if (motivo == "missing") {
      return(list(ok = FALSE, motivo = "missing"))
    }
    if (i < tentativas) {
      cat(glue("    Attempt {i}/{tentativas} failed: {erro}"), "\n")
      Sys.sleep(5 * i)
    }
  }
  list(ok = FALSE, motivo = motivo)
}

# --- Source listing -----------------------------------------------------------
# The listing, not the ano x mes x UF grid, says what exists. Until 2026-12-16
# the pipeline asked for every combination absent from the control CSV — 199
# files for SP and 74 for RD that DATASUS never published (e.g. SP 1997-01 to
# 1997-05) — and each one cost a connection: 5h07 of the SP run before its
# first real file, which is what pushed it over the 14 h limit.

#' Parse an FTP LIST (Windows/IIS or Unix format) into nome (upper) + tamanho
parse_lista_ftp <- function(texto) {
  linhas <- trimws(unlist(strsplit(texto, "\r?\n")))
  partes <- strsplit(linhas[nzchar(linhas)], "\\s+")
  num    <- function(x) if (grepl("^[0-9]+$", x)) as.numeric(x) else NA_real_
  nome    <- vapply(partes, function(p) toupper(p[length(p)]), character(1))
  tamanho <- vapply(partes, function(p) {
    n <- length(p)
    if (n == 4) num(p[3]) else if (n >= 9) num(p[5]) else NA_real_
  }, numeric(1))
  ok <- !is.na(tamanho) & grepl("\\.DBC$", nome)
  data.frame(nome = nome[ok], tamanho = tamanho[ok], stringsAsFactors = FALSE)
}

#' Read both FTP directories (or the raw mirror) once, before any download.
#' Returns data.frame(era, nome, tamanho), or NULL if the source never answered.
listar_fonte <- function(tentativas = LISTAGEM_TENTATIVAS, esperar = Sys.sleep,
                         ler = NULL) {
  if (FONTE == "r2") {
    out <- suppressWarnings(system2("rclone", c(
      "lsf", "--format", "sp", "--separator", "' '",
      shQuote(glue("{RCLONE_REMOTE}:{R2_BUCKET}/{R2_RAW_PREFIX}/"))),
      stdout = TRUE, stderr = FALSE))
    p <- strsplit(out[nzchar(out)], " ", fixed = TRUE)
    if (length(p) == 0) return(NULL)
    d <- data.frame(nome = toupper(vapply(p, `[`, "", 2)),
                    tamanho = as.numeric(vapply(p, `[`, "", 1)),
                    stringsAsFactors = FALSE)
    return(rbind(cbind(era = "moderna", d), cbind(era = "antiga", d)))
  }
  if (is.null(ler)) {
    h   <- novo_handle_ftp()
    ler <- function(url) rawToChar(curl::curl_fetch_memory(url, handle = h)$content)
  }
  partes <- list()
  for (era in c("moderna", "antiga")) {
    url <- if (era == "moderna") FTP_MODERNA else FTP_ANTIGA
    for (i in seq_len(tentativas)) {
      d <- tryCatch(parse_lista_ftp(ler(url)), error = function(e) {
        cat(glue("  FTP listing ({era}) {i}/{tentativas} failed: {conditionMessage(e)}"), "\n")
        NULL
      })
      # An empty listing is a failed read, never "DATASUS published nothing"
      if (!is.null(d) && nrow(d) > 0) {
        partes[[era]] <- cbind(era = era, d)
        break
      }
      if (i < tentativas) esperar(LISTAGEM_ESPERA_S)
    }
    if (is.null(partes[[era]])) return(NULL)
  }
  do.call(rbind, unname(partes))
}

#' Keep only the grid rows the source publishes
filtrar_grade <- function(grade, lista) {
  era <- ifelse(grade$ano >= 2008, "moderna", "antiga")
  grade[paste(era, toupper(grade$arquivo)) %in% paste(lista$era, lista$nome), ,
        drop = FALSE]
}

#' UFs of a month that are published and not yet in the control CSV
ufs_pendentes <- function(grade, ano, mes, controle) {
  grade$uf[grade$ano == ano & grade$mes == mes &
             !(grade$arquivo %in% controle$arquivo)]
}

# --- FTP circuit breaker ------------------------------------------------------
# State lives in an environment so it can be updated from inside functions.
# Only the parent process updates it (forked prefetch workers report back
# their per-file outcome; they never touch this).
.ftp <- new.env()
.ftp$falhas_seguidas <- 0L
.ftp$indisponivel    <- FALSE
.ftp$parou_em        <- NA_character_
.ftp$handle          <- NULL   # connection reused by the sequential path

#' Register download outcomes ("ok"/"missing"/"transient") in the breaker
#'
#' Any answer from the server (a file, or an explicit "does not exist")
#' proves the FTP is alive and resets the streak; transient failures add up.
registrar_resultado_ftp <- function(motivos) {
  for (m in motivos) {
    if (m == "transient") {
      .ftp$falhas_seguidas <- .ftp$falhas_seguidas + 1L
    } else {
      .ftp$falhas_seguidas <- 0L
    }
  }
  invisible(.ftp$falhas_seguidas)
}

#' Lightweight liveness probe: list the modern-era FTP directory (or, with
#' SIH_FONTE=r2, the raw mirror prefix)
ftp_responde <- function(url = FTP_MODERNA) {
  if (FONTE == "r2") {
    st <- suppressWarnings(system2("rclone", c("lsf", shQuote(glue("{RCLONE_REMOTE}:{R2_BUCKET}/{R2_RAW_PREFIX}/")),
                                               "--max-depth", "1"), stdout = FALSE, stderr = FALSE))
    return(identical(st, 0L))
  }
  tryCatch({
    curl::curl_fetch_memory(url, handle = curl::new_handle(
      connecttimeout = 30, timeout = 120, dirlistonly = TRUE))
    TRUE
  }, error = function(e) FALSE)
}

#' Decide whether to keep going after a failure streak
#'
#' Below the threshold: keep going. At/above it: probe the FTP a few times
#' with a pause between probes (a slow server often recovers in minutes).
#' If it never answers, mark it unavailable — the main loop then persists
#' what it has and stops cleanly. Returns TRUE if the FTP is usable.
verificar_saude_ftp <- function(probe = ftp_responde, esperar = Sys.sleep) {
  if (.ftp$indisponivel) return(FALSE)
  if (.ftp$falhas_seguidas < FTP_FALHAS_LIMIAR) return(TRUE)

  cat(glue("  FTP: {.ftp$falhas_seguidas} transient failures in a row — ",
           "probing ftp.datasus.gov.br..."), "\n")
  for (i in seq_len(FTP_PROBE_TENTATIVAS)) {
    if (probe()) {
      cat("  FTP: answered — resuming.\n")
      .ftp$falhas_seguidas <- 0L
      return(TRUE)
    }
    if (i < FTP_PROBE_TENTATIVAS) {
      cat(glue("  FTP: probe {i}/{FTP_PROBE_TENTATIVAS} failed; ",
               "waiting {FTP_PROBE_ESPERA_S}s..."), "\n")
      esperar(FTP_PROBE_ESPERA_S)
    }
  }
  cat(glue("  FTP: unavailable after {FTP_PROBE_TENTATIVAS} probes — ",
           "stopping cleanly (progress so far is persisted; ",
           "next run resumes here)."), "\n")
  .ftp$indisponivel <- TRUE
  FALSE
}

#' Prefetch pending .dbc files for a month over parallel FTP connections
#'
#' The FTP round-trip dominates SIH wall-clock (~30-60s/file with the CPU
#' idle). Forked workers require unix; on Windows this is a no-op and the
#' sequential fallback in processar_arquivo() downloads anything missing.
#'
#' Each worker takes a batch of files and downloads them over ONE connection
#' (one handle), so a month costs `conexoes` connections, not one per file.
#'
#' Returns a named character vector uf -> "ok" | "missing" | "transient"
#' (empty on Windows / nothing pending). Files reported "missing" are not
#' retried by the sequential path. A worker gives up after two files in a row
#' failing, so an FTP that is down reaches the circuit breaker quickly.
prefetch_mes <- function(ano, mes, pendentes, conexoes = 4) {
  if (.Platform$OS.type != "unix" || length(pendentes) == 0) return(character(0))
  if (!verificar_saude_ftp()) return(character(0))

  dir_create(DIR_TEMP)
  lotes <- split(pendentes, rep_len(seq_len(conexoes), length(pendentes)))
  res <- parallel::mclapply(lotes, function(ufs) {
    h      <- novo_handle_ftp()
    falhas <- 0L
    vapply(ufs, function(uf) {
      arq     <- info_arquivo(uf, ano, mes)
      destino <- file.path(DIR_TEMP, arq$nome)
      if (file_exists(destino) && file.info(destino)$size > 0) return("ok")
      if (falhas >= 2L) return("transient")
      motivo <- baixar_dbc(arq$url, destino, handle = h)$motivo
      falhas <<- if (motivo == "transient") falhas + 1L else 0L
      motivo
    }, character(1))
  }, mc.cores = conexoes)
  # a worker that died returns a try-error: all its files count as transient
  resultados <- unlist(unname(Map(function(r, ufs) {
    if (is.character(r) && !inherits(r, "try-error") && length(r) == length(ufs)) {
      stats::setNames(r, ufs)
    } else {
      stats::setNames(rep("transient", length(ufs)), ufs)
    }
  }, res, lotes)))
  registrar_resultado_ftp(resultados)
  resultados
}

# ==============================================================================
# FUNCTIONS: READ AND TRANSFORM
# ==============================================================================

#' Read .dbc and convert all fields to character
#'
#' No schema transformation for SIH — data preserved exactly as published.
#' Arrow unify_schemas handles column alignment across eras.
ler_dbc_como_character <- function(caminho) {
  df <- read.dbc::read.dbc(caminho) |>
    as_tibble() |>
    mutate(across(everything(), ~ as.character(.x)))
  df
}

# ==============================================================================
# FUNCTIONS: WRITE AND UPLOAD
# ==============================================================================

#' Write Parquet in Hive partition ano=/mes=/uf=/
#'
#' `meta` (named list) is embedded as Arrow schema metadata under the key
#' "healthbr" (JSON string), so each file carries its own provenance even
#' when copied outside the repository/R2 context.
gravar_parquet <- function(df, ano, mes, uf, dir_staging, meta = NULL) {
  dir_part <- file.path(dir_staging,
                        paste0("ano=", ano),
                        paste0("mes=", mes),
                        paste0("uf=", uf))
  dir_create(dir_part)
  caminho <- file.path(dir_part, "part-0.parquet")
  tbl <- arrow::arrow_table(df)
  if (!is.null(meta)) {
    tbl$metadata$healthbr <- as.character(
      jsonlite::toJSON(meta, auto_unbox = TRUE)
    )
  }
  arrow::write_parquet(tbl, caminho)
  caminho
}

#' Update manifest.json on R2
#'
#' `mes` (optional) restricts the update to a single month — the pipeline
#' persists month by month, so scanning the whole year on every call would
#' be wasted work.
update_manifest_r2 <- function(ano, dir_staging, controle, mes = NULL) {
  manifest_key <- glue("{R2_PREFIX}/manifest.json")
  manifest_r2  <- glue("{RCLONE_REMOTE}:{R2_BUCKET}/{manifest_key}")
  tmp_manifest <- file.path(DIR_TEMP, "manifest.json")

  # Load existing manifest from R2

  # Only a manifest confirmed absent starts from scratch. A failed read must
  # stop here: starting new would overwrite ~11 thousand partitions with the
  # ones of this month.
  existe <- suppressWarnings(system2("rclone", c("lsf", shQuote(manifest_r2)),
                                     stdout = TRUE, stderr = FALSE))
  if ((attr(existe, "status") %||% 0L) != 0L) stop("could not check manifest.json on R2")
  manifest <- if (length(existe) > 0 && nzchar(existe[1])) {
    raw <- suppressWarnings(system2("rclone", c("cat", shQuote(manifest_r2)),
                                    stdout = TRUE, stderr = FALSE))
    if ((attr(raw, "status") %||% 0L) != 0L) stop("could not read manifest.json from R2")
    jsonlite::fromJSON(paste(raw, collapse = "\n"), simplifyVector = FALSE)
  } else {
    cat("  manifest: not found, starting new\n")
    list(
      manifest_version = "1.0.0",
      dataset          = R2_PREFIX,
      last_updated     = NULL,
      pipeline_version = "1.0.0",
      partitions       = list()
    )
  }

  rows_this_year <- controle |> filter(ano == !!ano)
  if (!is.null(mes)) {
    rows_this_year <- rows_this_year |> filter(mes == !!mes)
  }

  # Marca de conferência por partição (S2, 2026-10-09): a partição que este
  # lote (re)processou saiu de um .dbc baixado AGORA e com MD5 calculado —
  # a conferência mais forte que existe. O sync-check semanal grava a marca
  # mais fraca ("size", tamanho do LIST do FTP) nas partições que não
  # reprocessa; o manifest-summary e o sih-br-mcp leem os dois campos.
  conferido_em <- format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")

  for (i in seq_len(nrow(rows_this_year))) {
    row <- rows_this_year[i, ]
    partition_key <- paste0(row$ano, "-", row$mes, "-", row$uf)

    part_dir <- file.path(dir_staging,
                          paste0("ano=", row$ano),
                          paste0("mes=", row$mes),
                          paste0("uf=", row$uf))
    output_files <- list()
    if (dir_exists(part_dir)) {
      parquet_files <- fs::dir_ls(part_dir, glob = "*.parquet")
      for (pf in parquet_files) {
        output_files <- c(output_files, list(list(
          path         = paste0(R2_PREFIX, "/ano=", row$ano,
                                "/mes=", row$mes,
                                "/uf=", row$uf,
                                "/", basename(pf)),
          size_bytes   = file.info(pf)$size,
          sha256       = digest::digest(file = pf, algo = "sha256"),
          record_count = as.integer(row$n_registros)
        )))
      }
    }

    # Partição sem arquivos no staging = não reprocessada nesta rodada; a
    # entrada existente do manifest continua válida. Sem este guard, o
    # sum() abaixo recebe list() vazio e aborta com "invalid 'type' (list)"
    # — foi o que deixou o manifest defasado na rodada de 2026-08-08.
    if (length(output_files) == 0) next

    manifest$partitions[[partition_key]] <- list(
      source_url           = info_arquivo(row$uf, row$ano, row$mes)$url,
      source_size_bytes    = as.integer(row$tamanho_bytes),
      source_hash_md5      = row$hash_md5,
      source_etag          = NULL,
      source_last_modified = NULL,
      processing_timestamp = row$data_processamento,
      pipeline_script      = "scripts/pipeline/sih-pipeline-r.R",
      pipeline_version     = PIPELINE_VERSION,
      git_commit           = GIT_COMMIT,
      output_files         = output_files,
      total_records        = as.integer(row$n_registros),
      total_size_bytes     = sum(sapply(output_files, function(f) f$size_bytes)),
      last_checked_at      = conferido_em,
      check_method         = "md5"
    )
  }

  manifest$last_updated     <- format(Sys.time(), "%Y-%m-%dT%H:%M:%S", tz = "UTC")
  manifest$pipeline_version <- PIPELINE_VERSION
  manifest$git_commit       <- GIT_COMMIT

  jsonlite::write_json(manifest, tmp_manifest, auto_unbox = TRUE, pretty = TRUE)
  st <- system2("rclone", c("copyto", shQuote(tmp_manifest), shQuote(manifest_r2),
                            "--transfers", "16", "--checkers", "32",
                            "--s3-no-check-bucket"))
  if (st != 0L) stop("could not write manifest.json to R2")
  escopo <- if (is.null(mes)) glue("year {ano}") else glue("{ano}-{mes}")
  cat(glue("  manifest: updated ({nrow(rows_this_year)} partitions, {escopo})"), "\n")
}

#' Upload staging dir to R2
upload_para_r2 <- function(dir_staging) {
  destino <- glue("{RCLONE_REMOTE}:{R2_BUCKET}/{R2_PREFIX}/")

  args <- c("copy", shQuote(dir_staging), destino,
            "--transfers", "16", "--checkers", "32",
            "--s3-no-check-bucket", "--stats", "0", "-v")

  resultado <- system2("rclone", args, stdout = TRUE, stderr = TRUE)
  status <- attr(resultado, "status")

  if (!is.null(status) && status != 0) {
    cat(paste(resultado, collapse = "\n"), "\n")
    stop("Upload to R2 failed")
  }
  TRUE
}

# ==============================================================================
# FUNCTION: PROCESS ONE FILE
# ==============================================================================

processar_arquivo <- function(uf, ano, mes, controle, prefetch = character(0)) {
  arq  <- info_arquivo(uf, ano, mes)
  nome <- arq$nome
  url  <- arq$url

  # Already processed?
  if (nrow(controle |> filter(arquivo == nome)) > 0) {
    return(list(status = "unchanged", n = 0))
  }

  dir_create(DIR_TEMP)
  destino_dbc <- file.path(DIR_TEMP, nome)

  # Download (no-op se o prefetch paralelo já trouxe o arquivo)
  if (!file_exists(destino_dbc) || file.info(destino_dbc)$size == 0) {
    # O prefetch já ouviu do servidor que o arquivo não existe: não insistir
    if (identical(unname(prefetch[uf]), "missing")) {
      return(list(status = "unavailable", n = 0))
    }
    # FTP declarado fora: não abrir mais conexões
    if (!verificar_saude_ftp()) {
      return(list(status = "ftp_down", n = 0))
    }
    if (is.null(.ftp$handle)) .ftp$handle <- novo_handle_ftp()
    dl <- baixar_dbc(url, destino_dbc, handle = .ftp$handle)
    # Feeds the circuit breaker when running in the parent process; a forked
    # worker (SIH_WORKERS > 1) cannot touch the parent's state, so the motive
    # is also returned and the parent registers it.
    registrar_resultado_ftp(dl$motivo)
    if (!dl$ok) {
      return(list(status = "unavailable", n = 0, ftp_motivo = dl$motivo))
    }
  }

  # Read and transform

  df <- tryCatch(
    ler_dbc_como_character(destino_dbc),
    error = function(e) {
      cat(glue("    ERROR reading {nome}: {e$message}"), "\n")
      NULL
    }
  )

  if (is.null(df)) {
    file_delete(destino_dbc)
    return(list(status = "error", n = 0, msg = "unreadable .dbc"))
  }
  if (nrow(df) == 0) {
    file_delete(destino_dbc)
    return(list(status = "empty", n = 0))
  }

  n_registros     <- nrow(df)
  n_colunas_fonte <- ncol(df)
  hash_md5        <- digest::digest(file = destino_dbc, algo = "md5")
  tamanho         <- file.info(destino_dbc)$size

  # Write Parquet to staging
  meta <- list(
    dataset           = R2_PREFIX,
    source_url        = url,
    source_file       = nome,
    source_hash_md5   = hash_md5,
    source_size_bytes = tamanho,
    download_date     = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"),
    pipeline_script   = "scripts/pipeline/sih-pipeline-r.R",
    pipeline_version  = PIPELINE_VERSION,
    git_commit        = GIT_COMMIT
  )
  dir_staging     <- file.path(DIR_TEMP, "staging_parquet")
  caminho_parquet <- gravar_parquet(df, ano, mes, uf, dir_staging, meta)

  n_colunas_parquet <- ncol(arrow::read_parquet(caminho_parquet, as_data_frame = FALSE))

  # Cleanup
  file_delete(destino_dbc)
  rm(df)
  gc(verbose = FALSE)

  list(
    status            = "new",
    n                 = n_registros,
    n_colunas_fonte   = n_colunas_fonte,
    n_colunas_parquet = n_colunas_parquet,
    hash_md5          = hash_md5,
    tamanho           = tamanho,
    nome              = nome
  )
}

# ==============================================================================
# EXECUTION
# ==============================================================================

sprint_label <- switch(as.character(SPRINT),
  "1" = "Sprint 1 — Era moderna (2008-present)",
  "2" = glue("Sprint 2 — Era antiga ({CFG$ano_inicio}-2007)"),
  "3" = glue("Full ({CFG$ano_inicio}-present)")
)

cat("\n")
cat(strrep("=", 70), "\n")
cat("  Pipeline: DBC (FTP DATASUS) -> Parquet -> Cloudflare R2\n")
cat(glue("  Module: SIH — {CFG$label}, {ANO_INICIO}-{ANO_FIM}"), "\n")
cat(glue("  {sprint_label}"), "\n")
cat(strrep("=", 70), "\n\n")

cat("Checking prerequisites...\n")
verificar_rclone()
cat("\n")

cat(glue("Temp:     {DIR_TEMP}"), "\n")
cat(glue("Source:   {if (FONTE == 'r2') paste0('R2 raw mirror ', R2_RAW_PREFIX, '/') else 'DATASUS FTP'}"), "\n")
cat(glue("Dest:     {RCLONE_REMOTE}:{R2_BUCKET}/{R2_PREFIX}/"), "\n")
cat(glue("Workers:  {WORKERS} (SIH_WORKERS; UFs of a month in parallel when > 1)"), "\n")
cat(glue("Period:   {ANO_INICIO}-{ANO_FIM}"), "\n")
cat(glue("UFs:      {length(UFS)} states"), "\n")
cat(glue("Months:   {length(MESES)} per year"), "\n\n")

t_inicio <- Sys.time()

# --- File grid ----------------------------------------------------------------
# Combinations the source does not publish (early-era gaps, months to come) are
# dropped right below, using the FTP listing.

grade <- expand.grid(
  uf  = UFS,
  mes = MESES,
  ano = ANO_INICIO:ANO_FIM,
  stringsAsFactors = FALSE
) |>
  arrange(ano, mes, uf) |>
  mutate(arquivo = mapply(
    function(u, a, m) info_arquivo(u, a, m)$nome,
    uf, ano, mes
  ))

cat(glue("File grid: {nrow(grade)} combinations (ano x mes x UF)"), "\n")

controle <- carregar_controle()
cat(glue("Already processed (version control): {nrow(controle)}"), "\n")

lista <- listar_fonte()
if (is.null(lista)) {
  cat("\nPipeline stopped before starting: the source listing never answered. ",
      "Nothing was changed; the next run resumes.\nFTP_INDISPONIVEL\n", sep = "")
  quit(save = "no", status = EXIT_FTP_INDISPONIVEL)
}
n_grade_total <- nrow(grade)
grade <- filtrar_grade(grade, lista)
cat(glue("Published at the source: {nrow(grade)} of {n_grade_total} combinations"), "\n")
cat(glue("Pending: {sum(!(grade$arquivo %in% controle$arquivo))}"), "\n\n")

# --- Process year by year -----------------------------------------------------

dir_staging <- file.path(DIR_TEMP, "staging_parquet")

n_total_registros  <- 0
n_novos            <- 0
n_indisponiveis    <- 0
n_inalterados      <- sum(grade$arquivo %in% controle$arquivo)
n_erros            <- 0
n_ftp_down         <- 0
vazios_na_fonte    <- character(0)   # published with zero records: nothing to redistribute

for (ano in ANO_INICIO:ANO_FIM) {

  cat(strrep("-", 70), "\n")
  era <- if (ano >= 2008) "era moderna (200801_/)" else "era antiga (199201_200712/)"
  cat(glue("YEAR {ano} — {era}"), "\n")
  cat(strrep("-", 70), "\n")

  novos_no_ano     <- 0
  registros_no_ano <- 0

  for (mes in MESES) {
    if (.ftp$indisponivel) break
    pendentes <- ufs_pendentes(grade, ano, mes, controle)
    if (length(pendentes) == 0) next

    # Staging por mês: a persistência acontece ao fim de cada mês, então o
    # diretório é zerado aqui para o upload conter só o mês corrente
    if (dir_exists(dir_staging)) fs::dir_delete(dir_staging)
    dir_create(dir_staging)

    prefetch <- prefetch_mes(ano, mes, pendentes)

    novos_no_mes     <- 0
    registros_no_mes <- 0

    # SIH_WORKERS > 1: process the month's UFs in forked workers. Each worker
    # returns the same result list as the sequential path; the parent alone
    # updates counters, `controle` and the FTP breaker below. A worker that
    # dies (OOM, segfault in read.dbc) surfaces as a try-error → "error".
    resultados_par <- NULL
    if (WORKERS > 1) {
      res <- parallel::mclapply(
        pendentes,
        function(uf) processar_arquivo(uf, ano, mes, controle, prefetch),
        mc.cores = min(WORKERS, length(pendentes)), mc.preschedule = FALSE)
      names(res) <- pendentes
      resultados_par <- lapply(res, function(r) {
        if (is.list(r) && !is.null(r$status)) r
        else list(status = "error", n = 0,
                  msg = trimws(gsub("\\s+", " ", paste(as.character(r), collapse = " "))))
      })
    }

    for (uf in pendentes) {

      resultado <- if (!is.null(resultados_par)) {
        resultados_par[[uf]]
      } else {
        processar_arquivo(uf, ano, mes, controle, prefetch)
      }

      if (WORKERS > 1 && !is.null(resultado$ftp_motivo)) {
        registrar_resultado_ftp(resultado$ftp_motivo)
      }

      if (resultado$status == "error") {
        cat(glue("  {info_arquivo(uf, ano, mes)$nome}: ERROR: {resultado$msg}"), "\n")
        n_erros <- n_erros + 1
        next
      }

      if (resultado$status == "ftp_down") {
        n_ftp_down <- n_ftp_down + 1
        next
      }

      if (resultado$status == "unavailable") {
        # The listing says it exists, so this is a failed download — say so
        cat(glue("  {info_arquivo(uf, ano, mes)$nome}: NOT DOWNLOADED ",
                 "(published at the source; stays pending)"), "\n")
        n_indisponiveis <- n_indisponiveis + 1
        next
      }

      if (resultado$status == "empty") {
        cat(glue("  {info_arquivo(uf, ano, mes)$nome}: empty at the source"), "\n")
        vazios_na_fonte <- c(vazios_na_fonte, info_arquivo(uf, ano, mes)$nome)
        next
      }

      # status == "new"
      cat(glue("  {resultado$nome}: {format(resultado$n, big.mark = '.')} rows ",
               "({resultado$n_colunas_fonte} src cols, ",
               "{resultado$n_colunas_parquet} pq cols)"), "\n")

      novos_no_mes      <- novos_no_mes + 1
      registros_no_mes  <- registros_no_mes + resultado$n
      novos_no_ano      <- novos_no_ano + 1
      registros_no_ano  <- registros_no_ano + resultado$n
      n_total_registros <- n_total_registros + resultado$n
      n_novos           <- n_novos + 1

      novo_registro <- tibble(
        arquivo            = resultado$nome,
        ano                = ano,
        mes                = mes,
        uf                 = uf,
        n_registros        = resultado$n,
        n_colunas_fonte    = resultado$n_colunas_fonte,
        n_colunas_parquet  = resultado$n_colunas_parquet,
        hash_md5           = resultado$hash_md5,
        tamanho_bytes      = resultado$tamanho,
        data_processamento = as.character(Sys.time()),
        pipeline_version   = PIPELINE_VERSION,
        git_commit         = GIT_COMMIT
      )

      controle <- controle |>
        filter(arquivo != resultado$nome) |>
        bind_rows(novo_registro)
    }

    # --- Persist the month as soon as it closes -------------------------------
    # Per month, not per year: SIH is published monthly, the DATASUS FTP is
    # frequently slow, and a run killed inside an incomplete year used to lose
    # every hour spent in it. Consolidating here means each month's work is
    # durable (data + manifest + version control) the moment it finishes.
    if (novos_no_mes > 0) {
      cat(glue("\n  Persisting {ano}-{mes}: {novos_no_mes} files, ",
               "{format(registros_no_mes, big.mark = '.')} rows..."), "\n")

      persistiu <- tryCatch({
        upload_para_r2(dir_staging)
        update_manifest_r2(ano, dir_staging, controle, mes = mes)
        cat(glue("  {ano}-{mes}: uploaded + manifest updated."), "\n")
        TRUE
      }, error = function(e) {
        cat(glue("  ERROR persisting {ano}-{mes}: {e$message}"), "\n")
        FALSE
      })

      # Not persisted = not processed: the month leaves the control CSV and is
      # redone, instead of being skipped forever as "already processed".
      if (!persistiu) {
        n_erros  <- n_erros + 1
        controle <- controle |>
          filter(!(arquivo %in% grade$arquivo[grade$ano == ano & grade$mes == mes &
                                                grade$uf %in% pendentes]))
      }

      # Checkpoint (local + R2) — a próxima rodada retoma daqui
      salvar_controle(controle)
    }

    if (.ftp$indisponivel) {
      .ftp$parou_em <- glue("{ano}-{mes}")
      cat(glue("\n  FTP unavailable — stopped cleanly at {ano}-{mes} ",
               "({n_ftp_down} file(s) skipped without contacting the server)."), "\n")
      break
    }
  }

  if (.ftp$indisponivel) {
    cat("\n")
    break
  }

  if (novos_no_ano > 0) {
    cat(glue("\n  YEAR {ano} done: {novos_no_ano} files, ",
             "{format(registros_no_ano, big.mark = '.')} rows"), "\n")
  } else {
    cat("  No new files in this year.\n")
  }

  cat("\n")
}

# Clean staging
if (dir_exists(dir_staging)) fs::dir_delete(dir_staging)

t_fim   <- Sys.time()
duracao <- round(difftime(t_fim, t_inicio, units = "mins"), 1)

# --- Final summary ------------------------------------------------------------

cat("\n")
cat(strrep("=", 70), "\n")
cat("  FINAL SUMMARY\n")
cat(strrep("=", 70), "\n\n")

cat(glue("New:          {n_novos}"), "\n")
cat(glue("Unchanged:    {n_inalterados}"), "\n")
cat(glue("Not downloaded: {n_indisponiveis}"), "\n")
cat(glue("Skipped (FTP down): {n_ftp_down}"), "\n")
cat(glue("Empty at the source: {length(vazios_na_fonte)}"), "\n")
cat(glue("Errors:       {n_erros}"), "\n")
cat(glue("New rows:     {format(n_total_registros, big.mark = '.')}"), "\n")
cat(glue("Total time:   {duracao} min"), "\n\n")

if (file_exists(CONTROLE_CSV)) {
  ctrl <- readr::read_csv(CONTROLE_CSV, show_col_types = FALSE)
  cat(glue("Files in version control: {nrow(ctrl)}"), "\n")
  cat(glue("Total rows:               {format(sum(ctrl$n_registros), big.mark = '.')}"), "\n")

  cat("\nRows and schemas by year:\n")
  ctrl |>
    group_by(ano) |>
    summarise(
      n_files          = n(),
      n_rows           = sum(n_registros),
      n_cols_parquet   = max(n_colunas_parquet),
      .groups = "drop"
    ) |>
    arrange(ano) |>
    print(n = 40)
}

# --- Integrity check ----------------------------------------------------------

cat("\n")
cat(strrep("=", 70), "\n")
cat("  INTEGRITY CHECK\n")
cat(strrep("=", 70), "\n\n")

ctrl_final           <- carregar_controle()
arquivos_processados <- ctrl_final$arquivo

# `grade` holds only what the source publishes, so anything left here is a file
# we failed to redistribute — never an "expected" gap.
faltantes <- grade |>
  filter(!(arquivo %in% arquivos_processados), !(arquivo %in% vazios_na_fonte))

if (nrow(faltantes) == 0) {
  cat("All files published at the source are in version control.\n")
} else {
  cat(glue("INCOMPLETE: {nrow(faltantes)} file(s) published at the source ",
           "and NOT redistributed."), "\n\n")

  # Show summary by year
  faltantes |>
    group_by(ano) |>
    summarise(n_missing = n(), .groups = "drop") |>
    arrange(ano) |>
    print(n = 40)

  cat("\nFirst 30 missing files:\n")
  for (i in seq_len(min(nrow(faltantes), 30))) {
    cat(glue("  - {faltantes$arquivo[i]} (UF={faltantes$uf[i]}, ",
             "ano={faltantes$ano[i]}, mes={faltantes$mes[i]})"), "\n")
  }
  if (nrow(faltantes) > 30) {
    cat(glue("  ... and {nrow(faltantes) - 30} more."), "\n")
  }
}

if (.ftp$indisponivel) {
  cat(glue("\nPipeline stopped early: FTP DATASUS unavailable ",
           "(last month attempted: {.ftp$parou_em}). ",
           "Everything completed up to here is persisted; ",
           "the next run resumes automatically.\n"))
  cat("FTP_INDISPONIVEL\n")
  quit(save = "no", status = EXIT_FTP_INDISPONIVEL)
}

if (nrow(faltantes) > 0 || n_erros > 0) {
  cat(glue("\nPipeline INCOMPLETE: {nrow(faltantes)} file(s) pending, ",
           "{n_erros} error(s). Everything else is persisted.\n"), "\n")
  quit(save = "no", status = EXIT_INCOMPLETO)
}

cat("\nPipeline complete.\n")
