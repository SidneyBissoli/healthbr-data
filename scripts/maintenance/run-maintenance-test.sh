#!/usr/bin/env bash
# Testa o laço das passadas de run-maintenance.sh com pipelines falsos
# (sem rede, sem R2, sem VPS).  Rodar: bash scripts/maintenance/run-maintenance-test.sh
set -uo pipefail
AQUI="$(cd "$(dirname "$0")" && pwd)"
SO_FUNCOES=1 source "$AQUI/run-maintenance.sh"
LACO="$(sed -n '/^  # --- 3\. Rodar pipelines/,/^  # --- 4\. Commitar/p' "$AQUI/run-maintenance.sh")"
ESPERA_PASSADA_S=0
ERROS=0
publicar_progresso() { :; }
log() { :; }

declare -A SAIDAS   # SAIDAS[dataset]="códigos da 1ª, 2ª, ... passada"
rodar_pipeline() {
  CHAMADAS+="$1 "
  local rcs
  read -r -a rcs <<<"${SAIDAS[$1]}"
  SAIDAS[$1]="${rcs[*]:1}"
  return "${rcs[0]}"
}

# caso <descrição> <datasets> <esperado: rodados|falhas|chamadas>
caso() {
  FALHAS=()
  RODADOS=()
  CHAMADAS=""
  DATASETS="$2"
  T_INICIO=$(date -u +%s)
  eval "$LACO"
  local obtido="${RODADOS[*]:-}|${FALHAS[*]:-}|$CHAMADAS"
  if [ "$obtido" = "$3" ]; then
    echo "  ok   - $1"
  else
    echo "  FAIL - $1: esperado '$3', obtido '$obtido'"
    ERROS=$((ERROS + 1))
  fi
}

SAIDAS=([a]="0" [b]="0")
caso "tudo certo roda uma vez" "a b" "a b||a b "
SAIDAS=([a]="76 0" [b]="0")
caso "incompleto é refeito e fecha" "a b" "b a||a b a "
SAIDAS=([a]="124 76 0")
caso "o que falta na segunda entra na terceira" "a" "a||a a a "
SAIDAS=([a]="124 124 124 124")
caso "tempo esgotado em todas leva o motivo" "a" "|a(tempo-esgotado)|a a a a "
SAIDAS=([a]="75 75 75 75" [b]="1 1")
caso "FTP fora insiste, erro do pipeline só repete uma vez" "a b" \
  "|b(erro-1) a(ftp-indisponivel)|a b a b a a "
MOTIVO_PULO="sem-controle"
SAIDAS=([a]="90")
caso "pulado não se repete" "a" "|a(sem-controle)|a "
LIMITE_TOTAL_S=60
SAIDAS=([a]="0")
caso "sem tempo não começa" "a" "|a(sem-tempo)|"

[ "$ERROS" -eq 0 ]
