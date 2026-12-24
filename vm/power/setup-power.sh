#!/usr/bin/env bash
# One-time setup, run in Google Cloud Shell, with zr-lucid and zr-bridge both running:
#   curl -fsSL https://raw.githubusercontent.com/Officialsamereye/zakirose-archive/main/vm/power/setup-power.sh | bash
# Sets up "zr-power", a tiny Google Cloud function that can only start, stop and report on zr-lucid and zr-bridge.
# The servers call it to turn themselves off when idle; the Mac app calls it to turn them on when projects
# land in a drop folder, or when you press On. Also adds a $25/month budget alert. Nothing is deleted.
set -euo pipefail
PROJECT="${PROJECT:-$(gcloud config get-value project 2>/dev/null)}"
ZONE="${ZONE:-us-west1-b}"; REGION="${ZONE%-*}"; VMS="zr-lucid,zr-bridge"
RAW="https://raw.githubusercontent.com/Officialsamereye/zakirose-archive/main/vm/power"
say() { echo "› $*"; }
[ -n "$PROJECT" ] || { echo "No Google Cloud project selected. Pick it at the top of the console and run this again."; exit 1; }
say "Project $PROJECT, zone $ZONE"
for v in zr-lucid zr-bridge; do
  S=$(gcloud compute instances describe "$v" --zone "$ZONE" --project "$PROJECT" --format='value(status)' 2>/dev/null || echo MISSING)
  [ "$S" = RUNNING ] || { echo "$v is $S. Start it (Compute Engine → VM instances) and run this again."; exit 1; }
done
say "Turning on the Google services the function needs (first time takes a minute)"
gcloud services enable cloudfunctions.googleapis.com run.googleapis.com cloudbuild.googleapis.com \
  artifactregistry.googleapis.com compute.googleapis.com billingbudgets.googleapis.com --project "$PROJECT" >/dev/null
NUM=$(gcloud projects describe "$PROJECT" --format='value(projectNumber)')
SA="zr-power@$PROJECT.iam.gserviceaccount.com"
gcloud iam service-accounts describe "$SA" --project "$PROJECT" >/dev/null 2>&1 || \
  gcloud iam service-accounts create zr-power --display-name "Zaki Rose Archive server power" --project "$PROJECT" >/dev/null
say "Letting the function start and stop servers (and nothing else)"
gcloud projects add-iam-policy-binding "$PROJECT" --member "serviceAccount:$SA" --role roles/compute.instanceAdmin.v1 --condition=None >/dev/null
gcloud projects add-iam-policy-binding "$PROJECT" --member "serviceAccount:$NUM-compute@developer.gserviceaccount.com" --role roles/cloudbuild.builds.builder --condition=None >/dev/null 2>&1 || true
TOKEN=$(openssl rand -hex 32)
D=$(mktemp -d); curl -fsSL "$RAW/main.py" -o "$D/main.py"; curl -fsSL "$RAW/requirements.txt" -o "$D/requirements.txt"
printf 'PROJECT: "%s"\nZONE: "%s"\nVMS: "%s"\nTOKEN: "%s"\n' "$PROJECT" "$ZONE" "$VMS" "$TOKEN" > "$D/env.yaml"
say "Deploying zr-power (takes 2-4 minutes)"
gcloud functions deploy zr-power --gen2 --runtime python312 --region "$REGION" --source "$D" --entry-point power \
  --trigger-http --allow-unauthenticated --service-account "$SA" --memory 256Mi --max-instances 2 \
  --env-vars-file "$D/env.yaml" --project "$PROJECT" --quiet >/dev/null
URL=$(gcloud functions describe zr-power --gen2 --region "$REGION" --project "$PROJECT" --format='value(serviceConfig.uri)')
say "Testing it"
curl -fsS -H "X-ZR-Token: $TOKEN" "$URL?action=status"; echo
say "Giving both servers the on/off switch"
ENV=$(printf 'POWER_URL="%s"\nPOWER_TOKEN="%s"\n' "$URL" "$TOKEN")
for v in zr-lucid zr-bridge; do
  printf '%s\n' "$ENV" | gcloud compute ssh "$v" --zone "$ZONE" --project "$PROJECT" --quiet \
    --command 'sudo mkdir -p /etc/zr && sudo install -m 600 /dev/stdin /etc/zr/power.env && echo "  $(hostname): ready"'
done
say "Telling the Mac app where the switch is (private file in your Google Drive)"
printf '{"url":"%s","token":"%s","zone":"%s","servers":["zr-lucid","zr-bridge"]}\n' "$URL" "$TOKEN" "$ZONE" | \
  gcloud compute ssh zr-lucid --zone "$ZONE" --project "$PROJECT" --quiet \
    --command 'sudo env RCLONE_CONFIG=/etc/zr/rclone.conf rclone rcat "GoogleDrive:ZR Archive/_Archive Reports/Cloud status/_power.json" && echo "  saved"'
say "Adding a \$25/month budget alert"
BA=$(gcloud billing projects describe "$PROJECT" --format='value(billingAccountName)' 2>/dev/null | sed 's#billingAccounts/##')
if [ -n "$BA" ] && ! gcloud billing budgets list --billing-account "$BA" --format='value(displayName)' 2>/dev/null | grep -qx "ZR Archive servers"; then
  gcloud billing budgets create --billing-account "$BA" --display-name "ZR Archive servers" --budget-amount 25USD \
    --filter-projects "projects/$PROJECT" --threshold-rule percent=0.5 --threshold-rule percent=0.9 --threshold-rule percent=1.0 >/dev/null \
    && echo "  emails go to the billing account's admins at 50%, 90% and 100%" || echo "  couldn't add it; add one under Billing → Budgets & alerts"
else echo "  already there (or no billing access from here)"; fi
rm -rf "$D"
echo; echo "✓ Done. The servers turn themselves off after an idle hour and the Mac app turns them on when needed."
