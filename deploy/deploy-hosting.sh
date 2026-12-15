#!/usr/bin/env bash
# deploy/deploy-hosting.sh — deploy de `main` en el hosting de La Tienda de los Niños (Hostinger compartido).
#
#   bash ~/deploy-tienda/deploy-hosting.sh --ensayo   solo verificaciones: NO toca nada
#   bash ~/deploy-tienda/deploy-hosting.sh            deploy real (pide confirmación; usar `ssh -t`)
#
# Se ejecuta en el servidor, como el usuario del hosting, sin sudo. Lo lanza deploy/publicar.ps1 desde tu PC,
# que antes compila los assets (en el hosting no hay Node) y sube build.tar.gz a ~/deploy-tienda.
#
# Estructura del hosting (relevada): proyecto = ~/domains/<dominio>/laravel (clon de git, remote público de GitHub, con
# public/ borrado a propósito salvo public/build); raíz web = ~/domains/<dominio>/public_html (copia de public/ + build
# + imágenes que sube el admin, que NO están en git). public_html/index.php detecta ../laravel solo.
#
# Qué hace, en orden:
#   0  verificaciones (herramientas, árbol de git, commit destino, build, base, espacio, estado del sitio de hoy)
#   1  backup: laravel/ (sin logs), public_html/ (sin las imágenes subidas) y la base (mysqldump)
#   2  modo mantenimiento (con clave de bypass)
#   3  código: git reset --hard al commit de main · archivos públicos CAMBIADOS → public_html · public/ del clon vuelve a quedar vacío
#   4  composer install --no-dev SOLO si cambió composer.lock · migrate --force
#   5  build compilado en local → public_html/build y laravel/public/build · limpieza de cachés (NO se crean config/route cache)
#   6  verificación con bypass de mantenimiento: las páginas responden igual que antes y no hay errores nuevos en el log
#   7  `artisan up` y última comprobación pública
#
# Si algo falla después de entrar en mantenimiento: vuelta atrás AUTOMÁTICA (código, vendor, build, archivos públicos y base
# restaurados desde el backup) y el sitio vuelve a subir. NUNCA se borra nada de lo que sube el admin ni el .env ni storage/.

set -Eeuo pipefail

# --- Configuración ----------------------------------------------------------------------------------------------------------
DOM="${DOM:-$HOME/domains/xn--latiendadelosnios-txb.com}"
APP_DIR="$DOM/laravel"
PUB_DIR="$DOM/public_html"
URL="${URL:-https://xn--latiendadelosnios-txb.com}"
PHP="${PHP:-php}"
RAMA="${RAMA:-main}"
WORK="${WORK:-$HOME/deploy-tienda}"
BUILD_TGZ="$WORK/build.tar.gz"
BACKUP_ROOT="${BACKUP_ROOT:-$HOME/backups-tienda}"
BACKUPS_A_CONSERVAR=5
ESPACIO_MIN_MB=2000
PAGINAS=(/ /catalogo)            # páginas públicas que se comparan antes/después
# Imágenes que sube el admin: no están en git y jamás se tocan ni se incluyen en el backup de archivos.
SUBIDAS=(images/products images/combos images/combos-emprendedor images/combos-regalo)

ENSAYO=0
for a in "$@"; do
    case "$a" in
        --ensayo) ENSAYO=1 ;;
        *) echo "Opción desconocida: $a" >&2; exit 2 ;;
    esac
done

# --- Presentación -----------------------------------------------------------------------------------------------------------
if [ -t 1 ]; then C_OK=$'\e[32m'; C_AV=$'\e[33m'; C_ER=$'\e[31m'; C_PA=$'\e[36m'; C_0=$'\e[0m'; else C_OK=; C_AV=; C_ER=; C_PA=; C_0=; fi
paso()   { printf '\n%s==> %s%s\n' "$C_PA" "$1" "$C_0"; }
ok()     { printf '%s[ok]%s %s\n' "$C_OK" "$C_0" "$1"; }
aviso()  { printf '%s[!!]%s %s\n' "$C_AV" "$C_0" "$1" >&2; }
fallar() { printf '%s[error]%s %s\n' "$C_ER" "$C_0" "$1" >&2; if [ "$EN_MANT" = 1 ]; then vuelta_atras; fi; exit 1; }

TMP="$(mktemp -d)"
EN_MANT=0          # 1 mientras el sitio está en mantenimiento por este script
MIGRO=0            # 1 si ya se corrió migrate
VENDOR_CAMBIO=0    # 1 si se corrió composer install
BACKUP=""
SECRETO=""
SHA_PREVIO=""
SHA_DESTINO=""

env_val() { grep -E "^$1=" "$APP_DIR/.env" | head -1 | cut -d= -f2- | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//"; }
art()     { "$PHP" "$APP_DIR/artisan" "$@"; }
# core.fileMode=false: en el servidor hay archivos de storage/ con otros permisos (755); sólo importa el contenido.
gitc()    { git -c core.fileMode=false -C "$APP_DIR" "$@"; }
codigo()  { curl -s -o /dev/null -m 30 -w '%{http_code}' "$1" || echo 000; }
quitar_public_del_clon() { find "$APP_DIR/public" -mindepth 1 -maxdepth 1 ! -name build -exec rm -rf {} + 2>/dev/null || true; }

dump()    { MYSQL_PWD="$(env_val DB_PASSWORD)" mysqldump -h "$(env_val DB_HOST)" -P "$(env_val DB_PORT)" -u "$(env_val DB_USERNAME)" \
                --single-transaction --routines --triggers --default-character-set=utf8mb4 "$(env_val DB_DATABASE)"; }
restaurar_base() { gunzip -c "$BACKUP/base.sql.gz" | MYSQL_PWD="$(env_val DB_PASSWORD)" mysql -h "$(env_val DB_HOST)" -P "$(env_val DB_PORT)" \
                -u "$(env_val DB_USERNAME)" "$(env_val DB_DATABASE)"; }

limpiar() { rm -rf "$TMP"; }
trap limpiar EXIT

# --- Vuelta atrás -----------------------------------------------------------------------------------------------------------
ROLLING=0
vuelta_atras() {
    [ "$ROLLING" = 0 ] || exit 1   # evita volver atrás dos veces si falla algo durante la propia vuelta atrás
    ROLLING=1
    trap - ERR
    set +e
    local fallos=0
    printf '\n%s== ALGO FALLÓ: VUELTA ATRÁS AUTOMÁTICA ==%s\n' "$C_ER" "$C_0" >&2

    gitc reset --hard "$SHA_PREVIO" >/dev/null 2>&1 && quitar_public_del_clon && ok "código en ${SHA_PREVIO:0:7}" || { aviso "No pude volver el código a $SHA_PREVIO."; fallos=1; }

    if [ "$VENDOR_CAMBIO" = 1 ]; then
        rm -rf "$APP_DIR/vendor" && tar -xzf "$BACKUP/laravel.tar.gz" -C "$DOM" laravel/vendor && ok "vendor restaurado" || { aviso "No pude restaurar vendor/."; fallos=1; }
    fi
    tar -xzf "$BACKUP/laravel.tar.gz" -C "$DOM" laravel/bootstrap/cache laravel/public/build 2>/dev/null
    tar -xzf "$BACKUP/public_html.tar.gz" -C "$DOM" && ok "public_html (build y archivos públicos) restaurado" || { aviso "No pude restaurar public_html."; fallos=1; }

    if [ "$MIGRO" = 1 ]; then
        restaurar_base && ok "base restaurada desde el backup" || { aviso "No pude restaurar la base: $BACKUP/base.sql.gz"; fallos=1; }
    fi

    art optimize:clear >/dev/null 2>&1
    art package:discover >/dev/null 2>&1
    if [ "$fallos" = 0 ]; then
        art up >/dev/null 2>&1 && ok "sitio de nuevo en línea con la versión anterior (${SHA_PREVIO:0:7})"
    else
        aviso "El sitio SIGUE EN MANTENIMIENTO (hubo fallos al volver atrás). Backup: $BACKUP"
        aviso "A mano: git -C $APP_DIR reset --hard $SHA_PREVIO · tar -xzf $BACKUP/*.tar.gz -C $DOM · gunzip -c $BACKUP/base.sql.gz | mysql … · php artisan up"
    fi
    exit 1
}
al_fallar() {
    local rc=$?
    if [ "$EN_MANT" = 1 ]; then vuelta_atras; fi
    exit "$rc"
}
trap al_fallar ERR

# ==============================================================================================================================
paso "0. Verificaciones"
[ "$(id -u)" != 0 ] || fallar "No correr como root."
[ -d "$APP_DIR/.git" ] || fallar "No encuentro el clon de git en $APP_DIR."
[ -d "$PUB_DIR" ]     || fallar "No encuentro $PUB_DIR."
for c in git mysql mysqldump curl rsync tar gzip; do command -v "$c" >/dev/null || fallar "Falta el comando: $c"; done
ok "herramientas: git, mysql, mysqldump, curl, rsync, tar"

"$PHP" -r 'exit(PHP_VERSION_ID >= 80200 ? 0 : 1);' || fallar "PHP < 8.2 (usá PHP=/ruta/php8.2)."
ok "PHP $("$PHP" -r 'echo PHP_VERSION;')"

# Árbol de git: sólo se admite lo que ya se sabe (public/ borrado del clon). Cualquier otra modificación frena el deploy.
EXTRA="$(gitc status --porcelain --untracked-files=no | grep -v '^ D public/' || true)"
[ -z "$EXTRA" ] || fallar "El clon del servidor tiene cambios locales que no reconozco (revisalos antes de desplegar):
$EXTRA"
ok "árbol de git sin cambios inesperados"

SHA_PREVIO="$(gitc rev-parse HEAD)"
gitc fetch -q origin "+refs/heads/$RAMA:refs/remotes/origin/$RAMA" || fallar "git fetch falló (¿el repo sigue siendo público?)."
SHA_DESTINO="$(gitc rev-parse "origin/$RAMA")"
gitc merge-base --is-ancestor "$SHA_PREVIO" "$SHA_DESTINO" || fallar "El servidor está en un commit que no es ancestro de origin/$RAMA (${SHA_PREVIO:0:7}). No lo piso."
ok "servidor en ${SHA_PREVIO:0:7} → destino ${SHA_DESTINO:0:7}"

[ -f "$BUILD_TGZ" ] || fallar "No encuentro $BUILD_TGZ (lo sube publicar.ps1)."
tar -tzf "$BUILD_TGZ" >/dev/null || fallar "$BUILD_TGZ está dañado."
BUILD_COMMIT="$(tar -xzOf "$BUILD_TGZ" BUILD_COMMIT 2>/dev/null | tr -d '[:space:]')" || true
[ "$BUILD_COMMIT" = "$SHA_DESTINO" ] || fallar "El build es del commit ${BUILD_COMMIT:0:7} pero se va a desplegar ${SHA_DESTINO:0:7}. Compilá de nuevo desde ese commit y volvé a subirlo."
tar -tzf "$BUILD_TGZ" > "$TMP/build.lista"; grep -qx 'build/manifest.json' "$TMP/build.lista" || fallar "El build no trae build/manifest.json."
ok "build del commit ${BUILD_COMMIT:0:7} · $(tar -tzf "$BUILD_TGZ" | grep -c '^build/assets/') archivos en assets"

art migrate:status >"$TMP/migraciones.txt" 2>&1 || fallar "El código actual no conecta a la base: $(tail -3 "$TMP/migraciones.txt")"
ok "la app conecta a la base ($(env_val DB_DATABASE))"
dump > "$TMP/prueba.sql" || fallar "mysqldump falló contra esta base."
[ -s "$TMP/prueba.sql" ] || fallar "mysqldump devolvió un archivo vacío."
ok "mysqldump funciona ($(du -h "$TMP/prueba.sql" | cut -f1) sin comprimir)"; rm -f "$TMP/prueba.sql"

mkdir -p "$BACKUP_ROOT"
LIBRE_MB="$(df -Pm "$HOME" | awk 'NR==2{print $4}')"
[ "$LIBRE_MB" -ge "$ESPACIO_MIN_MB" ] || fallar "Poco espacio libre: ${LIBRE_MB} MB (mínimo $ESPACIO_MIN_MB)."
ok "espacio libre: ${LIBRE_MB} MB"

# Qué se va a desplegar
echo "Commits a desplegar:"; gitc log --oneline "$SHA_PREVIO..$SHA_DESTINO" | sed 's/^/    /'
NUEVAS_MIGR="$(gitc diff --no-renames --name-only --diff-filter=A "$SHA_PREVIO" "$SHA_DESTINO" -- database/migrations | sed 's#.*/##' || true)"
if [ -n "$NUEVAS_MIGR" ]; then echo "Migraciones nuevas:"; echo "$NUEVAS_MIGR" | sed 's/^/    /'; else echo "Migraciones nuevas: ninguna"; fi
if gitc diff --quiet "$SHA_PREVIO" "$SHA_DESTINO" -- composer.lock; then LOCK_CAMBIO=0; echo "composer.lock: sin cambios (no se toca vendor/)"; else
    LOCK_CAMBIO=1; echo "composer.lock: CAMBIÓ → se correrá composer install --no-dev"
    command -v composer >/dev/null || fallar "composer.lock cambió y no hay composer en el servidor."
fi
gitc diff --no-renames --name-only --diff-filter=AM "$SHA_PREVIO" "$SHA_DESTINO" -- public > "$TMP/cambios_public.txt"
mapfile -t CAMBIOS_PUBLIC < "$TMP/cambios_public.txt"
echo "Archivos de public/ nuevos o modificados: ${#CAMBIOS_PUBLIC[@]}"

# Estado del sitio de hoy (para comparar al final)
declare -A ANTES
for p in "${PAGINAS[@]}"; do ANTES["$p"]="$(codigo "$URL$p")"; printf '    %s → HTTP %s\n' "$p" "${ANTES[$p]}"; [ "${ANTES[$p]}" = 200 ] || aviso "$p no responde 200 ahora."; done

if [ "$ENSAYO" = 1 ]; then
    printf '\n%sEnsayo terminado: NO se tocó nada.%s\n' "$C_OK" "$C_0"; exit 0
fi

printf '\nSe va a poner el sitio en mantenimiento unos segundos y desplegar %s → %s.\nEscribí SI para continuar: ' "${SHA_PREVIO:0:7}" "${SHA_DESTINO:0:7}"
read -r RESP; [ "$RESP" = "SI" ] || fallar "Cancelado."

# ==============================================================================================================================
paso "1. Backup"
BACKUP="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)-${SHA_PREVIO:0:7}"
mkdir -p "$BACKUP"
EXCL=(); for s in "${SUBIDAS[@]}"; do EXCL+=(--exclude="public_html/$s"); done
tar --exclude='laravel/storage/logs/*' -czf "$BACKUP/laravel.tar.gz" -C "$DOM" laravel
tar "${EXCL[@]}" -czf "$BACKUP/public_html.tar.gz" -C "$DOM" public_html
dump | gzip > "$BACKUP/base.sql.gz"
tar -tzf "$BACKUP/laravel.tar.gz" > "$TMP/lara.lista"; grep -q '^laravel/vendor/autoload.php$' "$TMP/lara.lista" || fallar "El backup de laravel/ no trae vendor/autoload.php."
tar -tzf "$BACKUP/public_html.tar.gz" > "$TMP/pub.lista"; grep -q '^public_html/index.php$' "$TMP/pub.lista" || fallar "El backup de public_html/ no trae index.php."
[ "$(gunzip -c "$BACKUP/base.sql.gz" | wc -c)" -gt 10000 ] || fallar "El backup de la base es sospechosamente chico."
ok "backup en $BACKUP ($(du -sh "$BACKUP" | cut -f1))"
# Se conservan los últimos N backups.
ls -1dt "$BACKUP_ROOT"/*/ | tail -n +$((BACKUPS_A_CONSERVAR + 1)) | xargs -r rm -rf --

LOG="$APP_DIR/storage/logs/laravel.log"
LOG_LINEAS_ANTES=0; [ -f "$LOG" ] && LOG_LINEAS_ANTES="$(wc -l < "$LOG")"

# ==============================================================================================================================
paso "2. Mantenimiento"
SECRETO="deploy-$(head -c 9 /dev/urandom | od -An -tx1 | tr -d ' \n')"
art down --secret="$SECRETO" >/dev/null
EN_MANT=1
ok "sitio en mantenimiento (bypass: $URL/$SECRETO)"

# ==============================================================================================================================
paso "3. Código"
mkdir -p "$TMP/pub"
if [ "${#CAMBIOS_PUBLIC[@]}" -gt 0 ]; then
    gitc archive "$SHA_DESTINO" "${CAMBIOS_PUBLIC[@]}" | tar -x -C "$TMP/pub"
fi
gitc reset --hard "$SHA_DESTINO" >/dev/null
quitar_public_del_clon
ok "código en ${SHA_DESTINO:0:7}"
if [ "${#CAMBIOS_PUBLIC[@]}" -gt 0 ]; then
    rsync -a "$TMP/pub/public/" "$PUB_DIR/"
    ok "${#CAMBIOS_PUBLIC[@]} archivo(s) público(s) actualizados en public_html (sin borrar nada)"
fi

# ==============================================================================================================================
paso "4. Dependencias y migraciones"
if [ "$LOCK_CAMBIO" = 1 ]; then
    VENDOR_CAMBIO=1
    "$PHP" "$(command -v composer)" install --working-dir="$APP_DIR" --no-dev --prefer-dist --no-interaction --optimize-autoloader
    ok "composer install --no-dev"
fi
art package:discover >/dev/null
MIGRO=1
art migrate --force
ok "migraciones aplicadas"

# ==============================================================================================================================
paso "5. Build y cachés"
mkdir -p "$TMP/build" "$APP_DIR/public/build" "$PUB_DIR/build"
tar -xzf "$BUILD_TGZ" -C "$TMP/build"
# Sin --delete: los assets viejos quedan por si alguna página abierta aún los pide.
rsync -a "$TMP/build/build/" "$PUB_DIR/build/"
rsync -a "$TMP/build/build/" "$APP_DIR/public/build/"
ok "build copiado a public_html/build y laravel/public/build"
# Sólo se LIMPIAN las cachés. NO se crean config:cache / route:cache / view:cache: hoy el servidor no las usa y el código
# llama a env() fuera de config/ (PUBLIC_IMAGES_PATH, COMBO_IMAGES_PATH), que con config:cache devolvería null.
art optimize:clear >/dev/null
art package:discover >/dev/null
ok "cachés limpiadas"

# ==============================================================================================================================
paso "6. Verificación (con bypass de mantenimiento)"
curl -s -c "$TMP/cookies" -o /dev/null -m 30 -L "$URL/$SECRETO" || true
for p in "${PAGINAS[@]}"; do
    c="$(curl -s -b "$TMP/cookies" -o /dev/null -m 30 -w '%{http_code}' "$URL$p" || echo 000)"
    [ "$c" = "${ANTES[$p]}" ] || fallar "$p respondió HTTP $c (antes: ${ANTES[$p]})."
    ok "$p → HTTP $c (igual que antes)"
done
if [ -f "$LOG" ]; then
    NUEVOS="$(tail -n +"$((LOG_LINEAS_ANTES + 1))" "$LOG" | grep -c 'production\.ERROR' || true)"
    [ "${NUEVOS:-0}" = 0 ] || fallar "Hay $NUEVOS error(es) nuevos en storage/logs/laravel.log durante la verificación."
fi
ok "sin errores nuevos en el log"

# ==============================================================================================================================
paso "7. Sitio en línea"
art up >/dev/null
EN_MANT=0
for p in "${PAGINAS[@]}"; do
    c="$(codigo "$URL$p")"
    [ "$c" = "${ANTES[$p]}" ] || aviso "$p responde HTTP $c (antes: ${ANTES[$p]}). Revisalo."
    ok "$p → HTTP $c"
done

printf '\n%sDeploy terminado: %s → %s%s\nBackup (por si hace falta): %s\n' "$C_OK" "${SHA_PREVIO:0:7}" "${SHA_DESTINO:0:7}" "$C_0" "$BACKUP"
