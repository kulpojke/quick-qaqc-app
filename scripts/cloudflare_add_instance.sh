#!/usr/bin/env bash
# *!*! Add a second instance's hostname to the existing Cloudflare Tunnel, behind its own Access app.
#
# Run on your own machine (needs curl and jq), not on the droplet. It asks before every change.
# Steps: Access app -> tunnel route (with automatic restore if an existing hostname breaks) -> DNS -> checks.
# The token needs: Access: Apps and Policies Edit, Cloudflare Tunnel Edit (account),
# DNS Edit (zone vectorannotation.org). Give it an end date and delete it afterwards.
set -euo pipefail

API=https://api.cloudflare.com/client/v4
BACKUP_DIR="$HOME/.damagemap-cloudflare"

# ---------- helpers ----------

say()  { printf '\n\033[1m%s\033[0m\n' "$*"; }
fail() { printf '\nSTOP: %s\n' "$*" >&2; exit 1; }

# *!*! Ask a question; Enter takes the default shown in brackets.
ask() {
    local prompt=$1 default=${2:-} answer
    read -rp "$prompt${default:+ [$default]}: " answer
    printf '%s' "${answer:-$default}"
}

# *!*! Ask y/N before any change; anything but y stops the script.
confirm() {
    local answer
    read -rp "$1 [y/N] " answer
    [[ "$answer" == y || "$answer" == Y ]] || fail 'stopped at your request; nothing after this point was done.'
}

# *!*! Call the Cloudflare API. The token goes in through a file descriptor (printf is a shell builtin),
# *!*! so it never appears on a command line that ps could show.
cf() {
    curl -sS -H 'Content-Type: application/json' \
        -H @<(printf 'Authorization: Bearer %s\n' "$CF_API_TOKEN") "$@"
}

# *!*! Stop if a Cloudflare answer says success: false, and show its errors.
check_success() {
    local json=$1 what=$2
    if [[ $(jq -r '.success' <<<"$json") != true ]]; then
        jq '.errors' <<<"$json" >&2
        fail "$what failed (see Cloudflare's errors above)."
    fi
}

# *!*! HTTP status of a hostname's front page, without following redirects; 000 means no answer.
http_status() {
    curl -s -o /dev/null -w '%{http_code}' --max-time 15 "https://$1/" || true
}

# *!*! A hostname is healthy if it answers 2xx or 3xx (behind Access: 302 to the login page).
# *!*! Tunnel trouble shows as 502/530. Retries for about 30 seconds, since changes take a moment.
healthy() {
    local host=$1 code try
    for try in 1 2 3 4 5 6; do
        code=$(http_status "$host")
        if [[ "$code" =~ ^[23] ]]; then printf '  %-40s %s ok\n' "$host" "$code"; return 0; fi
        sleep 5
    done
    printf '  %-40s %s NOT ok\n' "$host" "$code"
    return 1
}

for tool in curl jq; do
    command -v "$tool" >/dev/null || fail "$tool is not installed."
done

# ---------- 0. setup ----------

say '0. Setup'
read -rsp 'Cloudflare API token (hidden): ' CF_API_TOKEN && echo
ACCOUNT_ID=$(ask 'Account ID')
ZONE_ID=$(ask 'Zone ID (vectorannotation.org)')
INSTANCE=$(ask 'Instance name, as in run.sh --instance (e.g. paradise)')
[[ "$INSTANCE" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || fail 'instance name: lowercase letters, digits, - or _ only.'
APP_HOST=$(ask 'Hostname' "$INSTANCE.vectorannotation.org")
APP_PORT=$(ask 'APP_PORT of this instance on the droplet (from .env.'"$INSTANCE"')' 8502)
[[ "$APP_PORT" =~ ^[0-9]+$ ]] || fail 'port must be a number.'

status=$(cf "$API/accounts/$ACCOUNT_ID/tokens/verify" | jq -r '.result.status // empty')
[[ "$status" == active ]] || fail "token is not active for this account (got '${status:-no answer}')."
echo 'Token is active.'

# ---------- 1. Access application ----------

say "1. Access application for $APP_HOST"
apps=$(cf "$API/accounts/$ACCOUNT_ID/access/apps?per_page=100")
check_success "$apps" 'listing Access apps'
CF_ACCESS_AUD=$(jq -r --arg host "$APP_HOST" '.result[] | select(.domain == $host) | .aud' <<<"$apps" | head -1)

if [[ -n "$CF_ACCESS_AUD" ]]; then
    echo "An Access app for $APP_HOST already exists; using it."
else
    echo 'Reviewer emails, separated by commas. They must match the reviewer IDs in the project YAML;'
    echo 'an address not listed here gets no PIN email at all.'
    emails=$(ask 'Emails')
    include=$(jq -cn --arg e "$emails" \
        '[$e | split(",")[] | gsub("^\\s+|\\s+$"; "") | select(length > 0) | {email: {email: .}}]')
    [[ $(jq 'length' <<<"$include") -gt 0 ]] || fail 'no emails given.'
    echo "Policy '$INSTANCE reviewers' will allow:"; jq -r '.[].email.email' <<<"$include" | sed 's/^/  /'
    confirm 'Create this policy and the Access app?'

    policy=$(cf -X POST "$API/accounts/$ACCOUNT_ID/access/policies" --data "$(jq -cn \
        --arg name "$INSTANCE reviewers" --argjson include "$include" \
        '{name: $name, decision: "allow", include: $include}')")
    check_success "$policy" 'creating the Access policy'
    policy_id=$(jq -r '.result.id' <<<"$policy")

    app=$(cf -X POST "$API/accounts/$ACCOUNT_ID/access/apps" --data "$(jq -cn \
        --arg name "damagemap $INSTANCE" --arg host "$APP_HOST" --arg policy "$policy_id" \
        '{type: "self_hosted", name: $name, domain: $host, session_duration: "24h",
          policies: [{id: $policy, precedence: 1}]}')")
    check_success "$app" 'creating the Access app'
    CF_ACCESS_AUD=$(jq -r '.result.aud' <<<"$app")
    echo 'Access app created.'
fi
echo "CF_ACCESS_AUD=$CF_ACCESS_AUD"

# ---------- 2. Find the tunnel and save its routes ----------

say '2. Existing tunnel'
tunnels=$(cf "$API/accounts/$ACCOUNT_ID/cfd_tunnel?is_deleted=false")
check_success "$tunnels" 'listing tunnels'
jq -r '.result[] | "  \(.id)  \(.name)  config_src=\(.config_src)  status=\(.status)"' <<<"$tunnels"
default_tunnel=''
[[ $(jq '.result | length' <<<"$tunnels") -eq 1 ]] && default_tunnel=$(jq -r '.result[0].id' <<<"$tunnels")
TUNNEL_ID=$(ask "Tunnel ID to add $APP_HOST to" "$default_tunnel")

config_src=$(jq -r --arg id "$TUNNEL_ID" '.result[] | select(.id == $id) | .config_src' <<<"$tunnels")
[[ "$config_src" == cloudflare ]] || fail "tunnel config_src is '${config_src:-unknown}', not 'cloudflare': its routes live in a file on the droplet, not in the API."

before=$(cf "$API/accounts/$ACCOUNT_ID/cfd_tunnel/$TUNNEL_ID/configurations")
check_success "$before" 'reading the tunnel configuration'
# *!*! The backup is the restore point if the change breaks anything. Hostnames and ports only, no secrets.
(umask 077 && mkdir -p "$BACKUP_DIR")
backup="$BACKUP_DIR/tunnel_${TUNNEL_ID}_$(date +%Y%m%d_%H%M%S)_before.json"
printf '%s\n' "$before" > "$backup"
echo "Saved the current routes to $backup"

echo 'Current routes:'
jq -r '.result.config.ingress[] | "  \(.hostname // "(everything else)") -> \(.service)"' <<<"$before"

# *!*! Checks before changing anything.
jq -e '.result.config.ingress | length > 0 and (last | has("hostname") | not)' <<<"$before" >/dev/null \
    || fail 'the last route is not a catch-all rule without a hostname; edit this tunnel in the dashboard instead.'
# *!*! A route for this hostname may be left from an earlier run that stopped later (e.g. at DNS).
# *!*! Same service: skip step 3 and go on. Different service: a real conflict, so stop.
existing_service=$(jq -r --arg host "$APP_HOST" \
    '.result.config.ingress[] | select(.hostname == $host) | .service' <<<"$before")
if [[ -n "$existing_service" && "$existing_service" != "http://localhost:$APP_PORT" ]]; then
    fail "$APP_HOST already routes to $existing_service, not http://localhost:$APP_PORT; fix it in the dashboard."
fi

# *!*! Hostnames that work now. Only these must still work after the change.
mapfile -t existing_hosts < <(jq -r '.result.config.ingress[] | .hostname // empty' <<<"$before")
echo 'Checking the existing hostnames before the change:'
working_hosts=()
for host in "${existing_hosts[@]}"; do
    if healthy "$host"; then working_hosts+=("$host"); fi
done

# ---------- 3. Add the route and verify ----------

if [[ -n "$existing_service" ]]; then
    echo "$APP_HOST already routes to $existing_service (left from an earlier run); skipping step 3."
else
    say "3. Add $APP_HOST -> http://localhost:$APP_PORT"
    # *!*! All rules except the last (the catch-all), then the new rule, then the catch-all again.
    # *!*! Everything else in the config is kept as it is: PUT replaces the whole configuration.
    after=$(jq -c --arg host "$APP_HOST" --arg svc "http://localhost:$APP_PORT" \
        '{config: (.result.config | .ingress = .ingress[:-1] + [{hostname: $host, service: $svc}] + .ingress[-1:])}' \
        <<<"$before")
    echo 'Routes after the change:'
    jq -r '.config.ingress[] | "  \(.hostname // "(everything else)") -> \(.service)"' <<<"$after"
    echo "If anything goes wrong, this script restores $backup."
    confirm 'Send these routes to Cloudflare?'

    restore() {
        say 'Restoring the saved routes'
        local result
        result=$(cf -X PUT "$API/accounts/$ACCOUNT_ID/cfd_tunnel/$TUNNEL_ID/configurations" \
            --data "$(jq -c '{config: .result.config}' "$backup")")
        if [[ $(jq -r '.success' <<<"$result") == true ]]; then
            echo 'Restored. Checking the existing hostnames again:'
            for host in "${working_hosts[@]}"; do healthy "$host" || true; done
        else
            jq '.errors' <<<"$result" >&2
            echo "Restore FAILED. Restore by hand: in the dashboard, or with a PUT of {config: .result.config} from $backup" >&2
        fi
        exit 1
    }

    put=$(cf -X PUT "$API/accounts/$ACCOUNT_ID/cfd_tunnel/$TUNNEL_ID/configurations" --data "$after")
    if [[ $(jq -r '.success' <<<"$put") != true ]]; then
        jq '.errors' <<<"$put" >&2
        echo 'Cloudflare refused the change.'
        restore
    fi

    # *!*! Check 1: the live routes are what we sent: same hostnames and services, in the same order.
    # *!*! Only those two fields are compared, since Cloudflare may fill in defaults for others.
    # *!*! Cloudflare may serve the old configuration for a few seconds after the PUT, so read it
    # *!*! up to 5 times, 2 seconds apart, before deciding the change did not take.
    routes='[.[] | {hostname, service}]'
    sent=$(jq -c ".config.ingress | $routes" <<<"$after")
    echo "Cloudflare accepted it as version $(jq -r '.result.version' <<<"$put")."
    for attempt in 1 2 3 4 5; do
        live=$(cf "$API/accounts/$ACCOUNT_ID/cfd_tunnel/$TUNNEL_ID/configurations")
        live_routes=$(jq -c ".result.config.ingress | $routes" <<<"$live")
        [[ "$live_routes" == "$sent" ]] && break
        echo "  read $attempt: live is version $(jq -r '.result.version' <<<"$live"), not yet the routes sent"
        sleep 2
    done
    if [[ "$live_routes" != "$sent" ]]; then
        echo 'The live routes differ from what was sent.'
        echo "  sent: $sent"
        echo "  live: $live_routes"
        restore
    fi
    echo 'Live routes match.'

    # *!*! Check 2: every hostname that worked before still works.
    echo 'Checking the existing hostnames after the change:'
    for host in "${working_hosts[@]}"; do
        healthy "$host" || { echo "$host stopped working."; restore; }
    done
fi

# ---------- 4. DNS ----------

say "4. DNS record for $APP_HOST"
records=$(cf "$API/zones/$ZONE_ID/dns_records?name=$APP_HOST")
check_success "$records" 'looking up DNS records'
if [[ $(jq '.result | length' <<<"$records") -gt 0 ]]; then
    echo 'A DNS record already exists:'
    jq -r '.result[] | "  \(.type) \(.name) -> \(.content) proxied=\(.proxied)"' <<<"$records"
    echo "It should be a proxied CNAME to $TUNNEL_ID.cfargotunnel.com; fix it in the dashboard if not."
else
    confirm "Create CNAME $APP_HOST -> $TUNNEL_ID.cfargotunnel.com (proxied)?"
    dns=$(cf -X POST "$API/zones/$ZONE_ID/dns_records" --data "$(jq -cn \
        --arg host "$APP_HOST" --arg target "$TUNNEL_ID.cfargotunnel.com" \
        '{type: "CNAME", name: $host, content: $target, proxied: true}')")
    check_success "$dns" 'creating the DNS record'
    echo 'DNS record created.'
fi

# ---------- 5. Final checks ----------

say '5. Checks'
echo 'Existing hostnames:'
for host in "${working_hosts[@]}"; do healthy "$host" || true; done
# *!*! The new hostname must send you to the Access login, even before its app is running.
echo "New hostname (should redirect to the Access login):"
location=$(curl -sI --max-time 15 "https://$APP_HOST/" | tr -d '\r' | awk 'tolower($1) == "location:" {print $2}')
if [[ "$location" == *cloudflareaccess.com* ]]; then
    echo "  $APP_HOST -> Access login ok"
else
    echo "  $APP_HOST -> '${location:-no redirect}'. DNS can take a few minutes; try: curl -sI https://$APP_HOST/"
fi

say 'Done'
cat <<EOF
Put this in .env.$INSTANCE on the droplet (with APP_PORT=$APP_PORT and the Access team domain as for Camp):
  CF_ACCESS_AUD=$CF_ACCESS_AUD
Then on the droplet: ./run.sh --instance $INSTANCE <project.yaml>
Delete the API token when you are done. Backup of the old routes: $backup
EOF
