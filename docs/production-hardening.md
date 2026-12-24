# Frontend production migration

Before deploying, create the dedicated internal network on the target host:
`docker network create --internal infra_frontend_edge`.
Verify its Internal property is true. Deploy core and app together using the
new fullstack production image (never the old dev-server image). The upstream
port remains 5173. Rotate all previously exposed credentials before restoring
public access. Preserve the compromised container separately before recreation.
Local development can use a separately built Dockerfile.dev image via
VICTUS_FRONTEND_IMAGE; the production image uses same-origin API and auth.
