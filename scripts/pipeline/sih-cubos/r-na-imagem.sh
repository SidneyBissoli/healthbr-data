#!/usr/bin/env bash
# Roda um comando dentro da imagem r-ci (SidneyBissoli/r-ci: R release, arrow,
# dplyr e as dependências do healthbR já instalados), com o repositório montado
# no mesmo caminho do executor. Uso, na raiz do repositório:
#
#   bash scripts/pipeline/sih-cubos/r-na-imagem.sh Rscript <script.R> [args]
#
# Por que existe: r-lib/actions/setup-r e setup-r-dependencies instalam
# pacotes do sistema pelo espelho apt do executor a cada job. Em 2026-10-23 e
# em 2026-12-29 esse espelho respondeu a dezenas de kB/s e os passos passaram
# do limite. Aqui nada vem do apt: só o que a imagem não traz é instalado, do
# GitHub (instalar-do-github.R), numa biblioteca do job que persiste entre as
# chamadas.
# Ela entra por R_LIBS, e não por R_LIBS_USER: a imagem põe a biblioteca dela
# (do root) na frente da do usuário, e a instalação vai para a primeira.
#
# O contêiner roda com o usuário do executor: o que o R grava na pasta do
# repositório continua legível e apagável pelos passos seguintes, e o git de
# dentro reconhece o dono da pasta. As variáveis GITHUB_*, SIH_*, POP_*, PIPE
# e CUBES_BASE do passo atravessam; os segredos de publicação não.
set -euo pipefail

IMG="${R_CI_IMAGE:-ghcr.io/sidneybissoli/r-ci:latest}"
RAIZ="${GITHUB_WORKSPACE:-$(pwd)}"
BASE="${RUNNER_TEMP:-/tmp}/r-na-imagem"
mkdir -p "$BASE/lib" "$BASE/home"

for tentativa in 1 2 3; do
  if docker image inspect "$IMG" >/dev/null 2>&1 || docker pull -q "$IMG"; then break; fi
  [ "$tentativa" = 3 ] && { echo "::error::não baixou a imagem $IMG"; exit 1; }
  sleep 15
done

ambiente=()
for v in $(compgen -e | grep -E '^(GITHUB_|SIH_|POP_|PIPE$|CUBES_BASE$|CI$)'); do
  ambiente+=(-e "$v")
done

exec docker run --rm \
  --user "$(id -u):$(id -g)" \
  -v "$RAIZ:$RAIZ" -w "$(pwd)" \
  -v "$BASE:$BASE" \
  -e HOME="$BASE/home" -e R_LIBS="$BASE/lib" \
  -e PKG_SYSREQS=false \
  "${ambiente[@]}" \
  "$IMG" "$@"
