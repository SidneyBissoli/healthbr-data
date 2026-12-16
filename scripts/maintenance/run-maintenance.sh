#!/usr/bin/env bash
# ==============================================================================
# run-maintenance.sh — Orquestrador da manutenção (roda na VPS efêmera)
# ==============================================================================
#
# Executado pelo cloud-init da VPS criada pelo workflow maintenance.yml.
# Fluxo:
#   1. Baixa o sync-status.json mais recente do R2
#   2. prepare_maintenance.py decide quais pipelines rodar (e poda o controle
#      de versão das partições outdated de sih/sinasc)
#   3. Roda cada pipeline incremental
#   4. Commita os controles de versão atualizados de volta ao GitHub
#   5. Publica um resumo da rodada em maintenance/last-run.json no R2
#
# O upload do log completo e a AUTO-DELEÇÃO da VPS (hcloud server delete)
# ficam a cargo do cloud-init, para acontecerem mesmo se este script morrer
# no meio. O maintenance-reaper.yml é o backstop se até isso falhar.
#
# Pré-requisitos (garantidos pelo snapshot + cloud-init):
#   - R + arrow + read.dbc + pacotes do setup (reference-pipelines-pt.md, §2)
#   - python3 + polars + boto3, jq, rclone com remote "r2" configurado
#   - Repo clonado em $REPO com credencial de push (PAT na URL do remote)
#   - Env vars: R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY, R2_ENDPOINT
# ==============================================================================

set -uo pipefail

REPO="${REPO:-/root/healthbr-data}"
R2_REMOTE="r2:healthbr-data"
T_INICIO=$(date -u +%s)
FALHAS=()
RODADOS=()
# Teto da rodada inteira: 44h, abaixo das 48h em que o reaper derruba a VPS
LIMITE_TOTAL_S="${LIMITE_TOTAL_S:-158400}"
ESPERA_PASSADA_S="${ESPERA_PASSADA_S:-1800}"
PASSADAS="${PASSADAS:-4}"
RC_NAO_REPETIR=90   # pulado por condição que outra passada não muda
MOTIVO_PULO=""

log() { echo "[$(date -u +%H:%M:%S)] $*"; }

# Sobe o log parcial e os controles para o R2. Chamado após cada pipeline:
# o log fica observável DURANTE a rodada e sobrevive a qualquer morte da
# VPS (o upload do cloud-init ao final é só backup), e os checkpoints dos
# controles ficam garantidos mesmo se o upload interno do pipeline falhar.
publicar_progresso() {
  rclone copyto /root/maintenance.log "$R2_REMOTE/maintenance/last-run.log" \
    --s3-no-check-bucket 2>/dev/null \
    || log "AVISO: upload do log parcial falhou"
  for csv in data/controle_versao_*.csv; do
    rclone copyto "$csv" "$R2_REMOTE/maintenance/checkpoints/$(basename "$csv")" \
      --s3-no-check-bucket 2>/dev/null || true
  done
}

# Traduz o código de saída no motivo que vai para last-run.json. Um nome de
# dataset sem motivo ("sih-sp") não dizia se o FTP caiu, se o tempo acabou ou
# se o pipeline quebrou — só o log dizia.
motivo_da_falha() {
  case "$1" in
    0) echo "ok" ;;
    75) echo "ftp-indisponivel" ;;      # EX_TEMPFAIL: a fonte não respondeu
    76) echo "incompleto" ;;            # há arquivo publicado que não entrou
    124|137) echo "tempo-esgotado" ;;   # timeout / --kill-after
    *) echo "erro-$1" ;;
  esac
}

# Falha passageira (fonte muda, arquivo que ficou para trás, tempo esgotado)
# vale quantas passadas houver: cada uma retoma de onde a outra parou. Erro do
# próprio pipeline ganha só uma segunda chance, porque tende a se repetir.
vale_outra_passada() {
  local rc="$1" passada="$2"
  [ "$passada" -ge "$PASSADAS" ] && return 1
  case "$rc" in
    75|76|124|137) return 0 ;;
    *) [ "$passada" -eq 1 ] ;;
  esac
}

# Roda um pipeline com timeout e devolve o código de saída dele.
# O timeout faz um pipeline travado (FTP preso, worker morto) virar falha
# registrada em vez de rodada eterna; com os checkpoints, o custo de um kill é
# só o lote em andamento.
rodar_pipeline() {
  local ds="$1" restante="$2" teto=50400 n_boot
  [ "$restante" -lt "$teto" ] && teto="$restante"

  # Guarda: um bootstrap desse módulo em VPS dedicada (launch-bootstrap-vps.sh,
  # label modulo=<ds>) escreve no mesmo prefixo — nunca rodar em paralelo
  if [ -n "${HCLOUD_TOKEN:-}" ] && command -v hcloud >/dev/null 2>&1; then
    n_boot=$(hcloud server list --selector "healthbr=bootstrap,modulo=$ds" -o json 2>/dev/null \
               | jq length 2>/dev/null || echo 0)
    if [ "${n_boot:-0}" != "0" ]; then
      log "--- $ds: bootstrap em andamento em VPS dedicada — pulando nesta rodada ---"
      MOTIVO_PULO="bootstrap-em-andamento"
      return "$RC_NAO_REPETIR"
    fi
  fi

  case "$ds" in
    sinasc)
      timeout --kill-after=5m "$teto" Rscript scripts/pipeline/sinasc-pipeline-r.R
      ;;
    sih-rd|sih-sp)
      # sih-rd → SIH_TIPO=RD (sih/rd/), sih-sp → SIH_TIPO=SP (sih/sp/).
      # Saídas próprias: 75 (FTP fora do ar) e 76 (incompleto); nos dois casos
      # o que foi feito está persistido e a passada seguinte retoma.
      local tipo="${ds#sih-}"
      SIH_TIPO="${tipo^^}" SIH_SPRINT=3 timeout --kill-after=5m "$teto" \
        Rscript scripts/pipeline/sih-pipeline-r.R
      ;;
    sipni-microdados)
      CONTROLE_CSV_MICRODADOS="$REPO/data/controle_versao_microdata.csv" \
        timeout --kill-after=5m "$teto" \
        python3 scripts/pipeline/sipni-microdata-pipeline-python.py
      ;;
    sipni-covid)
      # Sem o controle no repo, o pipeline reprocessaria os ~272 GB do zero
      if [ ! -f "$REPO/data/controle_versao_covid.csv" ]; then
        log "AVISO: data/controle_versao_covid.csv ausente do repo;"
        log "       pulando sipni-covid para evitar reprocessamento total."
        MOTIVO_PULO="sem-controle"
        return "$RC_NAO_REPETIR"
      fi
      CONTROLE_CSV_COVID="$REPO/data/controle_versao_covid.csv" \
        timeout --kill-after=5m "$teto" \
        python3 scripts/pipeline/sipni-covid-pipeline.py
      ;;
    *)
      log "AVISO: dataset desconhecido '$ds'; ignorando"
      MOTIVO_PULO="desconhecido"
      return "$RC_NAO_REPETIR"
      ;;
  esac
}

# Os testes (run-maintenance-test.sh) carregam só as funções acima
if [ -n "${SO_FUNCOES:-}" ]; then return 0; fi

cd "$REPO" || { echo "FATAL: repo não encontrado em $REPO"; exit 1; }

log "=== Manutenção healthbr-data — $(date -u +%Y-%m-%dT%H:%M:%SZ) ==="

# --- 1. Estado de sincronização ----------------------------------------------

log "Baixando sync-status.json do R2..."
if ! rclone copyto "$R2_REMOTE/sync-status.json" /root/sync-status.json; then
  echo "FATAL: não foi possível baixar sync-status.json"
  exit 1
fi

# --- 1b. Restaurar checkpoints de rodada interrompida -------------------------
# Os pipelines sobem o controle de versão para maintenance/checkpoints/ a cada
# lote concluído. Se existem checkpoints, a rodada anterior morreu no meio —
# eles estão estritamente à frente do repo e evitam refazer horas de trabalho.
# (Após uma rodada 100% ok, o passo 4b limpa o diretório.)

for csv in controle_versao_sinasc.csv controle_versao_sih_rd.csv \
           controle_versao_sih_sp.csv controle_versao_microdata.csv \
           controle_versao_covid.csv; do
  if [ -n "$(rclone lsf "$R2_REMOTE/maintenance/checkpoints/$csv" 2>/dev/null)" ]; then
    rclone copyto "$R2_REMOTE/maintenance/checkpoints/$csv" "data/$csv" \
      && log "Checkpoint restaurado: $csv (rodada anterior interrompida)"
  fi
done

# --- 2. Plano de trabalho -----------------------------------------------------

log "Determinando datasets pendentes..."
DATASETS=$(python3 scripts/maintenance/prepare_maintenance.py \
  /root/sync-status.json "$REPO") || {
  echo "FATAL: prepare_maintenance.py falhou"
  exit 1
}

if [ -z "$DATASETS" ]; then
  log "Nada a fazer — todos os datasets automatizados em sincronia."
else
  # --- 3. Rodar pipelines -----------------------------------------------------
  # Até PASSADAS passadas: o que falhar roda de novo na mesma VPS, do ponto em
  # que parou (os controles já têm o que foi persistido). Sem isso, um soluço
  # do FTP na terça só era corrigido na segunda seguinte. Eram duas; em
  # 16/12/2026 o FTP ignorou conexões o dia todo e 12 arquivos do SINASC
  # ficaram para trás também na segunda.
  FILA="$DATASETS"
  for passada in $(seq 1 "$PASSADAS"); do
    REFAZER=()
    for ds in $FILA; do
      RESTANTE=$(( LIMITE_TOTAL_S - ($(date -u +%s) - T_INICIO) ))
      if [ "$RESTANTE" -lt 1800 ]; then
        log "--- $ds: sem tempo nesta rodada (o reaper derruba a VPS em 48h) ---"
        FALHAS+=("$ds(sem-tempo)")
        continue
      fi
      log "--- Pipeline: $ds ---"
      rodar_pipeline "$ds" "$RESTANTE"
      rc=$?
      MOTIVO=$(motivo_da_falha "$rc")
      if [ "$rc" -eq 0 ]; then
        RODADOS+=("$ds")
        log "--- $ds: OK ---"
      elif [ "$rc" -eq "$RC_NAO_REPETIR" ]; then
        FALHAS+=("$ds($MOTIVO_PULO)")
      elif vale_outra_passada "$rc" "$passada"; then
        REFAZER+=("$ds")
        log "--- $ds: FALHOU ($MOTIVO) — será refeito na próxima passada ---"
      else
        FALHAS+=("$ds($MOTIVO)")
        log "--- $ds: FALHOU ($MOTIVO) ---"
      fi
      publicar_progresso
    done
    [ "${#REFAZER[@]}" -eq 0 ] && break
    FILA="${REFAZER[*]}"
    log "Passada $((passada + 1)) de $PASSADAS em ${ESPERA_PASSADA_S}s: $FILA"
    sleep "$ESPERA_PASSADA_S"
  done

  # --- 4. Commitar controles de versão ---------------------------------------
  git config user.name "healthbr-maintenance-bot"
  git config user.email "noreply@healthbr-data.org"
  git add data/controle_versao_*.csv
  if ! git diff --cached --quiet; then
    git commit -m "maintenance: update version control ($(date -u +%Y-%m-%d))"
    git pull --rebase origin master && git push origin master \
      && log "Controles de versão commitados e enviados." \
      || { FALHAS+=("git-push"); log "ERRO: push dos controles falhou"; }
  else
    log "Controles de versão sem mudanças."
  fi

  # --- 4b. Limpar checkpoints (só quando a rodada fechou 100%) ---------------
  if [ ${#FALHAS[@]} -eq 0 ]; then
    rclone purge "$R2_REMOTE/maintenance/checkpoints" 2>/dev/null || true
    log "Checkpoints limpos (rodada completa e commitada)."
  else
    log "Rodada com falhas — checkpoints preservados para a próxima retomar."
  fi
fi

# --- 5. Resumo da rodada ------------------------------------------------------

T_TOTAL=$(( $(date -u +%s) - T_INICIO ))
STATUS=$([ ${#FALHAS[@]} -eq 0 ] && echo "success" || echo "partial_failure")

jq -n \
  --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg status "$STATUS" \
  --arg rodados "${RODADOS[*]:-}" \
  --arg falhas "${FALHAS[*]:-}" \
  --argjson dur "$T_TOTAL" \
  '{timestamp: $ts, status: $status, duration_seconds: $dur,
    datasets_run: ($rodados | split(" ") | map(select(. != ""))),
    failures: ($falhas | split(" ") | map(select(. != "")))}' \
  > /root/last-run.json

rclone copyto /root/last-run.json "$R2_REMOTE/maintenance/last-run.json" \
  --s3-no-check-bucket
# Rodada limpa não republica progresso: isso regravaria os checkpoints que o
# passo 4b acabou de apagar, e a rodada seguinte os restauraria por cima do
# repo, desfazendo linhas apagadas à mão para forçar reprocessamento. O log
# final sobe pelo cloud-init.
[ "$STATUS" = "success" ] || publicar_progresso

log "=== Concluído: status=$STATUS, duração=${T_TOTAL}s ==="
[ "$STATUS" = "success" ]
