# ==============================================================================
# sinasc-ftp-test.R — Testes da listagem do FTP do SINASC (sem rede, sem R2)
# ==============================================================================
#
#   Rscript scripts/pipeline/sinasc-ftp-test.R
#
# Com SINASC_AO_VIVO=1, lê também a listagem real do DATASUS e mostra o que
# falta no controle (não baixa nem grava nada).
#
# ==============================================================================

suppressPackageStartupMessages({ library(glue); library(dplyr) })

# Extrai só as definições necessárias, sem executar o pipeline
alvo <- c("info_arquivo", "parse_lista_ftp", "listar_fonte", "novo_handle_ftp",
          "aplicar_schema_1994_1995", "padronizar_contador", "RENAME_1994_1995",
          "DESCARTAR_1994_1995", "FTP_MODERNA", "FTP_ANTIGA", "UFS", "ANO_INICIO",
          "FTP_CONNECT_TIMEOUT_S", "LISTAGEM_TENTATIVAS", "LISTAGEM_ESPERA_S")
for (e in parse("scripts/pipeline/sinasc-pipeline-r.R", encoding = "UTF-8")) {
  if (is.call(e) && identical(e[[1]], as.name("<-")) && is.name(e[[2]]) &&
      as.character(e[[2]]) %in% alvo) eval(e, envir = globalenv())
}
stopifnot(all(vapply(alvo, exists, NA)))

n_fail <- 0
check <- function(desc, cond) {
  if (!isTRUE(cond)) n_fail <<- n_fail + 1
  cat(if (isTRUE(cond)) "  ok   -" else "  FAIL -", desc, "\n")
}
sem_espera <- function(s) invisible(NULL)

MODERNA <- paste(
  "01-27-20  11:31AM               247527 DNAC1996.DBC",
  "12-14-26  11:52AM               684222 DNAC2025.dbc",
  "12-14-26  11:53AM             23492874 DNSP2025.dbc",
  "12-15-26  11:53AM             99999999 DNBR2025.dbc",
  "12-15-26  11:53AM                29579 DNEX2025.dbc",
  "02-28-25  01:42PM       <DIR>          Auxiliar", sep = "\r\n")
ANTIGA <- paste(
  "08-24-11  11:48AM               277876 DNRAC1994.dbc",
  "08-24-11  11:48AM               277000 DNRAC94.DBC",
  "08-24-11  11:48AM               555555 DNAC2014.dbc", sep = "\r\n")
fonte <- function(url) if (url == FTP_ANTIGA) ANTIGA else MODERNA

g <- listar_fonte(ler = fonte, esperar = sem_espera)
check("o último ano vem da listagem, sem teto fixo", max(g$ano) == 2025)
check("só UFs: DNBR e DNEX ficam de fora", identical(sort(unique(g$uf)), c("AC", "SP")))
check("1994 vem da pasta 1994_1995, e ano moderno nessa pasta é ignorado",
      identical(g$arquivo, c("DNRAC1994.dbc", "DNAC1996.dbc", "DNAC2025.dbc", "DNSP2025.dbc")))
check("a era moderna é baixada da pasta viva",
      info_arquivo("AC", 2025)$url == paste0(FTP_MODERNA, "DNAC2025.dbc") &&
        grepl("/1996_/Dados/DNRES/$", FTP_MODERNA))

chamadas <- 0
instavel <- function(url) {
  chamadas <<- chamadas + 1
  if (chamadas <= 3) stop("Timeout was reached")
  fonte(url)
}
check("falha passageira é repetida", nrow(listar_fonte(instavel, sem_espera)) == 4)
check("FTP mudo devolve NULL", is.null(listar_fonte(function(u) stop("timeout"), sem_espera)))
check("listagem vazia é falha, não ausência de dados",
      is.null(listar_fonte(function(u) "", sem_espera)))

if (Sys.getenv("SINASC_AO_VIVO") == "1") {
  real  <- listar_fonte()
  ctrl  <- read.csv("data/controle_versao_sinasc.csv")
  falta <- real[!real$arquivo %in% ctrl$arquivo, ]
  cat("\nAo vivo:", nrow(real), "publicados,", nrow(falta), "fora do controle\n")
  print(table(falta$ano))
}

# O DATASUS tirou o número da declaração: ele não pode voltar por outra pasta
antigo <- data.frame(CODIGO = "123", contador = "1", SEXO = "1", PESO = "3000")
novo   <- padronizar_contador(aplicar_schema_1994_1995(antigo))
check("1994-1995 saem sem o número da declaração",
      !any(c("CODIGO", "NUMERODN") %in% names(novo)) && "CONTADOR" %in% names(novo))

cat("\n", if (n_fail == 0) "Tudo certo.\n" else paste(n_fail, "falha(s)\n"), sep = "")
quit(save = "no", status = if (n_fail == 0) 0L else 1L)
