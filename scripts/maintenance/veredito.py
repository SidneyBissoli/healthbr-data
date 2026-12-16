#!/usr/bin/env python3
# ==============================================================================
# veredito.py — A produção cumpriu o que promete? (roda todo dia, ver
# .github/workflows/production-health.yml)
# ==============================================================================
#
# A manutenção roda numa VPS que se apaga ao terminar, então a falha dela não
# deixava nenhum run vermelho no GitHub: em 16/12/2026 o sih-sp morreu no teto
# de 14 h e o único rastro era uma linha em maintenance/last-run.json. Este
# script transforma esse estado em veredito, e o workflow fica vermelho.
#
# Reprova (exit 1) o que é NOSSO:
#   - a última rodada falhou por tempo, erro ou arquivo deixado para trás;
#   - a rodada morreu ("started" há mais de 50 h);
#   - o sync-check semanal parou de rodar;
#   - um dataset passou DIAS_LIMITE sem medição, ou tem partição atrás da fonte
#     há mais de DIAS_LIMITE.
#
# FTP do DATASUS fora do ar numa rodada é só aviso: a fonte é instável e a
# rodada seguinte retoma. Quando a instabilidade dura a ponto de o PRODUTO
# ficar para trás, as duas últimas regras reprovam do mesmo jeito.
#
# Uso: python3 scripts/maintenance/veredito.py [--base URL]
# ==============================================================================

import argparse
import json
import sys
import time
import urllib.request
from datetime import UTC, datetime

BASE = "https://data.sidneybissoli.com"
DIAS_LIMITE = 10  # um ciclo semanal perdido mais a rodada de até 2 dias
HORAS_RODADA = 50  # o reaper derruba a VPS com 48 h

AUTOMATED = ["sinasc", "sih-rd", "sih-sp", "sipni-microdados", "sipni-covid"]
# O sync-check compara o COVID com uma contagem de 10/03/2026, porque a API de
# origem deixou de responder: ele diz "atrás" para sempre, e isso não mede nada.
# Quem detecta mudança ali é o próprio pipeline, pelo ETag.
SEM_MEDIDA_DE_ATRASO = {"sipni-covid"}


def instante(texto):
    d = datetime.fromisoformat(texto)
    return d if d.tzinfo else d.replace(tzinfo=UTC)


def horas_desde(texto, agora):
    return (agora - instante(texto)).total_seconds() / 3600


def julgar_rodada(rodada, agora):
    """(problemas, avisos) da última rodada de manutenção."""
    problemas, avisos = [], []
    if rodada.get("status") == "started":
        idade = horas_desde(rodada["timestamp"], agora)
        if idade > HORAS_RODADA:
            problemas.append(
                f"a manutenção começou há {idade:.0f} h e nunca terminou (VPS morta)"
            )
        else:
            avisos.append(f"manutenção em andamento há {idade:.0f} h")
        # Enquanto a nova roda, vale o resultado da anterior: começar outra
        # rodada não conserta a falha, só terminar bem conserta.
        rodada = rodada.get("previous") or {}
    for falha in rodada.get("failures") or []:
        texto = (
            f"a manutenção de {rodada.get('timestamp', '?')} deixou {falha} para trás"
        )
        (avisos if "(ftp-indisponivel)" in falha else problemas).append(texto)
    return problemas, avisos


def ano_minimo_sinasc(agora):
    """Último ano definitivo que o DATASUS já deveria ter publicado.

    De 2019 a 2025 o ano N saiu entre dezembro de N+1 e abril de N+2; a partir
    de julho de N+2, não achar o ano N é sinal de que estamos na pasta errada.
    """
    return agora.year - (2 if agora.month >= 7 else 3)


def julgar_dados(status, agora):
    """(problemas, avisos) de cada dataset automatizado frente à fonte."""
    problemas, avisos = [], []
    idade_check = horas_desde(status["generated_at"], agora)
    if idade_check > 24 * 9:
        problemas.append(
            f"o sync-check semanal não roda há {idade_check / 24:.0f} dias"
        )
    for nome in AUTOMATED:
        ds = (status.get("datasets") or {}).get(nome)
        if ds is None:
            problemas.append(f"{nome} sumiu do sync-status.json")
            continue
        if ds.get("status") == "check_failed":
            avisos.append(
                f"{nome} não foi medido no último sync-check ({ds.get('error')})"
            )
        medido = ds.get("last_measured_at")
        if medido is None:
            problemas.append(f"{nome} não tem registro de medição")
        elif horas_desde(medido, agora) > 24 * DIAS_LIMITE:
            problemas.append(f"{nome} não é medido desde {medido}")
        if nome in SEM_MEDIDA_DE_ATRASO:
            continue
        # A pasta que líamos parou em 2022 e o sync-check seguiu dizendo "em
        # dia" até 16/12/2026: estar igual à fonte não basta se a fonte parou.
        ano = ds.get("last_source_year")
        if nome == "sinasc" and ano is not None and ano < ano_minimo_sinasc(agora):
            problemas.append(
                f"o último ano do sinasc na fonte é {ano}; já deveria haver "
                f"{ano_minimo_sinasc(agora)} (o DATASUS pode ter mudado de pasta)"
            )
        velhas = {
            p: d
            for p, d in (ds.get("behind_since") or {}).items()
            if horas_desde(d, agora) > 24 * DIAS_LIMITE
        }
        if velhas:
            exemplos = ", ".join(sorted(velhas)[:5])
            problemas.append(
                f"{nome} tem {len(velhas)} partição(ões) atrás da fonte há mais de "
                f"{DIAS_LIMITE} dias (desde {min(velhas.values())}): {exemplos}"
            )
    return problemas, avisos


def ler(base, caminho):
    url = f"{base}/{caminho}?v={int(time.time())}"
    req = urllib.request.Request(url, headers={"User-Agent": "healthbr-data-health"})
    for tentativa in range(1, 4):
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                return json.load(r)
        except OSError:
            if tentativa == 3:
                raise
            time.sleep(10)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", default=BASE)
    args = ap.parse_args()

    agora = datetime.now(UTC)
    p1, a1 = julgar_rodada(ler(args.base, "maintenance/last-run.json"), agora)
    p2, a2 = julgar_dados(ler(args.base, "sync-status.json"), agora)
    for a in a1 + a2:
        print(f"::notice::{a}")
    for p in p1 + p2:
        print(f"::error::{p}")
    print(f"{len(p1 + p2)} problema(s), {len(a1 + a2)} aviso(s)")
    sys.exit(1 if p1 + p2 else 0)


if __name__ == "__main__":
    main()
