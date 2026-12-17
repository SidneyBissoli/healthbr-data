#!/usr/bin/env python3
"""
sync_check.py — Comparison engine for healthbr-data synchronization system.

Compares official data sources (OpenDATASUS S3, DATASUS FTP) with the
healthbr-data redistribution on Cloudflare R2, using manifest.json files
as the baseline. Produces sync-status.json for the dashboard.

Usage:
    python sync_check.py --output sync-status.json

Environment variables:
    R2_ACCESS_KEY_ID      R2 access key (write: grava as marcas de conferência)
    R2_SECRET_ACCESS_KEY  R2 secret key
    R2_ENDPOINT           R2 S3-compatible endpoint URL

Marcas de conferência por partição (S2, 2026-10-09): para os datasets em
CHECK_MARK_DATASETS, cada partição que esta rodada CONFERIU igual à fonte
recebe no `<prefix>/manifest.json` `last_checked_at` (ISO-8601 UTC) e
`check_method = "size"` (tamanho do LIST do FTP igual ao registrado). O
pipeline grava `check_method = "md5"` quando rebaixa o .dbc. A escrita é
condicional (`If-Match` no ETag lido): se o pipeline reescrever o manifesto
no meio, o R2 responde 412 e a rodada relê e reaplica — nunca sobrescreve
uma partição nova. Ver docs/contract-consumers-pt.md §4.

See: docs/strategy-synchronization.md, section 3 for comparison logic.
See: docs/implementation-synchronization.md, Etapa 2 for context.
"""

import argparse
import ftplib
import json
import os
import re
import sys
import time
import urllib.request
import urllib.error
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from pathlib import Path

import boto3

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

R2_BUCKET = "healthbr-data"
ENGINE_VERSION = "1.6.0"

# Marcas de conferência por partição (S2, 2026-10-09): datasets cujo
# manifesto recebe `last_checked_at` + `check_method` quando a partição
# confere igual à fonte. Começa por sih/rd (o único consumidor derivado hoje,
# o sih-br-mcp); os outros datasets automáticos entram aqui, pelo mesmo
# código, quando houver quem leia.
CHECK_MARK_DATASETS = ("sih-rd",)
CHECK_MARK_RETRIES = 3  # releituras do manifesto após um 412 (If-Match)

# OpenDATASUS (microdata rotina)
OPENDATASUS_BASE = "https://s3.sa-east-1.amazonaws.com/ckan.saude.gov.br"

# OpenDATASUS COVID — the same CSVs the pipeline downloads, 5 parts per UF.
# Until 2026-12-16 this check counted records in an Elasticsearch API that had
# shut down, fell back to counts of 2026-03-10 and reported 27 UFs "outdated"
# forever, launching a maintenance VPS at every check.
# The portal ids repeat PORTAL_RECURSOS of sipni-covid-pipeline.py (a test
# keeps the two in step: that module cannot be imported without side effects).
COVID_BASE_URL = f"{OPENDATASUS_BASE}/SIPNI/COVID/uf"
COVID_PARTS = 5
COVID_PORTAL = "https://dadosabertos.saude.gov.br/dataset/covid-19-vacinacao"
COVID_PORTAL_RESOURCES = (
    "5093679f-12c3-4d6b-b7bd-07694de54173",
    "4ae86721-1bcc-47a4-a60d-75874727439b",
    "10aed154-04c8-4cf4-b78a-8f0fa1bc5af4",
    "a5f0bb2a-f6c2-4f28-b3da-bc79462c3774",
)
COVID_HASH_RE = re.compile(r"part-\d{5}-([0-9a-f-]{36})\.c000\.csv")

# DATASUS FTP (aggregated data)
DATASUS_FTP_HOST = "ftp.datasus.gov.br"
DATASUS_FTP_PATH = "/dissemin/publicos/PNI/DADOS/"

# DATASUS FTP (SINASC — live births)
# 1996_/ is the live directory. NOV/DNRES/, read until 2026-12-16, is frozen:
# it stops at 2022 and holds superseded versions of 2013 and 2016.
SINASC_FTP_MODERN = "/dissemin/publicos/SINASC/1996_/Dados/DNRES/"
SINASC_FTP_OLD = "/dissemin/publicos/SINASC/1994_1995/Dados/DNRES/"
# No year ceiling: check_sinasc() goes up to the last year in the listing. The
# hardcoded 2022 hid 2023, 2024 and 2025 from this check.
SINASC_YEAR_START = 1994

# DATASUS FTP (SIH — hospital admissions)
SIH_FTP_MODERN = "/dissemin/publicos/SIHSUS/200801_/Dados/"
SIH_FTP_LEGACY = "/dissemin/publicos/SIHSUS/199201_200712/Dados/"
# No year ceiling here: check_sih() goes up to the current year. A hardcoded
# 2026 would have stopped checking new data in January 2027, silently.

# Published with zero records (header only), so there is nothing to
# redistribute. Counted as "missing" until 2026-12-16, which kept sih-sp
# permanently behind and launched its pipeline every week for nothing. The size
# is part of the key: if DATASUS republishes the file, it is checked again.
SIH_EMPTY_AT_SOURCE = {"SPAP0710.DBC": 619, "SPAC0909.DBC": 1193}
# SIH file types redistributed as sub-modules of the sih/ namespace.
# Key = sync-status dataset id; prefix = R2 prefix (manifest lives at
# <prefix>/manifest.json); tipo = FTP filename prefix; year_start = first
# year the type exists on the FTP (SP only starts in 1997).
SIH_TYPES = {
    "sih-rd": {"tipo": "RD", "prefix": "sih/rd", "year_start": 1992},
    "sih-sp": {"tipo": "SP", "prefix": "sih/sp", "year_start": 1997},
}

MONTHS_PT = ["jan", "fev", "mar", "abr", "mai", "jun",
             "jul", "ago", "set", "out", "nov", "dez"]

UFS = sorted([
    "AC", "AL", "AM", "AP", "BA", "CE", "DF", "ES", "GO", "MA", "MG",
    "MS", "MT", "PA", "PB", "PE", "PI", "PR", "RJ", "RN", "RO", "RR",
    "RS", "SC", "SE", "SP", "TO",
])

# Network resilience
HTTP_TIMEOUT = 30
FTP_TIMEOUT = 30
MAX_RETRIES = 3
# The FTP drops most connections from outside Brazil but answers at once when it
# accepts. Three tries within 6 s left the SIH unmeasured in 3 of 8 runs.
FTP_MAX_RETRIES = 10
FTP_RETRY_WAIT = 20  # seconds between attempts
RETRY_BACKOFF = 2  # seconds, multiplied by attempt number

# Empty .dbf files on DATASUS FTP are ~257 bytes (header only, 0 records).
# Files below this threshold are treated as "not published".
EMPTY_DBF_THRESHOLD = 500


# ---------------------------------------------------------------------------
# Network helpers
# ---------------------------------------------------------------------------


def utc_now_iso():
    """Instante atual em ISO-8601 UTC com sufixo Z, sem fração de segundo."""
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def http_head(url):
    """HTTP HEAD request with retry. Returns metadata dict."""
    for attempt in range(1, MAX_RETRIES + 1):
        try:
            req = urllib.request.Request(url, method="HEAD")
            with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT) as resp:
                return {
                    "exists": True,
                    "size_bytes": int(resp.headers.get("Content-Length", 0)),
                    "etag": resp.headers.get("ETag", ""),
                    "last_modified": resp.headers.get("Last-Modified", ""),
                }
        except urllib.error.HTTPError as e:
            if e.code in (403, 404):
                # OpenDATASUS returns 403 for missing files (not 404)
                return {"exists": False}
            if attempt < MAX_RETRIES:
                time.sleep(RETRY_BACKOFF * attempt)
                continue
            return {"exists": False, "error": f"HTTP {e.code}"}
        except (urllib.error.URLError, TimeoutError, OSError):
            if attempt < MAX_RETRIES:
                time.sleep(RETRY_BACKOFF * attempt)
                continue
            return {"exists": False, "error": "network error"}
    return {"exists": False, "error": "max retries"}


def covid_portal_hash():
    """
    Publication hash listed on the portal, or None if it cannot be told.

    The hash is part of every CSV name and changes at each republication.
    """
    hashes = set()
    for rid in COVID_PORTAL_RESOURCES:
        req = urllib.request.Request(
            f"{COVID_PORTAL}/resource/{rid}",
            headers={"User-Agent": "Mozilla/5.0 healthbr-data"},
        )
        try:
            with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT) as resp:
                html = resp.read().decode("utf-8", "replace")
        except (urllib.error.URLError, TimeoutError, OSError):
            continue
        hashes.update(COVID_HASH_RE.findall(html))
    return hashes.pop() if len(hashes) == 1 else None


def covid_head_uf(uf, pub_hash):
    """HEAD the CSV parts of one UF. Returns (first url, list of http_head)."""
    urls = [
        f"{COVID_BASE_URL}/uf%3D{uf}/part-{i:05d}-{pub_hash}.c000.csv"
        for i in range(COVID_PARTS)
    ]
    return urls[0], [http_head(u) for u in urls]


def ftp_list_pni():
    """
    Connect to DATASUS FTP and LIST the PNI/DADOS directory.
    Returns {"success": bool, "files": {FILENAME: size_bytes}, "error": str|None}.
    Single connection, reused for both doses and cobertura checks.
    """
    for attempt in range(1, FTP_MAX_RETRIES + 1):
        try:
            ftp = ftplib.FTP(timeout=FTP_TIMEOUT)
            ftp.connect(DATASUS_FTP_HOST)
            ftp.login()  # anonymous

            lines = []
            ftp.retrlines(f"LIST {DATASUS_FTP_PATH}", lines.append)

            files = {}
            for line in lines:
                parts = line.split()
                if not parts:
                    continue
                name = parts[-1].upper()
                size = None
                # Windows format: "05-23-19  05:19PM  14843 FILENAME"
                if len(parts) >= 4 and parts[-2].isdigit():
                    size = int(parts[-2])
                # Unix format: "-rw-r--r-- 1 user group SIZE ... FILENAME"
                elif len(parts) >= 9:
                    try:
                        size = int(parts[4])
                    except ValueError:
                        pass
                if size is not None:
                    files[name] = size

            ftp.quit()
            return {"success": True, "files": files, "error": None}

        # ftplib.all_errors já é tupla (inclui OSError, logo TimeoutError);
        # aninhá-la noutra tupla faz o except levantar TypeError na 1ª falha.
        except ftplib.all_errors as e:
            if attempt < FTP_MAX_RETRIES:
                time.sleep(FTP_RETRY_WAIT)
                continue
            # EOFError (conexão fechada) tem str vazia: guardar ao menos o tipo.
            return {"success": False, "files": {}, "error": str(e) or type(e).__name__}

    return {"success": False, "files": {}, "error": "max retries"}


def ftp_list_sinasc():
    """
    Connect to DATASUS FTP and LIST both SINASC directories (1996_ + 1994_1995).
    Returns {"success": bool, "files": {FILENAME: size_bytes}, "error": str|None}.
    Filenames are uppercased for consistent comparison.
    """
    for attempt in range(1, FTP_MAX_RETRIES + 1):
        try:
            ftp = ftplib.FTP(timeout=FTP_TIMEOUT)
            ftp.connect(DATASUS_FTP_HOST)
            ftp.login()  # anonymous

            files = {}
            for ftp_path in (SINASC_FTP_MODERN, SINASC_FTP_OLD):
                lines = []
                ftp.retrlines(f"LIST {ftp_path}", lines.append)

                for line in lines:
                    parts = line.split()
                    if not parts:
                        continue
                    name = parts[-1].upper()
                    size = None
                    # Windows format: "05-23-19  05:19PM  14843 FILENAME"
                    if len(parts) >= 4 and parts[-2].isdigit():
                        size = int(parts[-2])
                    # Unix format: "-rw-r--r-- 1 user group SIZE ... FILENAME"
                    elif len(parts) >= 9:
                        try:
                            size = int(parts[4])
                        except ValueError:
                            pass
                    if size is not None:
                        # Diretórios listados em ordem de precedência (era
                        # moderna primeiro): um nome repetido na era antiga
                        # (ex.: ANT/DNRES/DNAC2014.dbc, 2018, tamanho
                        # diferente) NÃO pode sobrescrever o da moderna —
                        # o pipeline baixa da moderna, e o engine marcava
                        # 'outdated' para sempre.
                        files.setdefault(name, size)

            ftp.quit()
            return {"success": True, "files": files, "error": None}

        # ftplib.all_errors já é tupla (inclui OSError, logo TimeoutError);
        # aninhá-la noutra tupla faz o except levantar TypeError na 1ª falha.
        except ftplib.all_errors as e:
            if attempt < FTP_MAX_RETRIES:
                time.sleep(FTP_RETRY_WAIT)
                continue
            # EOFError (conexão fechada) tem str vazia: guardar ao menos o tipo.
            return {"success": False, "files": {}, "error": str(e) or type(e).__name__}

    return {"success": False, "files": {}, "error": "max retries"}


def ftp_list_sih():
    """
    Connect to DATASUS FTP and LIST both SIH directories (modern + legacy).
    Returns {"success": bool, "files": {FILENAME: size_bytes}, "error": str|None}.
    Filenames are uppercased for consistent comparison.
    """
    for attempt in range(1, FTP_MAX_RETRIES + 1):
        try:
            ftp = ftplib.FTP(timeout=FTP_TIMEOUT)
            ftp.connect(DATASUS_FTP_HOST)
            ftp.login()  # anonymous

            files = {}
            for ftp_path in (SIH_FTP_MODERN, SIH_FTP_LEGACY):
                lines = []
                ftp.retrlines(f"LIST {ftp_path}", lines.append)

                for line in lines:
                    parts = line.split()
                    if not parts:
                        continue
                    name = parts[-1].upper()
                    size = None
                    # Windows format: "05-23-19  05:19PM  14843 FILENAME"
                    if len(parts) >= 4 and parts[-2].isdigit():
                        size = int(parts[-2])
                    # Unix format: "-rw-r--r-- 1 user group SIZE ... FILENAME"
                    elif len(parts) >= 9:
                        try:
                            size = int(parts[4])
                        except ValueError:
                            pass
                    if size is not None:
                        # Diretórios listados em ordem de precedência (era
                        # moderna primeiro): um nome repetido na era antiga
                        # (ex.: ANT/DNRES/DNAC2014.dbc, 2018, tamanho
                        # diferente) NÃO pode sobrescrever o da moderna —
                        # o pipeline baixa da moderna, e o engine marcava
                        # 'outdated' para sempre.
                        files.setdefault(name, size)

            ftp.quit()
            # `listed_at` é o instante da conferência que as marcas por
            # partição afirmam (S2): o LIST foi lido agora, não "a rodada".
            return {"success": True, "files": files, "error": None,
                    "listed_at": utc_now_iso()}

        # ftplib.all_errors já é tupla (inclui OSError, logo TimeoutError);
        # aninhá-la noutra tupla faz o except levantar TypeError na 1ª falha.
        except ftplib.all_errors as e:
            if attempt < FTP_MAX_RETRIES:
                time.sleep(FTP_RETRY_WAIT)
                continue
            # EOFError (conexão fechada) tem str vazia: guardar ao menos o tipo.
            return {"success": False, "files": {}, "error": str(e) or type(e).__name__}

    return {"success": False, "files": {}, "error": "max retries"}


# ---------------------------------------------------------------------------
# R2 helpers
# ---------------------------------------------------------------------------


def get_r2_client():
    """Create boto3 S3 client for Cloudflare R2."""
    missing = [v for v in ("R2_ACCESS_KEY_ID", "R2_SECRET_ACCESS_KEY", "R2_ENDPOINT")
               if v not in os.environ]
    if missing:
        print(f"ERROR: missing env vars: {', '.join(missing)}", file=sys.stderr)
        sys.exit(1)
    return boto3.client(
        "s3",
        endpoint_url=os.environ["R2_ENDPOINT"],
        aws_access_key_id=os.environ["R2_ACCESS_KEY_ID"],
        aws_secret_access_key=os.environ["R2_SECRET_ACCESS_KEY"],
    )


def load_manifest(r2_client, key):
    """Load manifest.json from R2. Returns dict or None."""
    try:
        resp = r2_client.get_object(Bucket=R2_BUCKET, Key=key)
        return json.loads(resp["Body"].read())
    except Exception as e:
        print(f"  WARNING: cannot load {key}: {e}", file=sys.stderr)
        return None


# ---------------------------------------------------------------------------
# Marcas de conferência por partição (S2)
# ---------------------------------------------------------------------------


def mark_for(status, manifest_part, source_meta, checked_at):
    """
    Marca de conferência de UMA partição, ou None. Pura.

    Só ganha marca a partição `in_sync` cuja comparação de tamanho DE FATO
    aconteceu (tamanho presente dos dois lados e igual). `outdated`,
    `missing`, `check_failed` e a partição sem tamanho registrado não ganham
    instante novo: o campo afirma conferência feita, nunca tentativa. O
    tamanho comparado viaja na marca para `apply_check_marks` recusar a
    marca se o pipeline reescreveu a partição entre o LIST e a gravação.
    """
    if status != "in_sync" or not manifest_part:
        return None
    stored_size = manifest_part.get("source_size_bytes")
    current_size = source_meta.get("size_bytes")
    if not stored_size or not current_size or stored_size != current_size:
        return None
    return {
        "last_checked_at": checked_at,
        "check_method": "size",
        "source_size_bytes": stored_size,
    }


def apply_check_marks(manifest, marks):
    """
    Grava as marcas nas partições do manifesto (em memória). Pura no
    sentido que importa: só toca `last_checked_at` e `check_method` das
    partições marcadas; nunca o cabeçalho (`last_updated` continua sendo a
    edição dos DADOS, o contrato do manifest-summary) nem outra partição.
    Partição ausente, ou cujo `source_size_bytes` já não é o comparado (o
    pipeline a reescreveu depois do LIST), fica como está.
    Devolve quantas partições receberam a marca.
    """
    partitions = manifest.get("partitions") or {}
    applied = 0
    for key, mark in marks.items():
        part = partitions.get(key)
        if not part or part.get("source_size_bytes") != mark["source_size_bytes"]:
            continue
        part["last_checked_at"] = mark["last_checked_at"]
        part["check_method"] = mark["check_method"]
        applied += 1
    return applied


def _put_object_if_match(r2_client, etag, **kwargs):
    """
    PutObject condicional ao ETag lido (extensão do R2: `If-Match` no PUT;
    412 PreconditionFailed se o objeto mudou). O boto3 valida os parâmetros
    antes de montar a requisição, então o cabeçalho entra pelo sistema de
    eventos, como documenta a Cloudflare (r2/examples/aws/custom-header).
    """
    events = r2_client.meta.events

    def add_header(params, **_):
        params["headers"]["If-Match"] = etag

    events.register("before-call.s3.PutObject", add_header, unique_id="s2-if-match")
    try:
        return r2_client.put_object(**kwargs)
    finally:
        events.unregister("before-call.s3.PutObject", unique_id="s2-if-match")


def _is_precondition_failed(exc):
    resp = getattr(exc, "response", None) or {}
    code = (resp.get("Error") or {}).get("Code")
    status = (resp.get("ResponseMetadata") or {}).get("HTTPStatusCode")
    return code == "PreconditionFailed" or status == 412


def write_check_marks(r2_client, key, marks, put=_put_object_if_match,
                      retries=CHECK_MARK_RETRIES):
    """
    Lê `key`, aplica as marcas e regrava com `If-Match` no ETag lido.
    Um 412 significa que alguém (o pipeline, na VPS) reescreveu o manifesto
    entre a leitura e a escrita: relê e reaplica, até `retries` vezes —
    a cópia nova pode ter partições que a antiga não tinha, e regravar a
    antiga por cima as apagaria. Qualquer outra falha vira `error` no
    resultado (a rodada segue; o sync-status mostra que a marca não saiu).
    Devolve {"written": n, "attempts": k, "error": str|None}.
    """
    result = {"written": 0, "attempts": 0, "error": None}
    if not marks:
        return result
    for attempt in range(1, retries + 1):
        result["attempts"] = attempt
        try:
            resp = r2_client.get_object(Bucket=R2_BUCKET, Key=key)
            etag = resp["ETag"]
            manifest = json.loads(resp["Body"].read())
            applied = apply_check_marks(manifest, marks)
            if applied == 0:
                return result
            body = json.dumps(manifest, indent=2, ensure_ascii=False).encode("utf-8")
            extra = {}
            if resp.get("ContentType"):
                extra["ContentType"] = resp["ContentType"]
            if resp.get("CacheControl"):
                extra["CacheControl"] = resp["CacheControl"]
            put(r2_client, etag, Bucket=R2_BUCKET, Key=key, Body=body, **extra)
            result["written"] = applied
            return result
        except Exception as e:  # noqa: BLE001 — a rodada não pode cair por causa da marca
            if _is_precondition_failed(e) and attempt < retries:
                print(f"  {key}: manifesto mudou durante a gravação (412); relendo",
                      file=sys.stderr)
                continue
            result["error"] = f"{type(e).__name__}: {e}"
            print(f"  WARNING: marcas de conferência NÃO gravadas em {key}: "
                  f"{result['error']}", file=sys.stderr)
            return result
    return result


# ---------------------------------------------------------------------------
# Status classification
# ---------------------------------------------------------------------------


def classify(source_exists, has_manifest, manifest_part, source_meta):
    """
    Classify sync status for a partition.
    Returns (status, notes).

    Statuses: in_sync, outdated, missing, not_published, extra, check_failed
    """
    # Network error → can't determine
    if source_meta.get("error"):
        return "check_failed", f"Source check error: {source_meta['error']}"

    if not source_exists and not has_manifest:
        return "not_published", None

    if source_exists and not has_manifest:
        return "missing", "Source available, not yet processed"

    if not source_exists and has_manifest:
        return "extra", "In redistribution but not found at source"

    # Both exist — check if source was updated after last processing
    stored_etag = (manifest_part or {}).get("source_etag")
    stored_size = (manifest_part or {}).get("source_size_bytes")
    current_etag = source_meta.get("etag", "")
    current_size = source_meta.get("size_bytes")

    # ETag comparison (primary signal)
    if stored_etag and current_etag and stored_etag != current_etag:
        return "outdated", "Source ETag changed since last processing"

    # Size comparison (secondary signal — FTP has no ETag)
    if stored_size and current_size and stored_size != current_size:
        return "outdated", f"Source size changed ({stored_size} -> {current_size})"

    return "in_sync", None


def classify_covid(heads, manifest_part, pub_hash, portal_hash):
    """
    Classify one COVID UF from the HEADs of its parts.
    Returns (status, notes, source_meta).

    ETags are joined with "|", as the pipeline records them. The Ministry
    removes the previous publication, so "the files we downloaded are gone"
    means a new one exists, unless the portal still lists the same hash.
    """
    found = [h for h in heads if h.get("exists")]
    meta = {
        "exists": bool(found),
        "etag": "|".join(h["etag"] for h in found),
        "size_bytes": sum(h["size_bytes"] for h in found),
    }
    errors = [h["error"] for h in heads if h.get("error")]
    if errors:
        return "check_failed", f"Source check error: {errors[0]}", meta
    if not found:
        if portal_hash is None and manifest_part is not None:
            return (
                "outdated",
                f"Publication {pub_hash} is gone from the source (replaced)",
                meta,
            )
        return "check_failed", f"No file of publication {pub_hash} at source", meta
    if len(found) < len(heads):
        return "check_failed", f"Only {len(found)} of {len(heads)} parts at source", meta
    return (*classify(True, manifest_part is not None, manifest_part, meta), meta)


# ---------------------------------------------------------------------------
# Dataset checkers
# ---------------------------------------------------------------------------


def check_sipni_microdados(r2_client):
    """
    Check SI-PNI microdata (rotina): S3 HEAD per month (2020–present).
    URL patterns:
      PNI/json/vacinacao_{month_pt}_{year}.json.zip      (pre-2025)
      PNI/json/vacinacao_{month_pt}_{year}_json.zip       (2025+)
    """
    print("  sipni-microdados: loading manifest...")
    manifest = load_manifest(r2_client, "sipni/manifest.json")
    if not manifest:
        return {
            "status": "check_failed", "summary": {}, "details": [],
            "error": "Could not load manifest",
        }

    partitions = manifest.get("partitions", {})
    now = datetime.now(timezone.utc)

    details = []
    counters = {}

    # Check all months from 2020-01 through current month
    print("  sipni-microdados: checking source ", end="", flush=True)
    for year in range(2020, now.year + 1):
        max_month = now.month if year == now.year else 12
        for month in range(1, max_month + 1):
            key = f"{year}-{month:02d}"
            month_pt = MONTHS_PT[month - 1]

            # Try both URL patterns
            urls = [
                f"{OPENDATASUS_BASE}/PNI/json/vacinacao_{month_pt}_{year}.json.zip",
                f"{OPENDATASUS_BASE}/PNI/json/vacinacao_{month_pt}_{year}_json.zip",
            ]

            source = {"exists": False}
            used_url = urls[0]
            for url in urls:
                result = http_head(url)
                if result.get("exists"):
                    source = result
                    used_url = url
                    break
                # If error (not just 403/404), propagate it
                if result.get("error"):
                    source = result
                    break

            mpart = partitions.get(key)
            status, notes = classify(
                source.get("exists", False), mpart is not None, mpart, source,
            )
            counters[status] = counters.get(status, 0) + 1

            sym = {"in_sync": ".", "outdated": "!", "missing": "X",
                   "not_published": "-", "extra": "?", "check_failed": "E"}
            print(sym.get(status, "?"), end="", flush=True)

            details.append({
                "partition": key,
                "status": status,
                "source": {
                    "exists": source.get("exists", False),
                    "url": used_url,
                    "size_bytes": source.get("size_bytes"),
                    "etag": source.get("etag"),
                    "last_modified": source.get("last_modified"),
                },
                "redistribution": {
                    "exists": mpart is not None,
                    "total_records": mpart["total_records"] if mpart else None,
                    "total_size_bytes": mpart["total_size_bytes"] if mpart else None,
                    "output_file_count": len(mpart["output_files"]) if mpart else 0,
                    "processing_timestamp": (
                        mpart.get("processing_timestamp") if mpart else None
                    ),
                },
                "notes": notes,
            })

    print()

    overall = "in_sync"
    if counters.get("missing", 0) > 0 or counters.get("outdated", 0) > 0:
        overall = "outdated"
    if counters.get("check_failed", 0) > 0 and not counters.get("in_sync", 0):
        overall = "check_failed"

    return {
        "status": overall,
        "summary": {"total_checked": len(details), **counters},
        "details": details,
    }


def check_sipni_covid(r2_client):
    """
    Check SI-PNI COVID microdata: S3 HEAD of the 5 CSV parts of each UF,
    compared by ETag with what the pipeline recorded in the manifest.

    The publication hash comes from the portal; if the portal does not
    answer, from the source_url of each UF in the manifest.
    """
    print("  sipni-covid: loading manifest...")
    manifest = load_manifest(r2_client, "sipni/covid/manifest.json")
    if not manifest:
        return {
            "status": "check_failed", "summary": {}, "details": [],
            "error": "Could not load manifest",
        }

    partitions = manifest.get("partitions", {})
    portal_hash = covid_portal_hash()
    print(f"  sipni-covid: publication on the portal: {portal_hash or 'unknown'}")

    recorded = {}
    for uf, part in partitions.items():
        match = COVID_HASH_RE.search(part.get("source_url") or "")
        if match:
            recorded[uf] = match.group(1)
    any_recorded = next(iter(recorded.values()), None)
    hashes = {uf: portal_hash or recorded.get(uf) or any_recorded for uf in UFS}
    if not all(hashes.values()):
        return {
            "status": "check_failed", "summary": {}, "details": [],
            "error": "Publication hash unknown (portal and manifest)",
        }

    with ThreadPoolExecutor(8) as pool:
        checked = list(pool.map(lambda uf: covid_head_uf(uf, hashes[uf]), UFS))

    details = []
    counters = {}

    print("  sipni-covid: checking source ", end="", flush=True)
    for uf, (url, heads) in zip(UFS, checked):
        mpart = partitions.get(uf)
        status, notes, meta = classify_covid(heads, mpart, hashes[uf], portal_hash)
        counters[status] = counters.get(status, 0) + 1

        sym = {"in_sync": ".", "outdated": "!", "missing": "X",
               "not_published": "-", "extra": "?", "check_failed": "E"}
        print(sym.get(status, "?"), end="", flush=True)

        details.append({
            "partition": uf,
            "status": status,
            "source": {
                "type": "s3_head",
                "exists": meta["exists"],
                "url": url,
                "size_bytes": meta["size_bytes"],
                "etag": meta["etag"],
                "last_modified": heads[0].get("last_modified"),
            },
            "redistribution": {
                "exists": mpart is not None,
                "total_records": mpart.get("total_records") if mpart else None,
                "total_size_bytes": (
                    mpart.get("total_size_bytes") if mpart else None
                ),
                "output_file_count": (
                    len(mpart["output_files"]) if mpart else 0
                ),
                "processing_timestamp": (
                    mpart.get("processing_timestamp") if mpart else None
                ),
            },
            "notes": notes,
        })

    print()

    overall = "in_sync"
    if counters.get("missing", 0) > 0 or counters.get("outdated", 0) > 0:
        overall = "outdated"
    if counters.get("check_failed", 0) > 0 and not counters.get("in_sync", 0):
        overall = "check_failed"

    return {
        "status": overall,
        "summary": {"total_checked": len(details), **counters},
        "details": details,
    }


def check_sipni_agregados(r2_client, tipo, ftp_listing):
    """
    Check SI-PNI agregados (doses or cobertura) against FTP listing.

    tipo: "doses" or "cobertura"
    ftp_listing: pre-fetched result from ftp_list_pni()
    File patterns: DPNIUFYY.DBF (doses), CPNIUFYY.DBF (cobertura)
    """
    prefix_char = "D" if tipo == "doses" else "C"
    manifest_key = f"sipni/agregados/{tipo}/manifest.json"

    print(f"  sipni-agregados-{tipo}: loading manifest...")
    manifest = load_manifest(r2_client, manifest_key)
    if not manifest:
        return {
            "status": "check_failed", "summary": {}, "details": [],
            "error": "Could not load manifest",
        }

    if not ftp_listing["success"]:
        return {
            "status": "check_failed", "summary": {}, "details": [],
            "error": f"FTP failed: {ftp_listing['error']}",
        }

    partitions = manifest.get("partitions", {})
    ftp_files = ftp_listing["files"]

    details = []
    counters = {}

    for year in range(1994, 2020):
        yy = f"{year % 100:02d}"
        for uf in UFS:
            key = f"{year}-{uf}"
            filename = f"{prefix_char}PNI{uf}{yy}.DBF"

            ftp_size = ftp_files.get(filename)
            source_exists = (
                ftp_size is not None and ftp_size > EMPTY_DBF_THRESHOLD
            )

            source = {
                "exists": source_exists,
                "filename": filename,
                "size_bytes": ftp_size,
            }

            mpart = partitions.get(key)
            status, notes = classify(
                source_exists, mpart is not None, mpart, source,
            )
            counters[status] = counters.get(status, 0) + 1

            details.append({
                "partition": key,
                "status": status,
                "source": source,
                "redistribution": {
                    "exists": mpart is not None,
                    "total_records": (
                        mpart["total_records"] if mpart else None
                    ),
                    "total_size_bytes": (
                        mpart["total_size_bytes"] if mpart else None
                    ),
                    "processing_timestamp": (
                        mpart.get("processing_timestamp") if mpart else None
                    ),
                },
                "notes": notes,
            })

    n = len(details)
    sync = counters.get("in_sync", 0)
    print(f"  sipni-agregados-{tipo}: {n} checked, {sync} in_sync")

    overall = "in_sync"
    if counters.get("missing", 0) > 0 or counters.get("outdated", 0) > 0:
        overall = "outdated"

    return {
        "status": overall,
        "summary": {"total_checked": n, **counters},
        "details": details,
    }


def check_sinasc(r2_client, ftp_listing):
    """
    Check SINASC (live births) against FTP listing.

    FTP file patterns:
      Modern (1996 on):   DN{UF}{YYYY}.DBC  in 1996_/Dados/DNRES/
      Old    (1994–1995): DNR{UF}{YYYY}.DBC in 1994_1995/Dados/DNRES/

    Manifest partition keys: "{year}-{uf}" (e.g., "2022-SP")
    """
    print("  sinasc: loading manifest...")
    manifest = load_manifest(r2_client, "sinasc/manifest.json")
    if not manifest:
        return {
            "status": "check_failed", "summary": {}, "details": [],
            "error": "Could not load manifest",
        }

    if not ftp_listing["success"]:
        return {
            "status": "check_failed", "summary": {}, "details": [],
            "error": f"FTP failed: {ftp_listing['error']}",
        }

    partitions = manifest.get("partitions", {})
    ftp_files = ftp_listing["files"]

    details = []
    counters = {}

    # Final files only: PRELIM/ is not listed.
    years = [
        int(m.group(1))
        for m in (re.fullmatch(r"DN[A-Z]{2}(\d{4})\.DBC", f) for f in ftp_files)
        if m and int(m.group(1)) >= 1996
    ]
    if not years:
        return {
            "status": "check_failed", "summary": {}, "details": [],
            "error": "FTP listing has no SINASC file from 1996 on",
        }

    for year in range(SINASC_YEAR_START, max(years) + 1):
        for uf in UFS:
            key = f"{year}-{uf}"

            # Build expected filename (matches pipeline info_arquivo logic)
            if year <= 1995:
                filename = f"DNR{uf}{year}.DBC"
            else:
                filename = f"DN{uf}{year}.DBC"

            ftp_size = ftp_files.get(filename)
            # .dbc files can be small but valid; use a lower threshold
            # than .dbf (header-only .dbc is ~100 bytes)
            source_exists = ftp_size is not None and ftp_size > EMPTY_DBF_THRESHOLD

            source = {
                "exists": source_exists,
                "filename": filename,
                "size_bytes": ftp_size,
            }

            mpart = partitions.get(key)
            status, notes = classify(
                source_exists, mpart is not None, mpart, source,
            )
            counters[status] = counters.get(status, 0) + 1

            details.append({
                "partition": key,
                "status": status,
                "source": source,
                "redistribution": {
                    "exists": mpart is not None,
                    "total_records": (
                        mpart["total_records"] if mpart else None
                    ),
                    "total_size_bytes": (
                        mpart["total_size_bytes"] if mpart else None
                    ),
                    "processing_timestamp": (
                        mpart.get("processing_timestamp") if mpart else None
                    ),
                },
                "notes": notes,
            })

    n = len(details)
    sync = counters.get("in_sync", 0)
    print(f"  sinasc: {n} checked, {sync} in_sync")

    overall = "in_sync"
    if counters.get("missing", 0) > 0 or counters.get("outdated", 0) > 0:
        overall = "outdated"

    return {
        "status": overall,
        "summary": {"total_checked": n, **counters},
        "last_source_year": max(years),
        "details": details,
    }


def track_lag(results, previous, checked_at):
    """
    Carry, across runs, since when each partition is behind its source.

    The sync-status only said "behind now"; nobody could tell one day from one
    month. Adds to each dataset block (in place):
      last_measured_at — last run that really compared it with the source;
      behind_since     — {partition: first run that saw it missing/outdated}.
    A run that could not measure (check_failed) keeps both as they were: not
    measuring neither proves nor clears a lag.
    """
    for key, ds in results.items():
        old = previous.get(key, {})
        if ds.get("status") == "check_failed":
            ds["last_measured_at"] = old.get("last_measured_at")
            ds["behind_since"] = old.get("behind_since", {})
            continue
        seen = old.get("behind_since", {})
        ds["last_measured_at"] = checked_at
        ds["behind_since"] = {
            d["partition"]: seen.get(d["partition"], checked_at)
            for d in ds.get("details", [])
            if d.get("status") in ("missing", "outdated")
        }


def check_sih(r2_client, ftp_listing, dataset_id="sih-rd"):
    """
    Check one SIH file type (RD or SP) against the FTP listing.

    FTP file pattern: {TIPO}{UF}{AA}{MM}.DBC
      where TIPO = RD | SP, AA = 2-digit year, MM = 2-digit month
      Example: RDSP2401.DBC = AIH reduzida, SP, Jan 2024

    Both FTP eras use the same naming convention, just in different
    directories. The ftp_list_sih() merges both.

    Manifest partition keys: "{year}-{month:02d}-{uf}" (e.g., "2024-01-SP")

    Returns (result, marks): `result` is the sync-status block; `marks` are
    the per-partition check marks (S2) this listing proved, keyed by
    partition — empty when the FTP listing failed (nothing was checked).
    """
    cfg = SIH_TYPES[dataset_id]
    tipo, prefix, year_start = cfg["tipo"], cfg["prefix"], cfg["year_start"]
    marks = {}
    print(f"  {dataset_id}: loading manifest...")
    manifest = load_manifest(r2_client, f"{prefix}/manifest.json")
    if not manifest:
        return {
            "status": "check_failed", "summary": {}, "details": [],
            "error": f"Could not load {prefix}/manifest.json "
                     "(module not bootstrapped yet?)",
        }, marks

    if not ftp_listing["success"]:
        return {
            "status": "check_failed", "summary": {}, "details": [],
            "error": f"FTP failed: {ftp_listing['error']}",
        }, marks

    partitions = manifest.get("partitions", {})
    ftp_files = ftp_listing["files"]
    now = datetime.now(timezone.utc)
    checked_at = ftp_listing.get("listed_at") or utc_now_iso()

    details = []
    counters = {}

    for year in range(year_start, now.year + 1):
        max_month = now.month if year == now.year else 12
        yy = f"{year % 100:02d}"
        for month in range(1, max_month + 1):
            for uf in UFS:
                key = f"{year}-{month:02d}-{uf}"
                filename = f"{tipo}{uf}{yy}{month:02d}.DBC"

                ftp_size = ftp_files.get(filename)
                source_exists = (
                    ftp_size is not None and ftp_size > EMPTY_DBF_THRESHOLD
                    and SIH_EMPTY_AT_SOURCE.get(filename) != ftp_size
                )

                source = {
                    "exists": source_exists,
                    "filename": filename,
                    "size_bytes": ftp_size,
                }

                mpart = partitions.get(key)
                status, notes = classify(
                    source_exists, mpart is not None, mpart, source,
                )
                counters[status] = counters.get(status, 0) + 1
                mark = mark_for(status, mpart, source, checked_at)
                if mark:
                    marks[key] = mark

                details.append({
                    "partition": key,
                    "status": status,
                    "source": source,
                    "redistribution": {
                        "exists": mpart is not None,
                        "total_records": (
                            mpart["total_records"] if mpart else None
                        ),
                        "total_size_bytes": (
                            mpart["total_size_bytes"] if mpart else None
                        ),
                        "processing_timestamp": (
                            mpart.get("processing_timestamp") if mpart else None
                        ),
                        # Última conferência registrada ANTES desta rodada
                        # (a marca desta rodada só existe depois da gravação).
                        "last_checked_at": (
                            mpart.get("last_checked_at") if mpart else None
                        ),
                        "check_method": (
                            mpart.get("check_method") if mpart else None
                        ),
                    },
                    "notes": notes,
                })

    n = len(details)
    sync = counters.get("in_sync", 0)
    print(f"  {dataset_id}: {n} checked, {sync} in_sync")

    overall = "in_sync"
    if counters.get("missing", 0) > 0 or counters.get("outdated", 0) > 0:
        overall = "outdated"

    return {
        "status": overall,
        "summary": {"total_checked": n, **counters},
        "details": details,
    }, marks


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------


def main():
    parser = argparse.ArgumentParser(
        description=(
            "Compare official sources with healthbr-data redistribution on R2."
        ),
    )
    parser.add_argument(
        "--output", "-o", required=True,
        help="Path for sync-status.json output.",
    )
    args = parser.parse_args()

    r2_client = get_r2_client()
    now = datetime.now(timezone.utc)

    print(f"healthbr-data sync check — {now.strftime('%Y-%m-%d %H:%M UTC')}")
    print("=" * 60)

    results = {}

    # --- S3-based datasets (HTTP HEAD requests) ---
    results["sipni-microdados"] = check_sipni_microdados(r2_client)

    results["sipni-covid"] = check_sipni_covid(r2_client)

    # --- FTP-based datasets (single connection, reused) ---
    print("  Connecting to DATASUS FTP...")
    ftp_listing = ftp_list_pni()
    if ftp_listing["success"]:
        print(f"  FTP: {len(ftp_listing['files'])} files listed")
    else:
        print(f"  FTP FAILED: {ftp_listing['error']}", file=sys.stderr)

    results["sipni-agregados-doses"] = check_sipni_agregados(
        r2_client, "doses", ftp_listing,
    )
    results["sipni-agregados-cobertura"] = check_sipni_agregados(
        r2_client, "cobertura", ftp_listing,
    )

    # --- FTP-based datasets: SINASC (separate connection) ---
    print("  Connecting to DATASUS FTP (SINASC)...")
    sinasc_listing = ftp_list_sinasc()
    if sinasc_listing["success"]:
        print(f"  FTP SINASC: {len(sinasc_listing['files'])} files listed")
    else:
        print(f"  FTP SINASC FAILED: {sinasc_listing['error']}", file=sys.stderr)

    results["sinasc"] = check_sinasc(r2_client, sinasc_listing)

    # --- FTP-based datasets: SIH (separate connection) ---
    print("  Connecting to DATASUS FTP (SIH)...")
    sih_listing = ftp_list_sih()
    if sih_listing["success"]:
        print(f"  FTP SIH: {len(sih_listing['files'])} files listed")
    else:
        print(f"  FTP SIH FAILED: {sih_listing['error']}", file=sys.stderr)

    sih_marks = {}
    for dataset_id in SIH_TYPES:
        results[dataset_id], sih_marks[dataset_id] = check_sih(
            r2_client, sih_listing, dataset_id,
        )

    # --- Marcas de conferência por partição (S2) ---
    # Grava no manifesto de cada dataset habilitado o instante em que esta
    # rodada conferiu a partição igual à fonte. Depois desta etapa o
    # manifest_summary.py (passo seguinte do workflow) copia os campos para
    # o resumo e os anuncia em summary.fields — é o que o consumidor lê.
    check_marks = {}
    for dataset_id in CHECK_MARK_DATASETS:
        marks = sih_marks.get(dataset_id, {})
        key = f"{SIH_TYPES[dataset_id]['prefix']}/manifest.json"
        if not sih_listing["success"]:
            check_marks[dataset_id] = {
                "skipped": f"FTP failed: {sih_listing['error']}",
            }
            print(f"  {dataset_id}: marcas de conferência puladas (FTP falhou)")
            continue
        wrote = write_check_marks(r2_client, key, marks)
        check_marks[dataset_id] = {
            "checked_at": sih_listing.get("listed_at"),
            "partitions": len(marks),
            **wrote,
        }
        print(f"  {dataset_id}: marcas de conferência — {len(marks)} partições "
              f"conferidas, {wrote['written']} gravadas em {key}"
              + (f" (ERRO: {wrote['error']})" if wrote["error"] else ""))

    # --- Há quanto tempo cada dataset está atrás da fonte / sem medição ---
    previous = load_manifest(r2_client, "sync-status.json") or {}
    track_lag(results, previous.get("datasets", {}), now.strftime("%Y-%m-%dT%H:%M:%SZ"))

    # --- Assemble output ---
    output = {
        "generated_at": now.isoformat(),
        "engine_version": ENGINE_VERSION,
        "datasets": results,
        "check_marks": check_marks,
    }

    # --- Summary ---
    print("\n" + "=" * 60)
    print("Summary:")
    for name, ds in results.items():
        s = ds.get("summary", {})
        parts = []
        for k in ("in_sync", "outdated", "missing", "not_published",
                   "extra", "check_failed"):
            v = s.get(k, 0)
            if v > 0:
                parts.append(f"{k}={v}")
        detail_str = ", ".join(parts) if parts else "no data"
        print(f"  {name}: {ds['status']} ({detail_str})")

    # --- Write output ---
    out_path = Path(args.output)
    out_path.write_text(
        json.dumps(output, indent=2, ensure_ascii=False),
        encoding="utf-8",
    )
    print(f"\nOutput written to: {out_path}")
    print(f"File size: {out_path.stat().st_size / 1024:.0f} KB")


if __name__ == "__main__":
    main()
