# =============================================================================
# instalar-do-github.R — instala UM pacote R direto do código-fonte no GitHub
# =============================================================================
#
# USO (dentro da imagem r-ci, pelo r-na-imagem.sh):
#   Rscript scripts/pipeline/sih-cubos/instalar-do-github.R <dono/repo> [pacotes a carregar...]
#
# Baixa o arquivo-fonte do commit atual do ramo padrão e instala com
# R CMD INSTALL, sem dependências: elas são as da imagem. Depois carrega o
# pacote e os demais nomes passados, para o job cair aqui, e não no meio do
# build, se a imagem deixar de trazer algum.
#
# Por que não pak: mesmo para um pacote só, o pak baixa antes o índice de
# pacotes do P3M. Assim o passo depende só do GitHub, de que o job já depende
# para existir.
# =============================================================================

args <- commandArgs(trailingOnly = TRUE)
if (length(args) < 1L || !grepl("^[^/]+/[^/]+$", args[[1]])) {
  stop("Uso: Rscript instalar-do-github.R <dono/repo> [pacotes a carregar...]", call. = FALSE)
}
repo <- args[[1]]
carregar <- unique(c(basename(repo), args[-1]))

tentar <- function(rotulo, f, vezes = 3L, espera = 15) {
  for (i in seq_len(vezes)) {
    r <- tryCatch(f(), error = function(e) e)
    if (!inherits(r, "error")) return(r)
    message(sprintf("%s: tentativa %d de %d falhou: %s", rotulo, i, vezes, conditionMessage(r)))
    if (i < vezes) Sys.sleep(espera)
  }
  stop(sprintf("%s: falhou %d vezes", rotulo, vezes), call. = FALSE)
}

sha <- tentar("git ls-remote", function() {
  out <- system2("git", c("ls-remote", sprintf("https://github.com/%s", repo), "HEAD"), stdout = TRUE)
  s <- sub("\\s.*$", "", out[1])
  if (length(out) < 1L || !grepl("^[0-9a-f]{40}$", s)) stop("sem commit em HEAD")
  s
})

tmp <- tempfile("fonte-")
dir.create(tmp)
tarball <- file.path(tmp, "fonte.tar.gz")
options(timeout = 300)
tentar("download", function() {
  st <- utils::download.file(sprintf("https://github.com/%s/archive/%s.tar.gz", repo, sha), tarball, mode = "wb", quiet = TRUE)
  if (st != 0L || file.size(tarball) < 1000) stop("arquivo vazio")
  invisible(TRUE)
})
utils::untar(tarball, exdir = tmp)
fonte <- list.dirs(tmp, recursive = FALSE)
stopifnot(length(fonte) == 1L, file.exists(file.path(fonte, "DESCRIPTION")))

lib <- .libPaths()[1]
st <- system2(file.path(R.home("bin"), "R"), c("CMD", "INSTALL", "--no-test-load", paste0("--library=", shQuote(lib)), shQuote(fonte)))
if (st != 0L) stop("R CMD INSTALL falhou para ", repo, call. = FALSE)

for (p in carregar) loadNamespace(p)
cat(sprintf("%s %s (github %s@%s) em %s; carregados: %s\n",
            basename(repo), as.character(utils::packageVersion(basename(repo))), repo, substr(sha, 1, 7), lib,
            paste(carregar, collapse = ", ")))
