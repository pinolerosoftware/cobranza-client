#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

MODE=${1:?Uso: deploy.sh {api|web} <sha>}
SHA=${2:?Uso: deploy.sh {api|web} <sha>}

case "$MODE" in
  api|web) ;;
  *) echo "Modo inválido: $MODE (usa api o web)" >&2; exit 2 ;;
esac

if [[ ! "$SHA" =~ ^[0-9a-f]{40}$ ]]; then
  echo "SHA inválido: $SHA" >&2
  exit 2
fi

# Un solo despliegue a la vez (API y web despliegan desde repos distintos).
exec 9>.deploy.lock
if ! flock -w 300 9; then
  echo "Otro despliegue sigue en curso; abortando" >&2
  exit 1
fi

OLD_API=$(cat .api-tag 2>/dev/null || true)
OLD_WEB=$(cat .web-tag 2>/dev/null || true)

if [ "$MODE" = api ]; then
  NEW_API=$SHA
  NEW_WEB=${OLD_WEB:-latest}
else
  NEW_WEB=$SHA
  NEW_API=${OLD_API:-latest}
fi

export API_TAG=$NEW_API
export WEB_TAG=$NEW_WEB

# En modo web la API queda fuera: su servicio usa el perfil "api", que solo se
# activa explícitamente. En modo api se activa para pullear/levantar api-prod.
if [ "$MODE" = api ]; then
  export COMPOSE_PROFILES=api
  if [ ! -f api.env ]; then
    echo "Falta api.env; copia api.env.example y completa los valores" >&2
    exit 1
  fi
else
  unset COMPOSE_PROFILES
fi

# Compose valida env_file al cargar el modelo, aunque el servicio esté en un
# perfil deshabilitado. Creamos api.env desde el ejemplo para no bloquear la web.
if [ ! -f api.env ] && [ -f api.env.example ]; then
  cp api.env.example api.env
  chmod 600 api.env
  echo "Creado api.env desde api.env.example (revisar antes de desplegar la API)"
fi

# Backup previo a cualquier cambio de esquema, solo si el contenedor esta corriendo.
if [ "$(docker inspect -f '{{.State.Running}}' backup 2>/dev/null || true)" = "true" ]; then
  docker exec backup /backup.sh --once
else
  echo "Contenedor 'backup' no disponible; se omite el backup"
fi

if ! docker compose pull; then
  echo "docker compose pull falló." >&2
  echo "Si el error es 'denied', autentica el VPS en GHCR:" >&2
  echo "  echo '<PAT con read:packages>' | docker login ghcr.io -u <usuario> --password-stdin" >&2
  exit 1
fi

# Solo la API corre migraciones (maestra + todas las empresas).
if [ "$MODE" = api ]; then
  docker compose run --rm --no-deps api --migrate
fi

docker compose up -d --remove-orphans

# En modo web solo se valida la web; la API puede no estar desplegada todavía.
if [ "$MODE" = api ]; then
  HEALTH_CMD='curl -fsS http://api-prod:8080/api/health >/dev/null && curl -fsS http://web-prod:8080/ >/dev/null'
else
  HEALTH_CMD='curl -fsS http://web-prod:8080/ >/dev/null'
fi

ok=0
for i in $(seq 1 20); do
  if docker run --rm --network edge --entrypoint sh curlimages/curl:latest -c "$HEALTH_CMD"; then
    ok=1
    break
  fi
  sleep 3
done

if [ "$ok" -eq 1 ]; then
  if [ "$MODE" = api ]; then
    printf '%s' "$NEW_API" > .api-tag
  else
    printf '%s' "$NEW_WEB" > .web-tag
  fi
  docker image prune -f >/dev/null
  echo "Despliegue OK: api=$NEW_API web=$NEW_WEB"
  exit 0
fi

# Revertir solo el servicio desplegado, al tag anterior si existe.
echo "Healthcheck falló; revirtiendo ${MODE} (api=${OLD_API:-ninguno} web=${OLD_WEB:-ninguno})" >&2
if [ "$MODE" = api ] && [ -n "$OLD_API" ]; then
  COMPOSE_PROFILES=api API_TAG=$OLD_API WEB_TAG=${OLD_WEB:-latest} \
    docker compose up -d --remove-orphans
elif [ "$MODE" = web ] && [ -n "$OLD_WEB" ]; then
  API_TAG=${OLD_API:-latest} WEB_TAG=$OLD_WEB \
    docker compose up -d --remove-orphans
fi
exit 1
