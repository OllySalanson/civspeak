#!/usr/bin/env bash
# Civspeak's answer service on Google Cloud Run (src/civspeak/answer_service.py).
#
#   service/deploy.sh setup   once: Firestore, its expiry policies, the service account, the image repository
#   service/deploy.sh key     store (or replace) the key from ~/.config/civspeak/answer-service-key as a secret
#   service/deploy.sh limits DAILY IP_DAILY CAP_USD
#                             set the limits: questions a day per install, per internet address, and the
#                             hard monthly cap in dollars. They live only in the service's settings,
#                             never in this repository.
#   service/deploy.sh         build the image and deploy it (the limits and raised IDs are kept)
#   service/deploy.sh raise CS-XXXX-XXXX-XXXX N
#                             give one install a higher daily limit (no code change, no rebuild)
#
# Run from the repository root. The key is never printed: it goes to Secret Manager on standard input.
set -euo pipefail

PROJECT=pixelreel-515501
REGION=europe-west1
SERVICE=civspeak-answers
ACCOUNT="$SERVICE@$PROJECT.iam.gserviceaccount.com"
DATABASE="(default)"
SECRET=civspeak-answer-key
REPOSITORY=civspeak
IMAGE="$REGION-docker.pkg.dev/$PROJECT/$REPOSITORY/$SERVICE"
KEY_FILE="$HOME/.config/civspeak/answer-service-key"

g() { gcloud --project "$PROJECT" --quiet "$@"; }

setup() {
  g services enable firestore.googleapis.com run.googleapis.com secretmanager.googleapis.com \
    artifactregistry.googleapis.com cloudbuild.googleapis.com
  g firestore databases describe --database="$DATABASE" >/dev/null 2>&1 ||
    g firestore databases create --database="$DATABASE" --location="$REGION" --type=firestore-native
  # Daily counters carry an `expires` time; Firestore deletes them after it.
  for group in civspeak_installs civspeak_addresses; do
    g firestore fields ttls update expires --collection-group="$group" --enable-ttl --async
  done
  g iam service-accounts describe "$ACCOUNT" >/dev/null 2>&1 ||
    g iam service-accounts create "$SERVICE" --display-name="Civspeak answer service"
  own_database_only
  g artifacts repositories describe "$REPOSITORY" --location="$REGION" >/dev/null 2>&1 ||
    g artifacts repositories create "$REPOSITORY" --location="$REGION" --repository-format=docker
}

# The project holds other databases, so the service may use its own and no other. Adding that rule does
# not take away a rule for the whole project, which this script used to give, so that one is removed.
own_database_only() {
  local member="serviceAccount:$ACCOUNT" role=roles/datastore.user whole_project
  g projects add-iam-policy-binding "$PROJECT" --member="$member" --role="$role" \
    --condition="expression=resource.name==\"projects/$PROJECT/databases/$DATABASE\",title=civspeak-database-only" \
    >/dev/null
  whole_project=$(g projects get-iam-policy "$PROJECT" --flatten="bindings[].members" --format="value(bindings.role)" \
    --filter="bindings.role=$role AND bindings.members=$member AND NOT bindings.condition:*" | tr -d '\r')
  if [ -n "$whole_project" ]; then
    g projects remove-iam-policy-binding "$PROJECT" --member="$member" --role="$role" --condition=None >/dev/null
  fi
}

key() {
  [ -s "$KEY_FILE" ] || { echo "No key at $KEY_FILE" >&2; exit 1; }
  if g secrets describe "$SECRET" >/dev/null 2>&1; then
    tr -d '\r\n' <"$KEY_FILE" | g secrets versions add "$SECRET" --data-file=- >/dev/null
  else
    tr -d '\r\n' <"$KEY_FILE" | g secrets create "$SECRET" --replication-policy=automatic --data-file=- >/dev/null
  fi
  g secrets add-iam-policy-binding "$SECRET" --member="serviceAccount:$ACCOUNT" \
    --role=roles/secretmanager.secretAccessor >/dev/null
  echo "The key is stored as the secret $SECRET."
}

deploy() {
  local tag
  tag="$IMAGE:$(git rev-parse --short=12 HEAD)$(git diff --quiet HEAD -- src service pyproject.toml || echo -dirty)"
  g builds submit --region="$REGION" --config=service/cloudbuild.yaml --substitutions="_IMAGE=$tag" .
  g run deploy "$SERVICE" --region="$REGION" --image="$tag" --service-account="$ACCOUNT" \
    --allow-unauthenticated --set-secrets="CIVSPEAK_SERVICE_KEY=$SECRET:latest" \
    --cpu=1 --memory=512Mi --concurrency=40 --min-instances=0 --max-instances=3 --timeout=120
  g run services describe "$SERVICE" --region="$REGION" --format="value(status.url)"
}

limits() {
  local daily="${1:?questions a day per install}" ip="${2:?questions a day per internet address}"
  local cap="${3:?the monthly cap in dollars}"
  g run services update "$SERVICE" --region="$REGION" --update-env-vars="CIVSPEAK_DAILY_QUESTIONS=$daily,CIVSPEAK_IP_DAILY_QUESTIONS=$ip,CIVSPEAK_MONTHLY_CAP_USD=$cap"
}

raise() {
  local install="${1:?the Civspeak ID}" limit="${2:?the new daily limit}" current
  current=$(g run services describe "$SERVICE" --region="$REGION" \
    --format="value(spec.template.spec.containers[0].env.filter(name=CIVSPEAK_RAISED).extract(value).flatten())" |
    tr -d '\r')
  # One ID=limit per install, separated by spaces (gcloud's lists use commas, so ^|^ sets another separator).
  local kept
  kept=$(tr ' ' '\n' <<<"$current" | grep -v "^${install}=" | grep . | tr '\n' ' ' || true)
  g run services update "$SERVICE" --region="$REGION" --update-env-vars="^|^CIVSPEAK_RAISED=${kept}${install}=${limit}"
}

case "${1:-deploy}" in
  setup) setup ;;
  key) key ;;
  deploy) deploy ;;
  limits) shift; limits "$@" ;;
  raise) shift; raise "$@" ;;
  *) echo "usage: service/deploy.sh [setup|key|deploy|limits DAILY IP_DAILY CAP_USD|raise ID LIMIT]" >&2; exit 2 ;;
esac
