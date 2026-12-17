#!/usr/bin/env python3
"""
coverage_texts.py — Período e totais das fichas e do README, tirados dos CSVs
de controle (data/controle_versao_*.csv) em vez de digitados.

  python scripts/maintenance/coverage_texts.py            # atualiza os textos
  python scripts/maintenance/coverage_texts.py --check    # só confere as regras
  python scripts/maintenance/coverage_texts.py --strict   # reprova texto atrasado

Por que existe: o SINASC de 2023–2025 entrou no espelho em 16/12/2026 e seis
textos públicos continuaram dizendo 1994–2022. Cada um era escrito à mão.

Cada regra aponta linhas de um arquivo e o número de linhas que tem de achar.
Achar outro número é PROBLEMA (exit 1 em --check e --strict): alguém reescreveu
a frase, e ela deixaria de ser atualizada em silêncio. Também é problema o
arquivo mais novo da fonte ter um número de colunas que a ficha não descreve.

Quem roda: coverage-texts.yml, depois do sync-check e do rebuild dos cubos; ele
publica as fichas mudadas e commita. Quem cobra: production-health.yml, todo dia,
com --strict. O painel (hf-space) e a página-índice (workers/data-index)
não passam por aqui: calculam o período na hora.
"""

import argparse
import csv
import re
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CARDS = "guides/dataset-cards"
UFS = 27

# Colunas do layout em vigor, como a ficha o descreve. Mudou na fonte: descrever
# o layout novo na ficha e trocar o número aqui.
BASES = ("sinasc", "sih_rd", "sih_sp", "sih_cubos", "microdata", "sipni_agregados_doses")

COLUNAS_ATUAIS = {"sinasc": 61, "sih_rd": 114, "sih_sp": 37}


def ler_controle(nome, raiz=REPO_ROOT):
    with open(raiz / "data" / f"controle_versao_{nome}.csv", encoding="utf-8") as f:
        return list(csv.DictReader(f))


def medir(linhas, coluna_ano="ano"):
    """Cobertura de um dataset: primeiro e último ano, anos, arquivos, registros."""
    if coluna_ano == "ano":
        linhas = [x for x in linhas if int(x["n_registros"] or 0) > 0]
    anos = {int(x[coluna_ano]) for x in linhas}
    if not anos:
        raise ValueError("CSV de controle sem nenhum registro")
    return {
        "de": min(anos),
        "ate": max(anos),
        "anos": len(anos),
        "arquivos": len(linhas),
        "registros": sum(int(x.get("n_registros") or 0) for x in linhas),
    }


def en(n):
    return f"{n:,}"


def pt(n):
    return en(n).replace(",", ".")


def curto(n, pt_br=False):
    """1.47B / 1,47 bi / 434M, sempre para baixo: o texto diz "mais de"."""
    if n < 10**9:
        return f"{n // 10**6}M"
    centesimos = n // 10**7
    inteiro, resto = divmod(centesimos, 100)
    return f"{inteiro},{resto:02d} bi" if pt_br else f"{inteiro}.{resto:02d}B"


# Um total curto no texto: 92M, 3,199M, 1.47B, 1,47 bi
TOTAL = r"\b\d[\d.,]*(M| bi|B)\b"


def regras_de_totais(m):
    """Totais arredondados, nas fichas próprias, nos READMEs e nas tabelas cruzadas."""
    saida = []

    def total(arq, linha, vezes, chave, pt_br=False, arquivos=None):
        trocas = [(TOTAL, curto(m[chave]["registros"], pt_br))]
        if arquivos:
            n = m[chave]["arquivos"]
            trocas.append((rf"\([\d.,]+ (?={arquivos})", f"({pt(n) if pt_br else en(n)} "))
        saida.append((arq, linha, vezes, trocas))

    for chave, ficha, ext in (
        ("microdata", "sipni-microdados", None),
        ("sipni_agregados_doses", "sipni-agregados-doses", r"\.dbf"),
        ("sih_rd", "sih-rd", r"\.dbc"),
        ("sih_sp", "sih-sp", r"\.dbc"),
    ):
        arq = f"{CARDS}/{ficha}-README.md"
        total(arq, r"^\| \*\*Volume\*\* \| .*records", 1, chave, False, ext)
        total(arq, r"^\| \*\*Volume\*\* \| .*registros", 1, chave, True, ext and "arquivos")

    for leia, pt_br in (("README.md", False), ("README.pt.md", True)):
        total(leia, r"\| `sipni/microdados/` \||^- ✅ .*\(SI-PNI\), 2020–", 2, "microdata", pt_br)
        total(leia, r"\| `sipni/agregados/doses/` \||^- ✅ .*dos(es|es aplicadas) \(SI-PNI\), 1994–", 2,
              "sipni_agregados_doses", pt_br)
        total(leia, r"\| `sih/rd/` \||^- ✅ .*\(SIH, AIH reduzida\)", 2, "sih_rd", pt_br)
        total(leia, r"\| `sih/sp/` \|", 1, "sih_sp", pt_br)

    for ficha in ("sinasc", "sih-rd", "sih-sp"):
        arq = f"{CARDS}/{ficha}-README.md"
        total(arq, r"^\| SI-PNI Microdados ", 1, "microdata")
        total(arq, r"^\| SI-PNI Agregados — Doses ", 1, "sipni_agregados_doses")
    total(f"{CARDS}/sih-rd-README.md", r"^\| SIH SP ", 1, "sih_sp")
    total(f"{CARDS}/sih-sp-README.md", r"^\| SIH RD ", 1, "sih_rd")
    dic = "guides/dataset-card-sipni-dicionarios.md"
    total(dic, r"^\| SI-PNI Routine Vaccination ", 1, "microdata")
    total(dic, r"^\| SI-PNI Aggregated Doses ", 1, "sipni_agregados_doses")
    return saida


def regras(m):
    """(arquivo, regex da linha, nº de linhas esperado, [(regex, texto novo)])."""

    def periodo(d):
        return (rf"\b{d['de']}–\d{{4}}", f"{d['de']}–{d['ate']}")

    def anos_de(d):
        return (r"\b\d+ (?=(years|anos)\b)", f"{d['anos']} ")

    saida = []
    for chave, ficha in {
        "sinasc": "sinasc",
        "sih_rd": "sih-rd",
        "sih_sp": "sih-sp",
        "sih_cubos": "sih-cubos",
    }.items():
        arq = f"{CARDS}/{ficha}-README.md"
        p = periodo(m[chave])
        saida += [
            (arq, r"^pretty_name: ", 1, [p]),
            (arq, r"^# S\w+ .*\(Brazil, ", 1, [p]),
            (arq, r"^\*\*.+\(Brasil, .+\)\*\*$", 1, [p]),
            (arq, r"^\| \*\*Temporal coverage\*\*", 1, [p]),
        ]
        if chave != "sih_cubos":
            saida.append((arq, r"^\| \*\*Cobertura temporal\*\*", 1, [p]))
        if chave in ("sinasc", "sih_rd"):
            saida.append((arq, r"covering \d+ years|cobrindo \d+ anos", 2, [anos_de(m[chave])]))

    s = m["sinasc"]
    arq = f"{CARDS}/sinasc-README.md"
    saida += [
        (arq, r"^\| \*\*Volume\*\* \| [\d,]+ records", 1, [
            (r"[\d,]+ records \([\d,]+ ", f"{en(s['registros'])} records ({en(s['arquivos'])} "),
            (r"× \d+ years", f"× {s['anos']} years"),
        ]),
        (arq, r"^\| \*\*Volume\*\* \| [\d.]+ registros", 1, [
            (r"[\d.]+ registros \([\d.]+ ", f"{pt(s['registros'])} registros ({pt(s['arquivos'])} "),
            (r"× \d+ anos", f"× {s['anos']} anos"),
        ]),
        (arq, r"^\*\*Original source:\*\* ", 1, [
            (r"[\d,]+ \.dbc files", f"{en(s['arquivos'])} .dbc files"),
        ]),
        # 1994–1995 têm pasta própria: 2 anos, 54 arquivos
        (arq, r"^directories: `1996_/Dados/DNRES/`", 1, [
            (r"\(1996–\d{4}, [\d,]+ files\)", f"(1996–{s['ate']}, {en(s['arquivos'] - 2 * UFS)} files)"),
        ]),
    ]

    milhoes = (r"\b\d+M\b", f"{s['registros'] // 10**6}M")
    c = m["sih_cubos"]
    for leia in ("README.md", "README.pt.md"):
        saida += [
            (leia, r"^(\| SINASC |- ✅ .*\(SINASC\))", 2, [periodo(s), milhoes]),
            (leia, r"\| `sih/cubos/` \|", 1, [
                (r"(?<=\| )\d+ (?=(years|anos),)", f"{c['anos']} "),
                # só a célula do período; a mesma linha cita eras em outros pontos
                (rf"(?<=\| ){c['de']}–\d{{4}}", f"{c['de']}–{c['ate']}"),
            ]),
        ]
    for ficha in ("sih-rd", "sih-sp"):
        saida.append((f"{CARDS}/{ficha}-README.md", r"^\| SINASC ", 1, [periodo(s), milhoes]))
    return saida + regras_de_totais(m)


def aplicar(texto, padrao, esperado, trocas):
    """Texto novo e a lista de problemas da regra."""
    linhas = texto.split("\n")
    alvo = [i for i, linha in enumerate(linhas) if re.search(padrao, linha)]
    problemas = []
    if len(alvo) != esperado:
        problemas.append(f"/{padrao}/ achou {len(alvo)} linha(s), esperava {esperado}")
    for busca, novo in trocas:
        for i in alvo:
            linhas[i], n = re.subn(busca, lambda _m, novo=novo: novo, linhas[i])
            if n == 0:
                problemas.append(f"linha {i + 1}: nada casa com /{busca}/")
    return "\n".join(linhas), problemas


def conferir_dados(controles, m):
    """O que a ficha afirma e nenhuma regra de texto consegue manter sozinha."""
    problemas = []
    s = m["sinasc"]
    if s["arquivos"] != UFS * s["anos"] or s["anos"] != s["ate"] - s["de"] + 1:
        problemas.append("SINASC: a ficha diz 27 UFs em todos os anos, sem lacunas, e o CSV não confirma")
    for chave, colunas in COLUNAS_ATUAIS.items():
        def quando(x):
            return (int(x["ano"]), int(x.get("mes") or 0))

        ultimo = max(quando(x) for x in controles[chave])
        vistas = {int(x["n_colunas_parquet"]) for x in controles[chave] if quando(x) == ultimo}
        if vistas != {colunas}:
            problemas.append(
                f"{chave}: {ultimo} tem {sorted(vistas)} colunas; a ficha descreve {colunas}. "
                "Descrever o layout novo na ficha e atualizar COLUNAS_ATUAIS"
            )
    return problemas


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    modo = ap.add_mutually_exclusive_group()
    modo.add_argument("--check", action="store_true", help="não grava; reprova só regra quebrada")
    modo.add_argument("--strict", action="store_true", help="não grava; reprova também texto atrasado")
    a = ap.parse_args()

    controles = {k: ler_controle(k) for k in BASES}
    m = {k: medir(v, "cube_year" if k == "sih_cubos" else "ano") for k, v in controles.items()}
    for k, v in m.items():
        print(f"{k}: {v['de']}–{v['ate']}, {v['anos']} anos, {pt(v['registros'])} registros")

    problemas = conferir_dados(controles, m)
    antes, depois = {}, {}
    for arq, padrao, esperado, trocas in regras(m):
        if arq not in antes:
            # newline="" preserva o fim de linha do checkout (CRLF no Windows)
            with open(REPO_ROOT / arq, encoding="utf-8", newline="") as f:
                antes[arq] = depois[arq] = f.read()
        crlf = "\r\n" in depois[arq]
        novo, erros = aplicar(depois[arq].replace("\r\n", "\n"), padrao, esperado, trocas)
        depois[arq] = novo.replace("\n", "\r\n") if crlf else novo
        problemas += [f"{arq}: {e}" for e in erros]

    atrasados = [arq for arq in antes if antes[arq] != depois[arq]]
    for arq in atrasados:
        print(f"{'atrasado' if a.check or a.strict else 'atualizado'}: {arq}")
        if not (a.check or a.strict):
            with open(REPO_ROOT / arq, "w", encoding="utf-8", newline="") as f:
                f.write(depois[arq])
    for p in problemas:
        print(f"PROBLEMA: {p}", file=sys.stderr)
    if not atrasados:
        print("textos em dia")
    # Gravando, o problema só avisa: o que deu para atualizar segue.
    if (a.check or a.strict) and (problemas or (a.strict and atrasados)):
        sys.exit(1)


if __name__ == "__main__":
    main()
