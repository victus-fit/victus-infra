# Frontend production migration

Before deploying, create the dedicated internal network on the target host:
`docker network create --internal infra_frontend_edge`.
Verify its Internal property is true. Deploy core and app together using the
new fullstack production image (never the old dev-server image). The upstream
port remains 5173. Rotate all previously exposed credentials before restoring
public access. Preserve the compromised container separately before recreation.
Local development can use a separately built Dockerfile.dev image via
VICTUS_FRONTEND_IMAGE; the production image uses same-origin API and auth.

## Incident recovery
Production pins the verified v1.0.5 image by digest in compose.prod.yml.
Update this pin when promoting a later verified image. The previous container
victus-frontend is forensic evidence: keep it stopped and never run
`docker compose down --remove-orphans` or prune stopped containers until the
incident owner approves disposal. The replacement is frontend-static, with
network alias frontend; the public proxy config does not need a port change.
The legacy Infisical image tag is overridden by the production digest; no
credentials are changed by this migration.
