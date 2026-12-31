---
id: victus-infra-deployment-operations
title: Deployment Operations
status: active
updated_at: 2026-05-27
owners:
  - CarlosGebard/victus-infra
---

# Deployment Operations

## Purpose

This runbook describes production deployment through GitHub Actions, Infisical,
Tailscale, SSH, and Docker Compose.

## Primary Workflow

Production deploys use the full sequential workflow:

```text
.github/workflows/deploy-all.yml
```

The workflow deploys stacks in order:

```text
observability -> core -> llm
                    \-> wiki
```

The `observability` stack is deployed first so monitoring is available before
the core stack is rolled out. The `llm` and `wiki` stacks are deployed after
core so the shared Docker network and edge routing are already present.

Internal job order:

```text
validate -> deploy -> notify
```

Inside the `deploy` job, Ansible runs stack playbooks in dependency order:

```text
preflight.yml -> deploy-observability.yml -> deploy.yml -> deploy-llm.yml -> deploy-wiki.yml -> review.yml
```

## Trigger

Manual:

```text
GitHub Actions -> Deploy All Stacks -> Run workflow
```

Manual input:

```text
git_ref    branch, tag, or commit to deploy
```

## Secret Source

Production secrets come from Infisical through GitHub OIDC. Secrets are not
stored in git or GitHub repository secrets.

The deploy workflow reads scoped Infisical paths:

```text
/Hetzner-Server/global     host access and shared deploy secrets
/Hetzner-Server/core       core stack runtime secrets
/Hetzner-Server/llm        LiteLLM runtime secrets
/Hetzner-Server/api-keys   provider API keys named KEY_*
```

Required secrets are listed in [security.md](security.md).

The deployment workflow pulls secrets from Infisical, validates host readiness
with Ansible, materializes stack runtime files in the runner, and passes those
files to repository-owned Ansible playbooks. Ansible is the deployment source of
truth for copying Compose files, staging runtime secrets, managing firewall
rules, rendering NGINX config, obtaining TLS certificates, and running Docker
Compose in dependency order.

## Validation

The full sequential workflow validates:

- required secrets are present.
- Ansible playbook syntax is valid.
- Docker Compose configuration is valid.
- SSH connectivity works.
- target host has Docker and Compose available.

## Runtime Files

Workflows materialize temporary runtime files and copy them into the server
runtime layout over SSH.

Expected production locations:

```text
/srv/apps/
/srv/data/
/srv/logs/
/srv/secrets/runtime/
/srv/backups/
```

## Post-Deployment Verification

The workflow verifies expected containers are running, including:

```text
nginx-private
nginx-public
seaweedfs
loki
prometheus
llm-postgres
litellm
wiki
wiki-database
```

LLM service endpoints:

```text
LiteLLM    http://litellm.victus.io
Phoenix    http://phoenix.victus.io
MCP        http://mcp.victus.io
Postgres   internal Docker network only
```

The `llm` deploy does not publish LiteLLM ports directly. Private NGINX binds
to `TAILSCALE_IPV4` and proxies LiteLLM, Phoenix, and MCP over
`infra_shared_backend`.

Wiki.js is published through `nginx-public` and proxies to `wiki:3000` over
`infra_shared_backend`. The public hostname is:

```text
https://wiki.victus.fit
```

Wiki.js reuses `/srv/secrets/runtime/wiki.env` and
`/srv/data/wiki/postgres`; those values are intentionally not materialized from
CI. Verify the file exists before its first deployment.

If `nginx-private` also binds port `80`, `sync-core-dns.sh` derives
`NGINX_PUBLIC_BIND_IP` from the VPS public route so public and private NGINX do
not compete for the same host socket. Override `NGINX_PUBLIC_BIND_IP` in
`CORE_RUNTIME_ENV` only when the host has multiple public IPv4 addresses.

## LiteLLM Runtime Deployments

LiteLLM deployments are defined in Infisical through `LITELLM_DEPLOYMENTS_JSON`.
Each entry references a provider key by env var name:

```json
[
  {
    "model_name": "gemini-flash-lite",
    "model": "gemini/gemini-3.1-flash-lite",
    "api_key_env": "KEY_GEMINI_FLASH_LITE_01",
    "rpm": 15,
    "tpm": 100000
  }
]
```

To add a Gemini key:

1. Add `KEY_GEMINI_FLASH_LITE_NN` in Infisical under `/Hetzner-Server/api-keys`.
2. Add one deployment object referencing that env var.
3. Rerun the deploy workflow.

To change limits, edit `rpm` or `tpm` in `LITELLM_DEPLOYMENTS_JSON` and rerun
the deploy workflow. Ansible regenerates:

```text
/srv/apps/llm/litellm/config.yaml
```

LiteLLM uses `simple-shuffle` routing, so multiple entries with the same
`model_name` balance/fail over across deployments.

Validate through the private endpoint:

```bash
curl http://litellm.victus.io/v1/models \
  -H "Authorization: Bearer <LITELLM_VIRTUAL_KEY>"
```

For request traces, connect through Tailscale and inspect
`http://phoenix.victus.io`.

Validate the private MCP edge after the app stack is healthy:

```bash
curl --fail http://mcp.victus.io/health
```

Manual inspection:

```bash
ssh carlos@<PROD_HOST> "docker ps --all"
```

## GitHub CLI Monitoring

```bash
gh run list --workflow=deploy-all.yml
gh run view <run-id> --log
```

## Apt Lock Handling

The core deploy installs `certbot` through apt before requesting TLS
certificates. If the VPS is running `apt-daily`, `apt-daily-upgrade`,
`unattended-upgrades`, or another package operation, Ansible waits for apt/dpkg
locks to clear before continuing.

Do not remove apt lock files manually. If the workflow repeatedly fails while
waiting for locks, inspect the host package jobs instead:

```bash
ssh carlos@<PROD_HOST> "sudo fuser -v /var/lib/apt/lists/lock /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock || true"
ssh carlos@<PROD_HOST> "systemctl status apt-daily.service apt-daily-upgrade.service unattended-upgrades --no-pager"
```

## Rollback Expectation

Prefer redeploying a known-good git ref through the deployment workflow.

Manual rollback on the host should be treated as an emergency operation and
followed by a repository-backed deployment to restore source-of-truth
alignment.

### Optional OpenRouter portfolio mode

The agent supports OpenRouter directly without a proxy container. LiteLLM remains the default outside production unless explicitly selected otherwise.

Store `OPENROUTER_API_KEY` in Infisical at `/Hetzner-Server/app`. The nonsecret production settings may be maintained as GitHub Actions variables on the `production` environment (and take precedence over Infisical):

- `VICTUS_LLM_PROVIDER=openrouter`
- `OPENROUTER_API_KEY`: dedicated inference-only key with USD 3 total spending
  limit and no periodic reset (never commit the value).
- `OPENROUTER_MODEL=deepseek/deepseek-v4.1-flash-1214`
- `OPENROUTER_FALLBACK_MODEL=google/gemini-3.1-flash-lite`

Set `VICTUS_AGENT_IMAGE=ghcr.io/victus-fit/victus-agent:v1.0.2` (or a later verified release). The isolated `deploy_openrouter_only` workflow dispatch checks budget, recreates only agent-chat and agent-mcp, and rolls back on failure. It preserves a root-only backup and does not stop LiteLLM. Test the agent and
portfolio demo before stopping the legacy gateway. If the key is missing or
spent, the agent must fail closed rather than fall back to another account.
The key is masked from the backend, RAG, and one-off database containers by
explicit Compose environment overrides. A previous compromise requires a clean
and verified host before installing new credentials.

The legacy deployment remains available for rollback. Do not delete the LLM
PostgreSQL volume; after a verified cutover, stop the legacy services and
set `VICTUS_LEGACY_LLM_ENABLED=false` in the GitHub production environment (or Infisical app settings if no override exists) to skip LLM
deploy and review. Keep its credentials for rollback while the old stack is retained.
The default is true; setting false does not itself stop a running container.
