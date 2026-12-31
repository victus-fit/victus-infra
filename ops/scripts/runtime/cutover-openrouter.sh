#!/usr/bin/env bash
# Production agent-only cutover. Receives the bounded key on stdin, never argv.
set -euo pipefail
umask 077
[[ $(id -u) == 0 ]]
new_compose=${1:?Missing staged compose}
IFS= read -r api_key
[[ "$api_key" == sk-or-v1-* && "$api_key" != *$'\r'* ]]
runtime=/srv/secrets/runtime/app.env
project_dir=/srv/apps/app
compose="$project_dir/compose.yml"
prod="$project_dir/compose.prod.yml"
project="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' victus-agent-chat)"
[[ -n "$project" && "$project" != '<no value>' ]]
image=ghcr.io/victus-fit/victus-agent:v1.0.2
backup="$(mktemp -d /srv/secrets/runtime/openrouter-rollback.XXXXXX)"
cp -p "$runtime" "$backup/app.env"
cp -p "$compose" "$backup/compose.yml"
staged="$(mktemp /srv/secrets/runtime/.app.env.openrouter.XXXXXX)"
trap 'rm -f "$staged"' EXIT
grep -Ev '^(OPENROUTER_API_KEY|OPENROUTER_MODEL|OPENROUTER_FALLBACK_MODEL|VICTUS_LLM_PROVIDER|VICTUS_AGENT_IMAGE)=' "$runtime" > "$staged"
printf '%s\n' "VICTUS_AGENT_IMAGE=$image" VICTUS_LLM_PROVIDER=openrouter OPENROUTER_MODEL=deepseek/deepseek-v4.1-flash-1214 OPENROUTER_FALLBACK_MODEL=google/gemini-3.1-flash-lite "OPENROUTER_API_KEY=$api_key" >> "$staged"
unset api_key
docker pull "$image"
dc() { docker compose --project-name "$project" --project-directory "$project_dir" --env-file "$runtime" -f "$compose" -f "$prod" "$@"; }
rollback() {
    trap - ERR
    echo 'Cutover failed; reverting agent settings and compose files' >&2
    install -m 0600 "$backup/app.env" "$runtime"
    install -m 0644 "$backup/compose.yml" "$compose"
    dc up -d --no-deps --wait --wait-timeout 150 agent-chat agent-mcp
    exit 1
}
trap rollback ERR
install -m 0644 "$new_compose" "$compose"
install -m 0600 "$staged" "$runtime"
dc config --quiet
dc up -d --no-deps --wait --wait-timeout 150 agent-chat agent-mcp
for service in victus-agent-chat victus-agent-mcp; do
  docker exec "$service" uv run --no-sync python -c 'from victus_platform.llm.factory import build_llm_client, llm_configured; from victus_platform.llm.openrouter_client import OpenRouterClient; assert llm_configured() and isinstance(build_llm_client(), OpenRouterClient); print("OpenRouter adapter selected")'
done
docker exec -i victus-agent-chat uv run --no-sync python - <<'SMOKE'
from victus_platform.llm.contracts import LLMRequest
from victus_platform.llm.factory import build_llm_client
response = build_llm_client().complete(LLMRequest(operation="portfolio_cutover_smoke", model="test", messages=[{"role":"user","content":"Reply only OK."}], max_tokens=12, temperature=0, redact_content=True))
assert response.text.strip()
print("Live agent inference verified")
SMOKE
trap - ERR
echo "Agent cutover complete; rollback saved; LiteLLM left running for acceptance"
