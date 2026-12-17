#!/usr/bin/env python3
"""Testes de coverage_texts.py, sem rede, sobre as fichas e os CSVs do repositório."""

import copy

import coverage_texts as ct

controles = {k: ct.ler_controle(k) for k in ct.BASES}


def medidas(c):
    return {
        k: ct.medir(v, "cube_year" if k == "sih_cubos" else "ano") for k, v in c.items()
    }


def rodar(m, textos=None):
    textos = dict(textos or {})
    problemas = []
    for arq, padrao, esperado, trocas in ct.regras(m):
        if arq not in textos:
            textos[arq] = (ct.REPO_ROOT / arq).read_text(encoding="utf-8")
        textos[arq], erros = ct.aplicar(textos[arq], padrao, esperado, trocas)
        problemas += erros
    return textos, problemas


# 1. Toda regra acha o seu texto nos arquivos de hoje.
hoje, problemas = rodar(medidas(controles))
assert problemas == [], problemas

# 2. Um ano novo inteiro chega a todos os lugares (o caso que falhou em 2026).
ano = ct.medir(controles["sinasc"])["ate"]
mais = copy.deepcopy(controles)
mais["sinasc"] += [
    {**x, "ano": str(ano + 1)} for x in controles["sinasc"] if int(x["ano"]) == ano
]
mais["sih_cubos"].append({**controles["sih_cubos"][0], "cube_year": str(ano + 1)})
m = medidas(mais)
novo, problemas = rodar(m, hoje)
assert problemas == [], problemas
assert ct.conferir_dados(mais, m) == ct.conferir_dados(controles, medidas(controles))
for arq, texto in novo.items():
    for linha in texto.split("\n"):
        assert f"1994–{ano}" not in linha, (arq, linha)
for arq, vezes in {
    "README.md": 2,
    "README.pt.md": 2,
    f"{ct.CARDS}/sinasc-README.md": 5,
    f"{ct.CARDS}/sih-rd-README.md": 1,
    f"{ct.CARDS}/sih-sp-README.md": 1,
}.items():
    achou = novo[arq].count(f"1994–{ano + 1}")
    assert achou == vezes, (arq, achou)
ficha = novo[f"{ct.CARDS}/sinasc-README.md"]
assert f"27 states × {m['sinasc']['anos']} years" in ficha
assert ct.pt(m["sinasc"]["registros"]) + " registros" in ficha
assert f"| 1992–{ano + 1} " in novo["README.md"]

# 3. As eras da linha dos cubos (1992–1997) não são o período e não mudam.
assert "1992–1997 in ICD-9" in novo["README.md"]

# 4. Rodar de novo não muda nada.
assert rodar(m, novo)[0] == novo

# 5. Frase reescrita é problema, não silêncio.
quebrado = dict(hoje)
quebrado["README.md"] = quebrado["README.md"].replace("| SINASC ", "| Nascidos vivos ")
assert rodar(medidas(controles), quebrado)[1]

# 6. Lacuna e layout novo na fonte são problema.
falta = {**controles, "sinasc": controles["sinasc"][1:]}
assert any("lacunas" in p for p in ct.conferir_dados(falta, medidas(falta)))
layout = copy.deepcopy(controles)
layout["sih_rd"].append(
    {**layout["sih_rd"][0], "ano": "2099", "mes": "01", "n_colunas_parquet": "115"}
)
assert any("sih_rd" in p for p in ct.conferir_dados(layout, medidas(layout)))

# 7. Totais curtos: para baixo, no formato de cada língua, em todos os lugares.
assert ct.curto(1_477_492_841) == "1.47B" and ct.curto(1_477_492_841, True) == "1,47 bi"
assert ct.curto(434_999_999) == "434M" and ct.curto(3_009_999_999, True) == "3,00 bi"
cresceu = medidas(controles)
cresceu["microdata"] = {**cresceu["microdata"], "registros": 7_770_000_000}
textos, problemas = rodar(cresceu, hoje)
assert problemas == [], problemas
assert sum(t.count("7.77B") + t.count("7,77 bi") for t in textos.values()) == 10

print("coverage_texts: 7 grupos de casos ok")
