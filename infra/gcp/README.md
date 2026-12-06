# Ayni on Google Cloud — production runbook

Project **`ayni1-507216`**, region **`us-east1`**. Runs the coordinator (`api.ayni-ai.com`).
Web surfaces stay on Cloudflare Pages.

## Topology (since 2026-12-05: one always-free e2-micro VM)
The coordinator moved off Cloud Run to cut the bill from about $86/month to about $4/month.
A provider keeps `/ws/provider` open 24/7, so Cloud Run billed nonstop (min 1 instance,
about $44) and needed a load balancer (about $18) and Cloud Armor (about $13) in front.

| Piece | Resource | Notes |
|---|---|---|
| API host | Compute Engine `ayni-vm`, e2-micro, `us-east1-c`, Debian 12, 30 GB pd-standard, 1 GB swap | Google Cloud free tier (one e2-micro in us-east1/us-west1/us-central1) |
| Public IP | static `ayni-vm-ip` 35.227.24.150 | the main paid item, $0.005/h (about $3.65/month) |
| Edge | Cloudflare proxied `api.ayni-ai.com` → VM, SSL mode Full; Caddy on the VM (`vm/Caddyfile`) with a self-signed origin cert | firewall `ayni-vm-web-cloudflare` admits 80/443 from Cloudflare ranges only; replaces the LB + Cloud Armor |
| App | Docker container `ayni-coordinator` (`--restart always`, `--memory 450m`) on `127.0.0.1:8080` | same image as Cloud Run; env file `/etc/ayni/app.env` (root-only), rendered from Secret Manager |
| DB | Docker container `ayni-pg` (`postgres:17`), data in `/var/lib/ayni-pg` | user `ayni`, db `ayni_coordinator`; `SC_DATABASE_URL` → `ayni-pg:5432` on the `ayni` docker network |
| Backups | `vm/ayni-backup` nightly at 07:15 UTC → `gs://ayni1-507216-db-backups` (14-day lifecycle) | no disk snapshots: they are not in the free tier |
| Secrets / signing / images / identity | unchanged: Secret Manager, KMS `ayni/manifest-signer`, Artifact Registry, SA `ayni-coordinator@…` | the VM runs as the SA; it also holds `artifactregistry.reader` on the `ayni` repo and `storage.objectAdmin` on the backup bucket |

## Deploy (VM)
```bash
gcloud builds submit --config infra/gcp/cloudbuild.yaml --substitutions=_TAG=$(git rev-parse --short HEAD) .
infra/gcp/vm/deploy-vm.sh          # pulls that tag on ayni-vm and restarts the container
```
Changing a secret: add the version in Secret Manager, then update the same line in
`/etc/ayni/app.env` on the VM and rerun `deploy-vm.sh`.

## Restore the database
```bash
gcloud storage ls gs://ayni1-507216-db-backups/
gcloud compute ssh ayni-vm --zone us-east1-c --command 'sudo gcloud storage cp gs://ayni1-507216-db-backups/<file>.dump /tmp/r.dump && sudo docker exec -i ayni-pg pg_restore -U ayni -d ayni_coordinator --clean --if-exists --no-owner < /tmp/r.dump'
```
Moving back to Cloud SQL later: create an instance, `pg_restore` the latest dump into it,
and point `SC_DATABASE_URL` at it.

## Rollback to Cloud Run
On 2026-12-06 the load balancer, Cloud Armor policy, certificates and the LB static IP
(34.160.126.149) were deleted, and Cloud Run `ayni-coordinator` was scaled to min 0 with
ingress `internal`. Cloud SQL `ayni-pg` was deleted the same day; its last dump is
`gs://ayni1-507216-db-backups/cloudsql-before-delete-2026-12-06.dump`. Rolling back now means:
1. Create a Postgres instance Cloud Run can reach (for example a new Cloud SQL instance) and `pg_restore` the latest VM dump into it.
2. `gcloud run services update ayni-coordinator --region us-east1 --ingress all --min-instances 1`
3. Cloudflare: point `api` at Cloud Run, either through a new HTTPS load balancer with a new IP or a Cloud Run domain mapping.
4. Stop the VM container: `sudo docker stop ayni-coordinator`.

---

# Previous setup: Cloud Run (Sep to Dec 2026, kept for rollback)

## Topology (Cloud Run)

| Piece | Resource | Notes |
|---|---|---|
| API | Cloud Run `ayni-coordinator` | min 1 instance (provider WebSockets), session affinity, 3600 s timeout, `--no-cpu-throttling` |
| DB | Cloud SQL PG17 `ayni-pg` (deleted 2026-12-06) | **private IP only**, PITR + 7 daily backups, deletion protection, IAM auth flag on |
| Secrets | Secret Manager | one secret per `SC_*` value; the service account holds only `secretAccessor` |
| Signing key | Cloud KMS `ayni/manifest-signer` (EC_SIGN_ED25519) | private key never leaves KMS; SA holds `signerVerifier` |
| Images | Artifact Registry `us-east1-docker.pkg.dev/ayni1-507216/ayni/coordinator` | built by Cloud Build from `infra/gcp/cloudbuild.yaml` |
| Identity | SA `ayni-coordinator@…` | roles: cloudsql.client, secretmanager.secretAccessor, cloudkms.signerVerifier/viewer, logging.logWriter, monitoring.metricWriter |
| Edge | Cloud Armor policy + global HTTPS LB (serverless NEG) | WAF preconfigured rules + per-IP rate limit in front of Cloud Run |

## Deploy (Cloud Run, rollback only)
`deploy.sh` refuses to run unless `SC_DEPLOY_TARGET=cloudrun` is set.
```bash
gcloud builds submit --config infra/gcp/cloudbuild.yaml --substitutions=_TAG=$(git rev-parse --short HEAD) .
infra/gcp/deploy.sh            # deploys the image tagged with the current git sha
```
Secrets with no version yet are skipped by `deploy.sh`; add them and redeploy:
```bash
printf '%s' 'sk_live_…' | gcloud secrets versions add SC_STRIPE_SECRET_KEY --data-file=-
printf '%s' 'whsec_…'   | gcloud secrets versions add SC_STRIPE_WEBHOOK_SECRET --data-file=-
printf '%s' 'whsec_…'   | gcloud secrets versions add SC_STRIPE_CONNECT_WEBHOOK_SECRET --data-file=-
printf '%s' '…'         | gcloud secrets versions add SC_GITHUB_CLIENT_SECRET --data-file=-
printf '%s' 'sk-ant-…'  | gcloud secrets versions add SC_COUNCIL_MODEL_KEY --data-file=-   # optional
```

## Data migration (done once)
`pg_dump` runs *inside* the Fly DB machine (its operator password never leaves it),
the dump is fetched over `fly ssh sftp`, and restored through `cloud-sql-proxy` with a
temporary public IP that is removed right after. See `infra/gcp/migrate-db.sh`.

## Cutover
1. Deploy to Cloud Run; smoke `$(URL)/health` (Cloud Run intercepts the bare `/healthz` path), `/v1/manifest-key`, `/v1/council/roster`.
2. Point `api.ayni-ai.com` (Cloudflare DNS) at the load balancer IP; providers reconnect
   automatically (the daemon has a backoff loop). Node verify key changes: the KMS public
   key is served at `/v1/manifest-key` — providers on `SC_REQUIRE_MANIFEST=1` must switch
   `SC_MANIFEST_VERIFY_KEY` to `ayni-coordinator-kms-v1:<new key>`.
3. Stripe + GitHub OAuth callback URLs are unchanged (same hostname).
4. Scale Fly to zero after 24 h clean; destroy after the first weekly backup lands.

## Observability
Uptime check on `/health` with an alert policy; Cloud Run request/latency/5xx dashboard;
Data Access audit logs enabled for Secret Manager + KMS + Cloud SQL.
