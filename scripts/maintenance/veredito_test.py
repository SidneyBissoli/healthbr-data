"""
Testes do veredito diário (só biblioteca padrão, sem rede).

Rodar:  python scripts/maintenance/veredito_test.py
"""

import os
import sys
import unittest
from datetime import UTC, datetime

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import veredito

AGORA = datetime(2026, 12, 16, 12, tzinfo=UTC)
OK = {"status": "success", "timestamp": "2026-12-16T06:04:01Z", "failures": []}


def estado(**troca):
    ds = {
        n: {
            "status": "in_sync",
            "last_measured_at": "2026-12-16T06:00:00Z",
            "behind_since": {},
        }
        for n in veredito.AUTOMATED
    }
    for nome, campos in troca.items():
        ds[nome.replace("_", "-")].update(campos)
    return {"generated_at": "2026-12-16T06:04:19.148342+00:00", "datasets": ds}


class Rodada(unittest.TestCase):
    def test_rodada_boa_passa(self):
        self.assertEqual(veredito.julgar_rodada(OK, AGORA), ([], []))

    def test_o_caso_de_2026_12_16_reprova(self):
        p, _ = veredito.julgar_rodada(
            {
                "status": "partial_failure",
                "timestamp": "2026-12-16T06:04:01Z",
                "failures": ["sih-sp"],
            },
            AGORA,
        )
        self.assertEqual(len(p), 1)
        self.assertIn("sih-sp", p[0])

    def test_tempo_esgotado_e_incompleto_reprovam_mas_ftp_fora_so_avisa(self):
        falhas = [
            "sih-rd(incompleto)",
            "sih-sp(tempo-esgotado)",
            "sinasc(ftp-indisponivel)",
        ]
        p, a = veredito.julgar_rodada(
            {"status": "partial_failure", "failures": falhas}, AGORA
        )
        self.assertEqual((len(p), len(a)), (2, 1))

    def test_rodada_nova_em_andamento_nao_apaga_a_falha_anterior(self):
        p, _ = veredito.julgar_rodada(
            {
                "status": "started",
                "timestamp": "2026-12-16T10:00:00Z",
                "previous": {"failures": ["sih-sp(tempo-esgotado)"]},
            },
            AGORA,
        )
        self.assertEqual(len(p), 1)

    def test_rodada_morta_reprova(self):
        p, _ = veredito.julgar_rodada(
            {"status": "started", "timestamp": "2026-12-13T10:00:00Z", "previous": OK},
            AGORA,
        )
        self.assertIn("nunca terminou", p[0])


class Dados(unittest.TestCase):
    def test_tudo_em_dia_passa(self):
        self.assertEqual(veredito.julgar_dados(estado(), AGORA), ([], []))

    def test_atraso_recente_passa_e_atraso_velho_reprova(self):
        recente = estado(
            sih_sp={"behind_since": {"2026-10-SP": "2026-12-14T17:00:00Z"}}
        )
        velho = estado(sih_sp={"behind_since": {"2026-10-SP": "2026-12-01T17:00:00Z"}})
        self.assertEqual(veredito.julgar_dados(recente, AGORA)[0], [])
        self.assertIn("2026-10-SP", veredito.julgar_dados(velho, AGORA)[0][0])

    def test_fonte_muda_avisa_e_so_reprova_depois_do_limite(self):
        mudo = {"status": "check_failed", "error": "FTP failed: timed out"}
        ontem = estado(sih_rd={**mudo, "last_measured_at": "2026-12-14T17:00:00Z"})
        antigo = estado(sih_rd={**mudo, "last_measured_at": "2026-12-01T17:00:00Z"})
        p, a = veredito.julgar_dados(ontem, AGORA)
        self.assertEqual((p, len(a)), ([], 1))
        self.assertEqual(len(veredito.julgar_dados(antigo, AGORA)[0]), 1)

    def test_fonte_do_sinasc_parada_no_tempo_reprova(self):
        parada = estado(sinasc={"last_source_year": 2022})
        viva = estado(sinasc={"last_source_year": 2025})
        self.assertIn("2022", veredito.julgar_dados(parada, AGORA)[0][0])
        self.assertEqual(veredito.julgar_dados(viva, AGORA)[0], [])
        # Antes de julho o atraso normal do DATASUS ainda é aceito
        marco = datetime(2027, 3, 1, tzinfo=UTC)
        self.assertEqual(veredito.ano_minimo_sinasc(marco), 2024)

    def test_sync_check_parado_reprova(self):
        s = estado()
        s["generated_at"] = "2026-12-05T06:00:00Z"
        self.assertTrue(
            any("sync-check" in x for x in veredito.julgar_dados(s, AGORA)[0])
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)
