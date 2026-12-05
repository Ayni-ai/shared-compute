#!/usr/bin/env bash
# Deploy a coordinator image to the e2-micro VM (project ayni1-507216, us-east1-c).
#   infra/gcp/vm/deploy-vm.sh [image-tag]   # default: current git short sha (must exist in Artifact Registry)
# Build first:
#   gcloud builds submit --config infra/gcp/cloudbuild.yaml --substitutions=_TAG=$(git rev-parse --short HEAD) .
# The container reads /etc/ayni/app.env on the VM (root-only; values come from Secret Manager,
# with SC_DATABASE_URL pointing at the local ayni-pg container). Providers drop and reconnect
# on their own backoff loop while the container restarts (a few seconds).
set -euo pipefail
cd "$(dirname "$0")/../../.."
P="${GCP_PROJECT:-ayni1-507216}"; Z="${GCP_ZONE:-us-east1-c}"; VM="${GCP_VM:-ayni-vm}"
TAG="${1:-$(git rev-parse --short HEAD)}"
IMG="us-east1-docker.pkg.dev/$P/ayni/coordinator:$TAG"
gcloud compute ssh "$VM" --project="$P" --zone="$Z" --quiet --command "set -e
sudo docker pull -q '$IMG'
sudo docker rm -f ayni-coordinator >/dev/null 2>&1 || true
sudo docker run -d --name ayni-coordinator --restart always --network ayni \
  -p 127.0.0.1:8080:8080 --memory 450m --env-file /etc/ayni/app.env '$IMG' >/dev/null
sleep 10
sudo docker ps --filter name=ayni-coordinator --format '{{.Names}} {{.Status}}'
curl -fsS http://127.0.0.1:8080/healthz; echo"
