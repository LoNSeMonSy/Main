#!/usr/bin/env bash
# Checks every part of LoNSeMonSy and says what is wrong and how to fix it.
#   lsmsy status   one line per check
#   health.sh quiet   only the problems (plain "lsmsy" shows these)
# Exit code = number of problems. Needs root (reads appliance/.env).
dir=$(dirname "$(dirname "$(readlink -f "$0")")")
ENV=$dir/appliance/.env
get() { grep -m1 "^$1=" "$ENV" | cut -d= -f2- | tr -d "\"'"; }
quiet=${1:-}
problems=0
if [ -t 1 ]; then G=$'\e[32m' R=$'\e[31m' N=$'\e[0m'; else G='' R='' N=''; fi
ok()  { [ "$quiet" = quiet ] || printf '  %sOK%s   %s\n' "$G" "$N" "$1"; }
bad() { printf '  %sFIX%s  %s\n       %s\n' "$R" "$N" "$1" "$2"; problems=$((problems + 1)); }
idx() {
  curl -sk -m 8 -u "$(get WAZUH_INDEXER_USER):$(get WAZUH_INDEXER_PASSWORD)" \
    -H 'Content-Type: application/json' "https://127.0.0.1:9200/$1" ${2:+-d "$2"}
}

# Docker containers
want="influxdb grafana netalertx telegraf"
[ "$(get AI_ENABLED)" = true ] && want="$want n8n" && [ -z "$(get OLLAMA_URL)" ] && want="$want ollama"
down=""
for c in $want; do
  s=$(docker inspect -f '{{.State.Status}}{{if .State.Health}} {{.State.Health.Status}}{{end}}' "$c" 2>/dev/null)
  case "$s" in running|"running healthy"|"running starting") ;; *) down="$down $c" ;; esac
done
if [ -z "$down" ]; then ok "Containers ($want)"
else bad "Not running:$down" "Start them: cd $dir/appliance && sudo docker compose up -d (logs: sudo docker logs <name>)"; fi

# Wazuh and Suricata
services="wazuh-manager wazuh-indexer wazuh-dashboard filebeat"
systemctl list-unit-files suricata.service >/dev/null 2>&1 && services="$services suricata"
for s in $services; do
  if systemctl is-active --quiet "$s"; then ok "$s"
  else bad "$s is $(systemctl is-active "$s")" "Restart it: sudo systemctl restart $s (logs: sudo journalctl -u $s -n 50)"; fi
done
st=$(idx _cluster/health | jq -r '.status // empty' 2>/dev/null)
case "$st" in
  green|yellow) ok "Wazuh indexer ($st)" ;;
  "") bad "Wazuh indexer doesn't answer" "Wait 5 minutes after a restart. If it stays: sudo systemctl restart wazuh-indexer" ;;
  *) bad "Wazuh indexer is $st" "Check disk space, then: sudo journalctl -u wazuh-indexer -n 50" ;;
esac
n=$(idx 'wazuh-alerts-*/_count' '{"query":{"range":{"timestamp":{"gte":"now-1h"}}}}' | jq -r '.count // 0' 2>/dev/null)
if [ "${n:-0}" -gt 0 ]; then ok "Wazuh alerts are coming in ($n in the last hour)"
else bad "No Wazuh alerts in the last hour" "Alerts aren't reaching the indexer: sudo systemctl restart filebeat wazuh-manager"; fi
off=$(/var/ossec/bin/agent_control -l 2>/dev/null | grep -E 'Disconnected|Never connected' | grep -oP 'Name: \K[^,]+' | tr '\n' ' ')
if [ -z "$off" ]; then ok "Wazuh agents connected"
else bad "Wazuh agents offline: $off" "Check that those computers are on and the Wazuh agent runs on them"; fi

# Grafana and its alarm rules
gapi() { curl -s -m 8 -u "admin:$(get GRAFANA_ADMIN_PASSWORD)" "http://127.0.0.1:3000$1"; }
if [ "$(gapi /api/health | jq -r '.database // empty' 2>/dev/null)" = ok ]; then ok "Grafana"
else bad "Grafana doesn't answer" "sudo docker restart grafana (logs: sudo docker logs grafana --tail 50)"; fi
broken=$(gapi /api/prometheus/grafana/api/v1/rules |
  jq -r '[.data.groups[].rules[] | select(.health != "ok") | .name] | unique | join(", ")' 2>/dev/null)
if [ -z "$broken" ]; then ok "Alarm rules"
else bad "Alarm rules with errors: $broken" "Grafana > Alerting > Alert rules shows the error (often Wazuh is still starting)"; fi

# InfluxDB
if curl -s -m 5 -o /dev/null -f http://127.0.0.1:8086/health; then ok "InfluxDB"
else bad "InfluxDB doesn't answer" "sudo docker restart influxdb"; fi

# AI explanations (only when turned on)
if [ "$(get AI_ENABLED)" = true ]; then
  model=$(get OLLAMA_MODEL) url=$(get OLLAMA_URL)
  if docker exec n8n wget -qO- -T 5 http://localhost:5678/healthz 2>/dev/null | grep -q ok; then ok "n8n (AI explanations)"
  else bad "n8n doesn't answer" "sudo docker restart n8n"; fi
  if docker exec n8n wget -qO- -T 5 "${url:-http://ollama:11434}/api/tags" 2>/dev/null | grep -q "\"$model\""; then ok "AI model $model"
  else bad "The AI (${url:-on this server}) doesn't answer or doesn't have $model" "Check that computer is on, or run: lsmsy ai on"; fi
fi

# Email (logs in to the mail server, sends nothing)
if [ "$(get SMTP_ENABLED)" = true ]; then
  curl -s -m 15 --ssl-reqd --url "smtp://$(get SMTP_HOST)" --user "$(get SMTP_USER):$(get SMTP_PASSWORD)" -X NOOP >/dev/null 2>&1
  case $? in
    0) ok "Email ($(get SMTP_USER))" ;;
    67) bad "Email: the mail server rejected the password for $(get SMTP_USER)" \
            "Make a new Gmail app password, put it in $ENV as SMTP_PASSWORD, then run: lsmsy update (and lsmsy ai on, if AI is on)" ;;
    *) bad "Email: can't reach $(get SMTP_HOST)" "Check the internet connection" ;;
  esac
fi

# Disk
use=$(df --output=pcent / | tail -1 | tr -dc 0-9)
if [ "$use" -lt 85 ]; then ok "Disk ${use}% used"
else bad "Disk ${use}% full" "Free space: sudo docker system prune, sudo journalctl --vacuum-size=200M"; fi

exit $problems
