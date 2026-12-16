#!/usr/bin/env bash
# Smoke do consumidor de referência (sih-br-mcp) sobre uma pasta de cubos.
#
# A chamada mora SÓ aqui: rebuild-sih-cubes.yml, build-sih-population.yml e
# production-health.yml usam este script. Em 05/12/2026 o consumidor trocou
# `--baseline` por `--lock`, e a quebra só apareceu onze dias depois, porque o
# gate só rodava quando havia cubo a publicar. O production-health.yml agora
# roda ESTA chamada todo dia.
#
# Uso: consumer-smoke.sh <checkout do sih-br-mcp, com npm ci feito> <pasta dos cubos>
set -euo pipefail
CUBOS="$(cd "$2" && pwd)"
cd "$1"
node scripts/smoke-stdio.mjs --fixtures "$CUBOS" --lock surface.lock.json
