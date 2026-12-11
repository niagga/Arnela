#!/usr/bin/env bash
#
# Arnela — actualiza el código en ESTE clone y reconstruye contenedores de producción.
# (Nombre explícito para servidores con varias apps en /DATA/AppData/…)
#
# IMPORTANTE: en producción se usa SOLO docker-compose.prod.yml. NO mezclar con
# docker-compose.yml: en el repo base, go-api tiene profile "app" y al fusionar
# Compose deja frontend dependiendo de un servicio go-api "inexistente".
#
# Uso típico vía SSH:
#   ssh -i "$HOME/.ssh/tu_clave" user@host 'bash -s' < scripts/update-server-arnela.sh
#
# Overrides:
#   export ARNELA_DIR=/DATA/AppData/Arnela GIT_REF=main NGINX_PORT=8101 \
#          PUBLIC_URL=https://arnelagabinete.duckdns.org
#
# Requisitos: git, Docker Compose v2, .env.prod en ARNELA_DIR.
#
# Sale con código != 0 si el deploy no queda sano: no oculta fallos con `|| true`.

set -euo pipefail

# --- configuración (override con export VAR=... antes de ejecutar) ---
: "${ARNELA_DIR:=/DATA/AppData/arnela}"
: "${GIT_REF:=main}"
: "${COMPOSE_FILE:=docker-compose.prod.yml}"
: "${ENV_FILE:=.env.prod}"
# Project name de Compose: sin esto Compose lo deriva del directorio ("arnela") y choca con
# los container_name existentes -> "Conflict. The container name /arnela-redis is already in use".
: "${COMPOSE_PROJECT:=arnela-prod}"
# Puerto del contenedor nginx publicado al host (docker-compose.prod.yml: "8101:80").
# go-api NO publica 8080, por eso el health del backend se consulta dentro del contenedor.
: "${NGINX_PORT:=8101}"
# URL pública opcional (TLS en el proxy del host). Vacía = se omite la comprobación externa.
: "${PUBLIC_URL:=}"

die() { echo "ERROR: $*" >&2; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }

# Código HTTP de una URL. Usa curl si está; si no, wget (GNU o busybox/alpine).
# Ningún check de salud puede depender de que exista un cliente HTTP concreto.
http_code() {
    local url="$1"
    if have curl; then
        curl -fsS -o /dev/null -w '%{http_code}' --max-time 15 "$url" 2>/dev/null
    elif have wget; then
        wget -O /dev/null --timeout=15 --server-response "$url" 2>&1 \
            | awk '/^ *HTTP\//{c=$2} END{print c}'
    else
        echo "no-http-client"
    fi
}

if [[ ! -d "$ARNELA_DIR" ]]; then
    echo "ERROR: no existe ARNELA_DIR=$ARNELA_DIR" >&2
    echo "       Clones encontrados bajo /DATA/AppData (las mayúsculas importan):" >&2
    ls -d /DATA/AppData/*[Aa]rnela* 2>/dev/null | sed 's/^/         /' >&2 || true
    echo "       Reintenta con: export ARNELA_DIR=<ruta correcta>" >&2
    exit 1
fi

cd "$ARNELA_DIR"

echo "==> Directorio: $(pwd)"
echo "==> Rama/ref: $GIT_REF"
echo "==> Compose: $COMPOSE_FILE"

[[ -f "$COMPOSE_FILE" ]] || die "no se encuentra $COMPOSE_FILE en $ARNELA_DIR"
[[ -f "$ENV_FILE" ]] || die "falta $ENV_FILE (variables de producción)"

# Credenciales de Postgres para la verificación de migraciones (nunca se imprimen).
DB_USER_ENV="$(sed -n 's/^DB_USER=//p' "$ENV_FILE" | tail -1)"
DB_NAME_ENV="$(sed -n 's/^DB_NAME=//p' "$ENV_FILE" | tail -1)"
DB_USER_ENV="${DB_USER_ENV:-arnela_user}"
DB_NAME_ENV="${DB_NAME_ENV:-arnela_db}"

echo "==> git fetch"
git fetch --all --prune

echo "==> git checkout $GIT_REF && pull"
git checkout "$GIT_REF"
git pull --ff-only origin "$GIT_REF"
echo "==> Commit desplegado: $(git --no-pager log --oneline -1)"

echo "==> docker compose -p $COMPOSE_PROJECT up -d --build"
if ! docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" --env-file "$ENV_FILE" up -d --build \
        --wait --wait-timeout 300; then
    echo "--- estado tras el fallo ---" >&2
    docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" --env-file "$ENV_FILE" ps >&2 || true
    docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" --env-file "$ENV_FILE" logs --tail 60 go-api >&2 || true
    die "docker compose up falló o un servicio no quedó sano (ver logs arriba)"
fi

echo "==> Estado de contenedores"
docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" --env-file "$ENV_FILE" ps

echo "==> Health del backend (dentro del contenedor)"
docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" --env-file "$ENV_FILE" exec -T go-api \
    wget -qO- http://localhost:8080/health >/dev/null || die "GET /health falló dentro de go-api"
echo "    /health OK"
docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" --env-file "$ENV_FILE" exec -T go-api \
    wget -qO- http://localhost:8080/readiness >/dev/null || die "GET /readiness falló dentro de go-api"
echo "    /readiness OK"

echo "==> Health vía nginx del contenedor (host:${NGINX_PORT})"
# `|| true` para que un fallo del cliente HTTP llegue al die con su motivo y no aborte en silencio (set -e).
CODE="$(http_code "http://127.0.0.1:${NGINX_PORT}/health" || true)"
echo "    GET /health -> ${CODE:-sin-respuesta}"
[[ "$CODE" == "200" ]] || die "nginx no responde 200 en 127.0.0.1:${NGINX_PORT} (código: ${CODE:-sin-respuesta})"

echo "==> Versión de migraciones aplicada"
docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" --env-file "$ENV_FILE" exec -T postgres \
    psql -U "$DB_USER_ENV" -d "$DB_NAME_ENV" -tAc "SELECT version, dirty FROM schema_migrations;" \
    | sed 's/^/    version|dirty: /' \
    || die "no se pudo leer schema_migrations"

if [[ -n "$PUBLIC_URL" ]]; then
    echo "==> Comprobación pública por TLS: $PUBLIC_URL"
    CODE="$(http_code "$PUBLIC_URL/health" || true)"
    echo "    GET /health -> ${CODE:-sin-respuesta}"
    [[ "$CODE" == "200" ]] || die "no responde 200 en $PUBLIC_URL/health (código: ${CODE:-sin-respuesta}; revisa DNS, forwards 80/443 del router y el proxy del host)"
fi

echo "==> Listo (Arnela)."
