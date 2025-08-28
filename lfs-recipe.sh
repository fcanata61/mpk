#!/bin/sh
# lfs-recipe.sh — Motor POSIX shell para receitas ao estilo Linux From Scratch (LFS)
#
# Objetivo:
#  - Baixar, extrair, aplicar patches, compilar, instalar em DESTDIR com fakeroot,
#    empacotar, instalar binário, registrar/gerar logs, desinstalar (undo), hooks
#    pós-remove, colorido, spinner, strip opcional, limpeza de diretórios.
#  - Totalmente configurável via variáveis, sem arrays (100% /bin/sh POSIX).
#  - Suporta toolchain/chroot: execução opcional em chroot ou usando toolchain customizada.
#
# Uso rápido:
#  1) Crie uma receita (ex.: recipes/coreutils-9.5.recipe). Veja o modelo ao final.
#  2) Execute:
#     sh lfs-recipe.sh build      recipes/coreutils-9.5.recipe
#     sh lfs-recipe.sh stage      recipes/coreutils-9.5.recipe   # "make install" em DESTDIR
#     sh lfs-recipe.sh package    recipes/coreutils-9.5.recipe   # gera tar.zst/tar.xz
#     sh lfs-recipe.sh install    recipes/coreutils-9.5.recipe   # instala pacote binário
#     sh lfs-recipe.sh uninstall  recipes/coreutils-9.5.recipe   # remove e roda hook pós-remove
#     sh lfs-recipe.sh purge      recipes/coreutils-9.5.recipe   # remove pacote, logs e cache
#     sh lfs-recipe.sh clean      recipes/coreutils-9.5.recipe   # limpa diretórios de trabalho
#  3) Opções globais (antes do comando):
#       STRIP=1|0 CLEAN_WORK=1|0 COLOR=auto|always|never SPINNER=1|0 FAKEROOT=fakeroot
#       CHROOT_DIR=/mnt/lfs TOOLCHAIN_PREFIX=/tools PKG_DB=/var/lib/lfs-recipe LOG_DIR=/var/log/lfs-recipe
#       DL_DIR=~/lfs-sources BUILD_DIR=~/lfs-build DESTDIR=~/lfs-dest PKG_OUT=~/lfs-pkgs
#       PKG_COMP=xz|zst CC=... CFLAGS=... MAKEFLAGS=... PATH=... etc.
#     Ex.: COLOR=always STRIP=1 sh lfs-recipe.sh build recipes/zlib-1.3.recipe
#
# Requisitos:
#   - sh, sed, awk, tar, gzip/xz/zstd, make, patch, find, sort, uniq, coreutils gerais
#   - (opcional) curl ou wget; (opcional) sha256sum; (opcional) fakeroot; (opcional) strip
#
# Licença: MIT — use com responsabilidade.

set -eu
umask 022

# ============================
# Configuração padrão (editável)
# ============================
: "${DL_DIR:=${HOME}/lfs-sources}"
: "${BUILD_DIR:=${HOME}/lfs-build}"
: "${DESTDIR:=${HOME}/lfs-dest}"
: "${PKG_OUT:=${HOME}/lfs-pkgs}"
: "${LOG_DIR:=/var/log/lfs-recipe}"
: "${PKG_DB:=/var/lib/lfs-recipe}"
: "${FAKEROOT:=fakeroot}"
: "${PKG_COMP:=xz}"          # xz|zst
: "${STRIP:=0}"              # 1 para strip em binários
: "${COLOR:=auto}"           # auto|always|never
: "${SPINNER:=1}"            # 1 mostra spinner
: "${CHROOT_DIR:=}"          # vazio = sem chroot
: "${TOOLCHAIN_PREFIX:=}"    # ex.: /tools ou /cross
: "${MAKE:=make}"
: "${MAKEFLAGS:=-j$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)}"

# ============================
# Cores e UI
# ============================
supports_color() {
  [ "$COLOR" = "always" ] && return 0
  [ "$COLOR" = "never" ] && return 1
  [ -t 1 ] || return 1
  command -v tput >/dev/null 2>&1 || return 1
  [ $(tput colors 2>/dev/null || echo 0) -ge 8 ]
}
if supports_color; then
  C0="\033[0m"; C1="\033[1;32m"; C2="\033[1;31m"; C3="\033[1;34m"; C4="\033[1;33m"; C5="\033[1;36m"
else
  C0=""; C1=""; C2=""; C3=""; C4=""; C5=""
fi

say() { printf "%s\n" "$*"; }
info() { printf "%s==> %s%s\n" "$C1" "$*" "$C0"; }
step() { printf "%s  • %s%s\n" "$C3" "$*" "$C0"; }
warn() { printf "%s[!] %s%s\n" "$C4" "$*" "$C0"; }
err()  { printf "%s[✗] %s%s\n" "$C2" "$*" "$C0" >&2; }

# Spinner simples (sem background)
sp_start() {
  [ "$SPINNER" = 1 ] || return 0
  SPIN_CHARS='|/-\\'
  SPIN_PID=0
  (
    i=0
    while :; do
      i=$(( (i + 1) % 4 ))
      printf "\r%s" "$(printf "%s" "$SPIN_CHARS" | cut -c $((i+1)) )" 1>&2
      sleep 0.1
    done
  ) &
  SPIN_PID=$!
}
sp_stop() {
  [ "$SPINNER" = 1 ] || return 0
  if [ "${SPIN_PID:-0}" -ne 0 ] 2>/dev/null; then
    kill "$SPIN_PID" 2>/dev/null || true
    wait "$SPIN_PID" 2>/dev/null || true
    printf "\r " 1>&2
  fi
}

# ============================
# Utilidades
# ============================
mkdirs() { for d in "$@"; do [ -d "$d" ] || mkdir -p "$d"; done }
log_file() { mkdirs "$LOG_DIR"; printf "%s/%s.log" "$LOG_DIR" "$1"; }
recipe_id() { basename "$1" .recipe; }
recipe_val() { # key file -> value
  # Lê primeira ocorrência KEY=VAL, ignorando comentários/linhas vazias
  awk -F= -v k="$1" 'BEGIN{IGNORECASE=0} $0 !~ /^#/ && $1==k {sub(/^ /, "", $2); print $2; exit}' "$2"
}
require_cmd() { for c in "$@"; do command -v "$c" >/dev/null 2>&1 || { err "Comando obrigatório não encontrado: $c"; exit 1; }; done }

fetch() {
  url=$1 out=$2 sum=$3
  step "Baixando: $url"
  if command -v curl >/dev/null 2>&1; then
    curl -L --fail -o "$out" "$url"
  elif command -v wget >/dev/null 2>&1; then
    wget -O "$out" "$url"
  else
    err "Nem curl nem wget disponíveis"; exit 1
  fi
  if [ -n "$sum" ] && command -v sha256sum >/dev/null 2>&1; then
    printf "%s  %s\n" "$sum" "$out" | sha256sum -c - || { err "SHA256 inválido para $out"; exit 1; }
  fi
}

extract() {
  arc=$1 dest=$2
  step "Extraindo: $arc"
  mkdirs "$dest"
  case "$arc" in
    *.tar.gz|*.tgz)    tar -xzf "$arc" -C "$dest" ;;
    *.tar.xz)         tar -xJf "$arc" -C "$dest" ;;
    *.tar.zst)        tar --zstd -xf "$arc" -C "$dest" ;;
    *.tar.bz2)        tar -xjf "$arc" -C "$dest" ;;
    *.zip)            (cd "$dest" && unzip -q "$arc") ;;
    *) err "Formato não suportado: $arc"; exit 1 ;;
  esac
}

apply_patches() {
  patches=$1 srcdir=$2
  [ -z "$patches" ] && return 0
  step "Aplicando patches"
  (cd "$srcdir" && for p in $patches; do
     step "patch: $p"
     patch -Np1 < "$p"
   done)
}

with_chroot_env() {
  # Executa comando dentro de chroot se CHROOT_DIR setado
  if [ -n "$CHROOT_DIR" ]; then
    chroot "$CHROOT_DIR" /usr/bin/env -i \
      HOME=/root TERM=${TERM:-dumb} \
      PATH="${TOOLCHAIN_PREFIX:+$TOOLCHAIN_PREFIX/bin:}/usr/sbin:/usr/bin:/sbin:/bin" \
      /bin/sh -c "$*"
  else
    /bin/sh -c "$*"
  fi
}

run_build() {
  srcdir=$1 builddir=$2 cfg=$3
  bcmd=$(recipe_val CONFIGURE "$cfg")
  mcmd=$(recipe_val MAKE_CMD "$cfg")
  if [ -n "$bcmd" ]; then
    step "Configure"
    (cd "$builddir" && eval "$bcmd")
  fi
  step "Compilando"
  : "${mcmd:=$MAKE $MAKEFLAGS}"
  (cd "$builddir" && eval "$mcmd")
}

run_stage() {
  builddir=$1 cfg=$2
  icmd=$(recipe_val INSTALL_CMD "$cfg")
  : "${icmd:=$MAKE install}"
  step "Instalando em DESTDIR=$DESTDIR"
  (cd "$builddir" && DESTDIR="$DESTDIR" eval "$icmd")
}

strip_stage() {
  [ "$STRIP" = 1 ] || return 0
  command -v strip >/dev/null 2>&1 || { warn "strip não encontrado; ignorando"; return 0; }
  step "Strip de binários em DESTDIR"
  find "$DESTDIR" -type f \
    \( -perm -0100 -o -name "*.so*" -o -name "*.a" \) 2>/dev/null |
  while IFS= read -r f; do
    case "$f" in
      *.a) strip -g "$f" 2>/dev/null || true ;;
      *)   strip --strip-unneeded "$f" 2>/dev/null || true ;;
    esac
  done
}

pkg_namever_from_recipe() {
  r=$1
  name=$(recipe_val NAME "$r")
  ver=$(recipe_val VERSION "$r")
  printf "%s-%s" "$name" "$ver"
}

pkg_manifest_path() {
  id=$(pkg_namever_from_recipe "$1")
  printf "%s/installed/%s.manifest" "$PKG_DB" "$id"
}

pkg_postrm_path() {
  id=$(pkg_namever_from_recipe "$1")
  printf "%s/hooks/%s.postrm" "$PKG_DB" "$id"
}

package_from_destdir() {
  r=$1
  id=$(pkg_namever_from_recipe "$r")
  mkdirs "$PKG_OUT" "$PKG_DB/installed" "$PKG_DB/hooks"
  manifest=$(pkg_manifest_path "$r")
  tarname="$PKG_OUT/${id}.tar.${PKG_COMP}"
  step "Gerando pacote: $tarname"
  (cd "$DESTDIR" && find . -type f -o -type l -o -type d | sort) > "$manifest"
  case "$PKG_COMP" in
    xz)  (cd "$DESTDIR" && tar -c . | xz -T0 -z > "$tarname") ;;
    zst) (cd "$DESTDIR" && tar -c --zstd -f "$tarname" .) ;;
    *) err "Compressor desconhecido: $PKG_COMP"; exit 1 ;;
  esac
  say "$tarname"
}

install_binary_pkg() {
  r=$1
  id=$(pkg_namever_from_recipe "$r")
  tarname=$(recipe_val BINARY_URL "$r")
  if [ -z "$tarname" ]; then
    tarname="$PKG_OUT/${id}.tar.${PKG_COMP}"
  fi
  [ -f "$tarname" ] || { err "Pacote binário não encontrado: $tarname"; exit 1; }
  step "Instalando pacote binário: $tarname"
  sp_start
  # Extrai na raiz do sistema (ou chroot)
  if [ -n "$CHROOT_DIR" ]; then
    with_chroot_env "tar -xpf - -C /" < "$tarname"
  else
    tar -xpf "$tarname" -C /
  fi
  sp_stop
  # Gera manifest baseado no tar
  mkdirs "$PKG_DB/installed"
  manifest=$(pkg_manifest_path "$r")
  case "$tarname" in
    *.xz)  tar -tJf "$tarname" | sed 's#^#/#' | sort > "$manifest" ;;
    *.zst) tar --zstd -tf "$tarname" | sed 's#^#/#' | sort > "$manifest" ;;
    *)     tar -tf "$tarname" | sed 's#^#/#' | sort > "$manifest" ;;
  esac
}

uninstall_pkg() {
  r=$1
  manifest=$(pkg_manifest_path "$r")
  [ -f "$manifest" ] || { warn "Manifest não encontrado; nada a remover"; return 0; }
  step "Removendo arquivos"
  # Remover arquivos na ordem inversa (arquivos -> dirs)
  # Primeiro remove arquivos/links, depois diretórios vazios
  awk 'BEGIN{print_files=1} {print $0}' "$manifest" |
  while IFS= read -r p; do
    # Evita remover raiz
    [ "$p" = "/" ] && continue
    if [ -L "$p" ] || [ -f "$p" ]; then rm -f "$p" 2>/dev/null || true; fi
  done
  tac "$manifest" 2>/dev/null || sed '1!G;h;$!d' "$manifest" |
  while IFS= read -r p; do
    [ "$p" = "/" ] && continue
    [ -d "$p" ] && rmdir "$p" 2>/dev/null || true
  done
  # Hook pós-remove
  hook=$(pkg_postrm_path "$r")
  if [ -x "$hook" ]; then
    step "Executando hook pós-remove: $hook"
    /bin/sh "$hook" || warn "hook pós-remove retornou erro"
  fi
  rm -f "$manifest"
}

stage_to_root() {
  # Copia DESTDIR para raiz (ou chroot) e gera manifest
  r=$1
  id=$(pkg_namever_from_recipe "$r")
  manifest=$(pkg_manifest_path "$r")
  step "Instalando (DESTDIR -> raiz)"
  if [ -n "$CHROOT_DIR" ]; then
    (cd "$DESTDIR" && tar -c .) | with_chroot_env 'tar -xpf - -C /'
  else
    (cd "$DESTDIR" && tar -xpf - -C /) <(cd "$DESTDIR" && tar -c .) >/dev/null 2>&1 || \
    (cd "$DESTDIR" && tar -c . | tar -xpf - -C /)
  fi
  (cd "$DESTDIR" && find . -type f -o -type l -o -type d | sed 's#^#/#' | sort) > "$manifest"
}

clean_dirs() {
  step "Limpando diretórios de trabalho"
  rm -rf "$BUILD_DIR" "$DESTDIR"
  mkdirs "$BUILD_DIR" "$DESTDIR"
}

# ============================
# Fluxos de alto nível
# ============================
cmd_build() {
  recipe=$1
  id=$(recipe_id "$recipe")
  logfile=$(log_file "$id-build")
  mkdirs "$DL_DIR" "$BUILD_DIR" "$DESTDIR" "$PKG_OUT" "$PKG_DB" "$LOG_DIR"
  URL=$(recipe_val URL "$recipe")
  SRC_ARCHIVE="$DL_DIR/$(basename "$URL")"
  SRC_DIR="$BUILD_DIR/src"
  WORK_DIR="$BUILD_DIR/work"
  PATCHES=$(recipe_val PATCHES "$recipe")
  CFGDIR="$BUILD_DIR/srcdir"

  info "BUILD: $(pkg_namever_from_recipe "$recipe")"
  {
    step "Preparando"
    cleanwork=${CLEAN_WORK:-0}
    [ "$cleanwork" = 1 ] && rm -rf "$BUILD_DIR" && mkdirs "$BUILD_DIR"

    [ -f "$SRC_ARCHIVE" ] || fetch "$URL" "$SRC_ARCHIVE" "$(recipe_val SHA256 "$recipe")"

    rm -rf "$SRC_DIR" "$WORK_DIR" "$CFGDIR" && mkdirs "$SRC_DIR" "$WORK_DIR" "$CFGDIR"
    extract "$SRC_ARCHIVE" "$SRC_DIR"
    # Detecta diretório único
    SRCTOP=$(cd "$SRC_DIR" && ls -1 | head -n1)
    [ -d "$SRC_DIR/$SRCTOP" ] || SRCTOP="."
    apply_patches "$PATCHES" "$SRC_DIR/$SRCTOP"

    # Copy source to work (out-of-tree if desejado)
    cp -a "$SRC_DIR/$SRCTOP/." "$WORK_DIR/"

    # Toolchain prefix no PATH se existir
    if [ -n "$TOOLCHAIN_PREFIX" ]; then
      export PATH="$TOOLCHAIN_PREFIX/bin:$PATH"
    fi

    run_build "$SRC_DIR/$SRCTOP" "$WORK_DIR" "$recipe"
    step "Build finalizado"
  } 2>&1 | tee "$logfile"
}

cmd_stage() {
  recipe=$1
  id=$(recipe_id "$recipe")
  logfile=$(log_file "$id-stage")
  mkdirs "$DESTDIR"
  info "STAGE (DESTDIR): $(pkg_namever_from_recipe "$recipe")"
  {
    run_stage "$BUILD_DIR/work" "$recipe"
    strip_stage
  } 2>&1 | tee "$logfile"
}

cmd_package() {
  recipe=$1
  id=$(recipe_id "$recipe")
  logfile=$(log_file "$id-package")
  info "PACKAGE: $(pkg_namever_from_recipe "$recipe")"
  {
    package_from_destdir "$recipe"
  } 2>&1 | tee "$logfile"
}

cmd_install() {
  recipe=$1
  id=$(recipe_id "$recipe")
  logfile=$(log_file "$id-install")
  info "INSTALL: $(pkg_namever_from_recipe "$recipe")"
  {
    mode=$(recipe_val INSTALL_MODE "$recipe") # fakeroot|binary|destdir
    case "$mode" in
      fakeroot)
        require_cmd "$FAKEROOT"
        step "Instalação via fakeroot a partir de DESTDIR"
        "$FAKEROOT" sh -c 'cd "$DESTDIR" && tar -c . | tar -xpf - -C /'
        (cd "$DESTDIR" && find . -type f -o -type l -o -type d | sed 's#^#/#' | sort) > "$(pkg_manifest_path "$recipe")"
        ;;
      binary)
        install_binary_pkg "$recipe"
        ;;
      destdir|"")
        stage_to_root "$recipe"
        ;;
      *) err "INSTALL_MODE inválido: $mode"; exit 1 ;;
    esac
  } 2>&1 | tee "$logfile"
}

cmd_uninstall() {
  recipe=$1
  id=$(recipe_id "$recipe")
  logfile=$(log_file "$id-uninstall")
  info "UNINSTALL: $(pkg_namever_from_recipe "$recipe")"
  {
    uninstall_pkg "$recipe"
  } 2>&1 | tee "$logfile"
}

cmd_purge() {
  recipe=$1
  info "PURGE: $(pkg_namever_from_recipe "$recipe")"
  cmd_uninstall "$recipe" || true
  id=$(recipe_id "$recipe")
  rm -f "$(log_file "$id-build")" "$(log_file "$id-stage")" "$(log_file "$id-package")" "$(log_file "$id-install")" "$(log_file "$id-uninstall")" || true
  rm -f "$(pkg_manifest_path "$recipe")" || true
  rm -f "$(pkg_postrm_path "$recipe")" || true
  say "Purge concluído"
}

cmd_clean() {
  recipe=$1
  info "CLEAN (work dirs)"
  clean_dirs
}

usage() {
  cat <<EOF
Uso: [VAR=val ...] sh lfs-recipe.sh <comando> <arquivo.recipe>
Comandos:
  build       — compila (download, extrai, patch, build) sem instalar
  stage       — "make install" em DESTDIR (opcionalmente strip)
  package     — empacota DESTDIR como tar.xz/tar.zst e gera manifest
  install     — instala (via INSTALL_MODE=fakeroot|binary|destdir)
  uninstall   — remove conforme manifest e executa hook pós-remove
  purge       — remove arquivos instalados + logs/manifests/cache
  clean       — limpa diretórios de trabalho (BUILD_DIR, DESTDIR)

Exemplo completo (destdir -> pacote -> instalação binária):
  sh lfs-recipe.sh build   recipes/zlib-1.3.recipe
  sh lfs-recipe.sh stage   recipes/zlib-1.3.recipe STRIP=1
  sh lfs-recipe.sh package recipes/zlib-1.3.recipe PKG_COMP=zst
  sh lfs-recipe.sh install recipes/zlib-1.3.recipe INSTALL_MODE=binary

Variáveis úteis (podem ser prefixadas no comando):
  DL_DIR, BUILD_DIR, DESTDIR, PKG_OUT, LOG_DIR, PKG_DB, PKG_COMP (xz|zst)
  STRIP (0|1), COLOR (auto|always|never), SPINNER (0|1)
  CHROOT_DIR ("/mnt/lfs" p.ex.), TOOLCHAIN_PREFIX ("/tools")
  MAKE, MAKEFLAGS, CC, CFLAGS, LDFLAGS, CONFIG_SITE, PATH

EOF
}

# ============================
# Entrada principal
# ============================
[ $# -lt 2 ] && { usage; exit 1; }
CMD=$1; shift
RECIPE=$1; shift || true
[ -f "$RECIPE" ] || { err "Arquivo de receita não encontrado: $RECIPE"; exit 1; }

case "$CMD" in
  build)     cmd_build "$RECIPE" ;;
  stage)     cmd_stage "$RECIPE" ;;
  package)   cmd_package "$RECIPE" ;;
  install)   cmd_install "$RECIPE" ;;
  uninstall) cmd_uninstall "$RECIPE" ;;
  purge)     cmd_purge "$RECIPE" ;;
  clean)     cmd_clean "$RECIPE" ;;
  *) usage; exit 2 ;;
 esac

exit 0

# ============================
# MODELO DE RECEITA (.recipe)
# ============================
# Cada linha é KEY=VALUE (sem aspas), linhas começando com # são ignoradas.
# Evite caracteres de espaço no início da linha. Valores podem conter espaços.
#
# NAME=zlib
# VERSION=1.3
# URL=https://zlib.net/zlib-1.3.tar.xz
# SHA256=ff0f8b0ecfa9c... (opcional)
# PATCHES=/caminho/patch1.patch /caminho/patch2.patch   (opcional, múltiplos separados por espaço)
#
# CONFIGURE=./configure --prefix=/usr
# MAKE_CMD=make -j$(getconf _NPROCESSORS_ONLN)
# INSTALL_CMD=make install
#
# # Como instalar quando chamar "install":
# INSTALL_MODE=fakeroot   # fakeroot|binary|destdir (default destdir)
# BINARY_URL=/caminho/para/pacote.tar.xz   # opcional ao usar INSTALL_MODE=binary
#
# # Hook pós-remove (crie o arquivo e torne-o executável):
# # Será salvo em: $PKG_DB/hooks/NAME-VERSION.postrm
# # Ex.: echo '#!/bin/sh\nldconfig || true' > $PKG_DB/hooks/zlib-1.3.postrm; chmod +x ...
