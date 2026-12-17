"""
Testes da checagem do COVID por ETag (sem rede, sem R2).

Até 2026-12-16 ela contava registros numa API desligada e dizia "27
desatualizadas" para sempre.

Rodar:  python scripts/sync/sync_check_covid_test.py
"""

import os
import re
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import sync_check  # noqa: E402

VELHO = "0656f017-a858-4d09-9c29-8eb772735eb9"
NOVO = "11111111-2222-3333-4444-555555555555"


def manifesto():
    return {"partitions": {
        uf: {
            "source_url": f"https://x/uf%3D{uf}/part-00000-{VELHO}.c000.csv",
            "source_etag": "|".join(f'"{uf}{i}"' for i in range(5)),
            "source_size_bytes": 50,
            "total_records": 1,
            "total_size_bytes": 1,
            "output_files": [],
        }
        for uf in sync_check.UFS
    }}


def fonte(no_ar, troca=None):
    """http_head de uma fonte que só serve a publicação `no_ar`."""
    def head(url):
        uf, parte, pub = re.search(r"uf%3D(..)/part-0000(\d)-(.{36})", url).groups()
        if troca and (uf, int(parte)) in troca:
            return troca[(uf, int(parte))]
        if pub != no_ar:
            return {"exists": False}
        marca = "" if pub == VELHO else "n"
        return {"exists": True, "size_bytes": 10, "etag": f'"{marca}{uf}{parte}"',
                "last_modified": ""}
    return head


def checar(no_ar=VELHO, portal=VELHO, troca=None, man=None):
    with mock.patch.object(sync_check, "load_manifest", return_value=man or manifesto()), \
         mock.patch.object(sync_check, "covid_portal_hash", return_value=portal), \
         mock.patch.object(sync_check, "http_head", side_effect=fonte(no_ar, troca)):
        return sync_check.check_sipni_covid(None)


class Covid(unittest.TestCase):
    def test_fonte_igual_fica_em_dia_com_ou_sem_portal(self):
        for portal in (VELHO, None):
            r = checar(portal=portal)
            self.assertEqual((r["status"], r["summary"]["in_sync"]), ("in_sync", 27))

    def test_publicacao_nova_e_atraso_com_ou_sem_portal(self):
        for portal in (NOVO, None):
            r = checar(no_ar=NOVO, portal=portal)
            self.assertEqual((r["status"], r["summary"]["outdated"]), ("outdated", 27))

    def test_uma_parte_trocada_atrasa_so_a_uf(self):
        r = checar(troca={("SP", 3): {"exists": True, "size_bytes": 10, "etag": '"z"'}})
        atrasadas = [d["partition"] for d in r["details"] if d["status"] == "outdated"]
        self.assertEqual(atrasadas, ["SP"])

    def test_falha_de_rede_ou_parte_ausente_nao_vira_atraso(self):
        for resposta in ({"exists": False, "error": "network error"}, {"exists": False}):
            r = checar(troca={("SP", 3): resposta})
            self.assertEqual(r["summary"], {"total_checked": 27, "in_sync": 26, "check_failed": 1})

    def test_arquivos_fora_do_ar_com_o_portal_na_mesma_publicacao(self):
        self.assertEqual(checar(no_ar=NOVO, portal=VELHO)["status"], "check_failed")

    def test_uf_fora_do_manifesto_falta(self):
        man = manifesto()
        del man["partitions"]["AC"]
        self.assertEqual(checar(man=man, portal=None)["summary"]["missing"], 1)

    def test_portal_igual_ao_do_pipeline(self):
        raiz = Path(__file__).resolve().parents[1]
        codigo = (raiz / "pipeline/sipni-covid-pipeline.py").read_text(encoding="utf-8")
        bloco = re.search(r"PORTAL_RECURSOS = \{(.*?)\n\}", codigo, re.S).group(1)
        self.assertEqual(
            set(re.findall(r"[0-9a-f-]{36}", bloco)),
            set(sync_check.COVID_PORTAL_RESOURCES),
        )


if __name__ == "__main__":
    unittest.main()
