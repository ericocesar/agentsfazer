#!/usr/bin/env bash
# file: scripts/deployportainer.sh

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

usage() {
  cat <<EOF
Uso:
  ./scripts/deployportainer.sh prod [STACK_NAME]
  ./scripts/deployportainer.sh <IMAGE_TAG> dev [STACK_NAME]

Exemplos:
  ./scripts/deployportainer.sh sha-1bdc343 dev
  ./scripts/deployportainer.sh prod
  ./scripts/deployportainer.sh prod consigcrm

Arquivos obrigatórios:
  dev:
    $REPO_ROOT/.github/infra/stack-dev.yml
    $REPO_ROOT/.github/infra/portainer.dev.env
    $REPO_ROOT/.github/infra/stack-dev.env (opcional — envs do app)

  prod:
    $REPO_ROOT/.github/infra/stack-prod.yml
    $REPO_ROOT/.github/infra/.env.deploy.prod (conexão e variáveis da stack)
    $REPO_ROOT/.github/infra/.last-ghcr-image (gerado pelo build-and-push-ghcr.sh)

Formato do arquivo portainer.*.env:
  PORTAINER_URL=https://portainer.exemplo.com
  PORTAINER_API_KEY=seu_token
  PORTAINER_ENDPOINT_ID=1

Formato do arquivo stack-*.env:
  PUBLIC_URL=https://app.exemplo.com
  JWT_SECRET=segredo
  DATABASE_URL=postgres://...

Formato esperado no compose:
  image: ghcr.io/ericocesar/agents:\${IMAGE_TAG}

Dependências:
  curl
  jq
  python3
EOF
}

log() {
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

fail() {
  echo "Erro: $*" >&2
  exit 1
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "comando obrigatório não encontrado: $1"
}

http_json() {
  local method="$1"
  local url="$2"
  local payload="${3:-}"

  if [ -n "$payload" ]; then
    printf '%s' "$payload" | curl -sS -w '\n%{http_code}' \
      -X "$method" \
      -H "X-API-Key: $PORTAINER_API_KEY" \
      -H "Content-Type: application/json" \
      --data-binary @- \
      "$url"
  else
    curl -sS -w '\n%{http_code}' \
      -X "$method" \
      -H "X-API-Key: $PORTAINER_API_KEY" \
      "$url"
  fi
}

parse_http_response() {
  local raw="$1"
  HTTP_CODE="$(printf '%s\n' "$raw" | tail -n1)"
  RESPONSE_BODY="$(printf '%s\n' "$raw" | sed '$d')"
}

select_environment() {
  local env_name="$1"

  case "$env_name" in
    dev)
      STACK_FILE="$REPO_ROOT/.github/infra/stack-dev.yml"
      ENV_FILE="$REPO_ROOT/.github/infra/portainer.dev.env"
      STACK_ENV_FILE="$REPO_ROOT/.github/infra/stack-dev.env"
      ;;
    prod)
      STACK_FILE="$REPO_ROOT/.github/infra/stack-prod.yml"
      ENV_FILE="$REPO_ROOT/.github/infra/.env.deploy.prod"
      STACK_ENV_FILE="$ENV_FILE"
      ;;
    *)
      fail "ambiente inválido: '$env_name'. Use 'dev' ou 'prod'"
      ;;
  esac
}

validate_required_files() {
  if [ ! -f "$STACK_FILE" ]; then
    cat >&2 <<EOF
Erro: arquivo da stack não encontrado.

Ambiente: $ENVIRONMENT
Caminho esperado: $STACK_FILE

Salve o compose da stack exatamente nesse caminho e execute novamente.
EOF
    exit 1
  fi

  if [ ! -f "$ENV_FILE" ]; then
    cat >&2 <<EOF
Erro: arquivo de variáveis não encontrado.

Ambiente: $ENVIRONMENT
Caminho esperado: $ENV_FILE

Salve as variáveis do Portainer exatamente nesse caminho e execute novamente.

Exemplo:
PORTAINER_URL=https://portainer.exemplo.com
PORTAINER_API_KEY=seu_token
PORTAINER_ENDPOINT_ID=1
EOF
    exit 1
  fi
}

load_env_file() {
  [ -f "$ENV_FILE" ] || fail "arquivo .env não encontrado: $ENV_FILE"

  local env_json="$1"
  PORTAINER_URL="$(jq -r '.[] | select(.name == "PORTAINER_URL").value' <<< "$env_json")"
  PORTAINER_API_KEY="$(jq -r '.[] | select(.name == "PORTAINER_API_KEY").value' <<< "$env_json")"
  PORTAINER_ENDPOINT_ID="$(jq -r '.[] | select(.name == "PORTAINER_ENDPOINT_ID").value' <<< "$env_json")"

  [ -n "${PORTAINER_URL:-}" ] || fail "PORTAINER_URL não definido em $ENV_FILE"
  [ -n "${PORTAINER_API_KEY:-}" ] || fail "PORTAINER_API_KEY não definido em $ENV_FILE"
  [[ "$PORTAINER_ENDPOINT_ID" =~ ^[1-9][0-9]*$ ]] || fail "PORTAINER_ENDPOINT_ID inválido em $ENV_FILE"
}

validate_image_tag() {
  local image_tag="$1"
  [[ "$image_tag" =~ ^[A-Za-z0-9._-]+$ ]] || {
    fail "IMAGE_TAG inválida: '$image_tag'"
  }
}

extract_stack_name_from_compose() {
  local stack_file="$1"

  STACK_FILE_TO_PARSE="$stack_file" python3 - <<'PY'
import os
import re
from pathlib import Path

content = Path(os.environ["STACK_FILE_TO_PARSE"]).read_text(encoding="utf-8")

match = re.search(r'^\s*image:\s*([^\s#]+)', content, re.MULTILINE)
if not match:
    print("", end="")
    raise SystemExit(0)

image_ref = match.group(1).strip()
image_ref = image_ref.split("@", 1)[0]
image_ref = image_ref.split(":", 1)[0]
stack_name = image_ref.rsplit("/", 1)[-1].strip()

print(stack_name, end="")
PY
}

render_stack_content() {
  local stack_file="$1"
  local image_tag="$2"

  grep -q '\${IMAGE_TAG}' "$stack_file" || {
    fail "o arquivo $stack_file deve conter \${IMAGE_TAG} em pelo menos uma linha image:"
  }

  IMAGE_TAG_VALUE="$image_tag" STACK_FILE_RENDER="$stack_file" python3 - <<'PY'
import os
from pathlib import Path

stack_file = Path(os.environ["STACK_FILE_RENDER"])
image_tag = os.environ["IMAGE_TAG_VALUE"]

content = stack_file.read_text(encoding="utf-8")
content = content.replace("${IMAGE_TAG}", image_tag)

print(content, end="")
PY
}

show_rendered_image_lines() {
  local rendered="$1"

  log "linhas image: renderizadas:"
  printf '%s\n' "$rendered" | awk '
    /^[[:space:]]*image:[[:space:]]*/ { print "  " $0 }
  '
}

get_swarm_id() {
  local raw
  local url="${PORTAINER_URL%/}/api/endpoints/${PORTAINER_ENDPOINT_ID}/docker/swarm"

  raw="$(http_json GET "$url")"
  parse_http_response "$raw"

  [ "$HTTP_CODE" -ge 200 ] && [ "$HTTP_CODE" -lt 300 ] || {
    fail "falha ao consultar Swarm no endpoint $PORTAINER_ENDPOINT_ID (HTTP $HTTP_CODE)"
  }

  local swarm_id
  swarm_id="$(printf '%s' "$RESPONSE_BODY" | jq -r '.ID // empty')"
  [ -n "$swarm_id" ] || fail "não foi possível obter o Swarm ID"

  printf '%s' "$swarm_id"
}

find_stack_id() {
  local stack_name="$1"
  local raw
  local url="${PORTAINER_URL%/}/api/stacks"

  raw="$(
    curl -sS -G -w '\n%{http_code}' \
      -H "X-API-Key: $PORTAINER_API_KEY" \
      --data-urlencode "filters={\"name\":\"${stack_name}\"}" \
      "$url"
  )"

  parse_http_response "$raw"

  [ "$HTTP_CODE" -ge 200 ] && [ "$HTTP_CODE" -lt 300 ] || {
    fail "falha ao listar stacks (HTTP $HTTP_CODE)"
  }

  jq -r --arg name "$stack_name" --arg endpoint "$PORTAINER_ENDPOINT_ID" '
    if type == "array" then
      [.[] | select(.Name == $name and (.EndpointId | tostring) == $endpoint)]
      | if length == 0 then empty
        elif length == 1 and (.[0].Id | type == "number") then .[0].Id
        else error("invalid stack match") end
    else error("invalid stack list") end
  ' <<< "$RESPONSE_BODY" 2>/dev/null || fail "resposta inesperada ao listar stacks"
}

read_saved_stack_envs() {
  local stack_id="$1"
  local stack_name="$2"
  local raw
  raw="$(http_json GET "${PORTAINER_URL%/}/api/stacks/${stack_id}")" || fail "falha ao consultar a stack no Portainer"
  parse_http_response "$raw"

  [ "$HTTP_CODE" -eq 200 ] || fail "falha ao consultar a stack '$stack_name' no Portainer (HTTP $HTTP_CODE)"
  # The update endpoint replaces the whole Env array, so read it from the target stack first.
  jq -ce --arg id "$stack_id" --arg name "$stack_name" --arg endpoint "$PORTAINER_ENDPOINT_ID" '
    select((.Id | tostring) == $id and .Name == $name and (.EndpointId | tostring) == $endpoint)
    | .Env | select(type == "array")
  ' <<< "$RESPONSE_BODY" 2>/dev/null || fail "variáveis da stack '$stack_name' indisponíveis no Portainer"
}

load_stack_envs_json() {
  # Converte stack-*.env em JSON array para o campo "env" da API do Portainer.
  # Retorna "[]" se o arquivo não existir.
  local env_file="$1"
  if [ ! -f "$env_file" ]; then
    printf '[]'
    return
  fi

  python3 - "$env_file" <<'PY' || fail "falha ao ler o arquivo $env_file"
import json
import re
import sys
from pathlib import Path

envs = []
for line in Path(sys.argv[1]).read_text(encoding='utf-8').splitlines():
    line = line.strip()
    if not line or line.startswith('#'):
        continue
    m = re.match(r'^([A-Za-z_][A-Za-z0-9_]*)=(.*)', line)
    if not m:
        continue
    key = m.group(1).strip()
    val = m.group(2).strip()
    if len(val) >= 2 and val[0] == val[-1] and val[0] in ('"', "'"):
        val = val[1:-1]
    envs.append({'name': key, 'value': val})

print(json.dumps(envs, ensure_ascii=False))
PY
}

prepare_production_envs() {
  local stack_envs_json="$1"
  local source="$2"
  local missing
  missing="$(jq -r '
    if type != "array"
       or any(.[]; (.name | type != "string" or length == 0) or (.value | type != "string"))
       or (map(.name) | unique | length) != length
    then error("invalid environment") else . end
    | (map({key: .name, value: .value}) | from_entries) as $env
    | ["PUBLIC_URL", "JWT_SECRET", "ENCRYPTION_KEY", "POSTGRES_USER", "POSTGRES_PASSWORD"]
    | map(select(($env[.] // "") | test("\\S") | not))
    | join(", ")
  ' <<< "$stack_envs_json" 2>/dev/null)" || fail "variáveis inválidas em $source"
  [ -z "$missing" ] || fail "variáveis obrigatórias ausentes ou vazias em $source: $missing"

  jq -c '
    if any(.[]; .name == "CORS_ORIGIN" and .value != "") then .
    else
      (.[] | select(.name == "PUBLIC_URL").value) as $public_url
      | map(select(.name != "CORS_ORIGIN"))
      + [{name: "CORS_ORIGIN", value: $public_url}]
    end
  ' <<< "$stack_envs_json"
}

create_stack() {
  local stack_name="$1"
  local stack_content="$2"
  local swarm_id="$3"
  local stack_envs_json="$4"

  local payload
  payload="$(
    jq \
      --arg name "$stack_name" \
      --arg content "$stack_content" \
      --arg swarm_id "$swarm_id" \
      '{
        name: $name,
        stackFileContent: $content,
        swarmID: $swarm_id,
        env: .,
        fromAppTemplate: false
      }' <<< "$stack_envs_json"
  )"

  local raw
  local url="${PORTAINER_URL%/}/api/stacks/create/swarm/string?endpointId=${PORTAINER_ENDPOINT_ID}"

  raw="$(http_json POST "$url" "$payload")"
  parse_http_response "$raw"

  [ "$HTTP_CODE" -ge 200 ] && [ "$HTTP_CODE" -lt 300 ] || {
    fail "erro ao criar stack '$stack_name' (HTTP $HTTP_CODE)"
  }

  log "stack criada com sucesso: $stack_name"
}

update_stack() {
  local stack_id="$1"
  local stack_name="$2"
  local stack_content="$3"
  local stack_envs_json="$4"

  local payload
  payload="$(
    jq \
      --arg content "$stack_content" \
      '{
        stackFileContent: $content,
        env: .,
        prune: true,
        pullImage: true
      }' <<< "$stack_envs_json"
  )"

  local raw
  local url="${PORTAINER_URL%/}/api/stacks/${stack_id}?endpointId=${PORTAINER_ENDPOINT_ID}"

  raw="$(http_json PUT "$url" "$payload")"
  parse_http_response "$raw"

  [ "$HTTP_CODE" -ge 200 ] && [ "$HTTP_CODE" -lt 300 ] || {
    fail "erro ao atualizar stack '$stack_name' (HTTP $HTTP_CODE)"
  }

  log "stack atualizada com sucesso: $stack_name (ID ${stack_id})"
}

main() {
  require_cmd curl
  require_cmd jq
  require_cmd python3

  local image_tag stack_name published_image
  if [ "${1:-}" = prod ] && [ $# -le 2 ]; then
    ENVIRONMENT=prod
    stack_name="${2:-}"
    local image_file="$REPO_ROOT/.github/infra/.last-ghcr-image"
    [ -s "$image_file" ] || fail "imagem publicada não encontrada em $image_file. Execute build-and-push-ghcr.sh."
    published_image="$(cat "$image_file")"
    image_tag="${published_image##*:}"
  elif [ "${2:-}" = dev ] && [ $# -le 3 ]; then
    ENVIRONMENT=dev
    image_tag="$1"
    stack_name="${3:-}"
  else
    usage
    exit 1
  fi

  validate_image_tag "$image_tag"
  select_environment "$ENVIRONMENT"
  validate_required_files
  local connection_env
  connection_env="$(load_stack_envs_json "$ENV_FILE")"
  load_env_file "$connection_env"

  if [ -z "$stack_name" ]; then
    stack_name="$(extract_stack_name_from_compose "$STACK_FILE")"
    [ -n "$stack_name" ] || fail "não foi possível descobrir o nome da stack pelo image: do arquivo $STACK_FILE"
  fi

  local stack_content
  stack_content="$(render_stack_content "$STACK_FILE" "$image_tag")"

  if [ "$ENVIRONMENT" = prod ]; then
    local stack_image
    stack_image="$(awk '$1 == "image:" { print $2; exit }' <<< "$stack_content")"
    [ "$published_image" = "$stack_image" ] || fail "a imagem publicada não corresponde à imagem da stack de produção"
  fi

  log "repo root: $REPO_ROOT"
  log "ambiente: $ENVIRONMENT"
  log "stack: $stack_name"
  log "image tag: $image_tag"
  log "arquivo stack: $STACK_FILE"
  log "arquivo portainer env: $ENV_FILE"
  log "portainer: $PORTAINER_URL"
  log "endpoint: $PORTAINER_ENDPOINT_ID"

  show_rendered_image_lines "$stack_content"

  local stack_id
  stack_id="$(find_stack_id "$stack_name")"

  local stack_envs_json
  if [ "$ENVIRONMENT" = prod ]; then
    local saved_env='[]'
    stack_envs_json="$(jq -c 'map(select(.name | startswith("PORTAINER_") | not))' <<< "$connection_env")"
    stack_envs_json="$(prepare_production_envs "$stack_envs_json" "$STACK_ENV_FILE")"
    if [ -n "$stack_id" ]; then
      saved_env="$(read_saved_stack_envs "$stack_id" "$stack_name")"
    fi
    # Portainer replaces its Env array on update. Keep entries the file does not manage.
    stack_envs_json="$(jq -c --slurp '
      (.[0] + .[1])
      | reduce .[] as $entry ({}; .[$entry.name] = $entry)
      | [.[] | select(.name | startswith("PORTAINER_") | not)]
    ' <<< "$saved_env
$stack_envs_json")"
  else
    stack_envs_json="$(load_stack_envs_json "$STACK_ENV_FILE")"
  fi
  log "origem das variáveis da stack: $STACK_ENV_FILE"

  log "envs do app: $(jq 'length' <<< "$stack_envs_json")"

  if [ -n "$stack_id" ]; then
    log "stack encontrada, iniciando atualização"
    update_stack "$stack_id" "$stack_name" "$stack_content" "$stack_envs_json"
  else
    log "stack não encontrada, iniciando criação"
    local swarm_id
    swarm_id="$(get_swarm_id)"
    log "swarm ID: $swarm_id"
    create_stack "$stack_name" "$stack_content" "$swarm_id" "$stack_envs_json"
  fi
}

main "$@"
