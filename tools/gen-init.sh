#!/bin/bash
# Generate the standard cloud-init templates init/<app>.sh from init/_standard.sh.in.
# Run after editing the template or this table:  bash tools/gen-init.sh
# Hand-written, not generated: init/hermes-agent.sh, init/setpassword.sh.
# Optional per-app shell block: init/_extra-<app>.sh.in (inserted before the end of the script).
# Run-once block: init/_run-once.sh.in (the same block stands in the two hand-written files; tests/static.sh compares).
cd "$(dirname "$0")/.." || exit 1
# app|display name|extra packages installed at boot
while IFS='|' read -r app title extra; do
    [ -n "$app" ] || continue
    [ -f "$app.sh" ] || { echo "gen-init: no installer $app.sh" >&2; exit 1; }
    block=""
    [ -f "init/_extra-$app.sh.in" ] && block=$'\n'"$(cat "init/_extra-$app.sh.in")"$'\n'
    APP="$app" TITLE="$title" EXTRA="$extra" BLOCK="$block" RUN_ONCE="$(cat init/_run-once.sh.in)" awk '
        { gsub(/@APP@/, ENVIRON["APP"]); gsub(/@TITLE@/, ENVIRON["TITLE"]); gsub(/@EXTRA_PACKAGES@/, ENVIRON["EXTRA"]) }
        /^@EXTRA_BLOCK@$/ { printf "%s", ENVIRON["BLOCK"]; next }
        /^@RUN_ONCE@$/ { print ENVIRON["RUN_ONCE"]; next }
        { print }
    ' init/_standard.sh.in > "init/$app.sh"
done <<'TABLE'
actualbudget|Actual Budget|
appwrite|Appwrite|
audiobookshelf|Audiobookshelf|
beszel|Beszel|
calcom|Cal.com|
clawdbot|OpenClaw| ufw fail2ban
coolify|Coolify|
dify|Dify| git
dockge|Dockge|
docmost|Docmost|
element|Element Web|
flowise|Flowise|
ghost|Ghost|
gitea|Gitea|
grafana-prometheus|Grafana + Prometheus|
hoarder|Hoarder|
home-assistant|Home Assistant|
immich|Immich|
jellyfin|Jellyfin|
jitsi|Jitsi|
linkwarden|Linkwarden|
listmonk|Listmonk|
matrix|Matrix/Element|
mattermost|Mattermost|
meilisearch|Meilisearch|
minio|MinIO|
n8n|n8n|
nextcloud|Nextcloud|
odoo|Odoo|
openwebui|Open WebUI|
outline|Outline|
paperless-ngx|Paperless-ngx|
penpot|Penpot|
photoprism|PhotoPrism|
pihole|Pi-hole|
plausible|Plausible|
pocketbase|PocketBase|
portainer|Portainer|
rallly|Rallly|
rocketchat|Rocket.Chat|
rustdesk|RustDesk Server|
stirling-pdf|Stirling-PDF|
supabase|Supabase|
typebot|Typebot|
umami|Umami|
uptime-kuma|Uptime Kuma|
vaultwarden|Vaultwarden|
wordpress|WordPress|
TABLE
