#!/usr/bin/env bash
# =============================================================================
#  🤖 Dodaios – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/DoDaiOS-Server-MultiAiOrchestrator
#
#  Erstellt einen unprivilegierten LXC-Container und installiert darin
#  Dodaios (https://github.com/Dodaios/Dodaios, Apache-2.0) im offiziellen
#  HEADLESS-Modus: der lokale Multi-Agenten-Orchestrierer (Supervisor-Agent,
#  der Coding-Agenten wie Claude Code, Codex, OpenCode … in Git-Worktrees
#  steuert) als Dauer-Dienst mit Browser-UI – ohne Desktop-Fenster.
#
#  Fakten aus dem Upstream (docs/headless-vps-deployment.md, v6.0.0):
#    - `install.sh --headless --no-launch` → Checkout in ~/.dodaios, venv in
#      ~/.dodaios/.venv, Web-UI (React/Vite) im Release VORGEBAUT (dist/ liegt
#      im Checkout) → kein Node im Container nötig.
#    - Start: `.venv/bin/python -m dodaios.ui.web.launcher --headless`,
#      lauscht 127.0.0.1:47821. Auf Loopback ist die Browser-UI ohne
#      Login offen (nur die Control-API braucht den Control-Key).
#    - Origin-Guard: Anfragen mit fremdem Origin-Header → 403.
#  Deshalb legt dieser Installer einen nginx-Reverse-Proxy auf 0.0.0.0:8095
#  davor, der Host/Origin auf "localhost" umschreibt (WebSocket-fähig) und
#  die UI per HTTP-Basic-Auth absichert – im LAN kommt sonst jeder an einen
#  Dienst, der Coding-Agenten mit eigenen Keys steuert.
#
#  Agent-CLIs (optional, Default: Claude Code + Codex über die offiziellen
#  Installer) werden als Benutzer "dodaios" vorinstalliert; der Login passiert
#  im ttyd-Webterminal (Port 8094, Basic-Auth).
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DoDaiOS-Server-MultiAiOrchestrator/main/install/dodaios.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 210 --memory 4096 --port 8095 --api-key sk-... --api-provider openai
#
#  Update / Deinstall / Status / Debug:
#    ... " --update        |  ... " --uninstall  |  ... " --status  |  ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.8"   # 1.0.8: --login-check (Upstream-Auth-Verdikt via freshest_claude_oauth)
APP_NAME="dodaios"
UPSTREAM_SLUG="Dodaios/Dodaios"
PINNED_REF="v6.1.1"          # Release 2026-12-05 – Upstream-Stand beim Installer-Bau
# Checkout-Ziel ist der Upstream-Default ~/.dodaios (Inner-Script: INSTALL_DIR)
TTYD_VERSION="1.7.7"         # statisches Web-Terminal-Binary (wie ClaudeCode-Proxmox)
CT_ID=""                     # leer = automatisch nächste freie ID ab ID_SCAN_START
ID_SCAN_START=200
CT_HOSTNAME="dodaios"
CT_STORAGE="local-lvm"
CT_ROOTFS=16                 # GB – Checkout+venv ≈ 1 GB, Worktrees/Projekte wachsen
CT_CORES=2
CT_MEMORY=4096               # MB – FastAPI + Agenten-Subprozesse
CT_SWAP=512
CT_BRIDGE="vmbr0"
CT_IP="dhcp"
CT_GATEWAY=""                # nur bei statischer IP nötig, z. B. 192.168.1.1
CT_PASSWORD=""               # leer = automatisch generiert
CT_SSHKEY=""                 # Pfad ODER URL zu einer Public-Key-Datei (optional)
PORT=8095                    # nginx-Proxy-Port im Container (Web-UI fürs LAN)
APP_PORT=47821               # fest: Dodaios-Upstream-Default (127.0.0.1)
UI_USER="admin"              # Basic-Auth-User für die Web-UI
UI_PASSWORD=""               # leer = automatisch generiert
TTYD_PORT=8094               # Webterminal-Port im Container
TTYD_USER="dodaios"          # Basic-Auth-User für ttyd
TTYD_PASSWORD=""             # leer = automatisch generiert
APP_USER="dodaios"           # Systembenutzer im Container (nicht root!)
APP_UID=1000                 # -> Host-UID 100000+1000 im unprivilegierten CT
APP_GID=1000
APP_REF=""                   # leer = PINNED_REF; anderes Release/Commit via --ref
WITH_AGENTS=true             # Claude Code + Codex vorinstallieren (--no-agents)
API_KEY=""                   # optional: Provider-Key für den Supervisor (--api-key)
API_PROVIDER="openai"        # anthropic | openai | gemini | openrouter
TZ_NAME=""                   # leer = Zeitzone des Proxmox-Hosts übernehmen
FORCE_RECREATE=false
UNINSTALL=false
UPDATE=false
STATUS_CHECK=false
SHOW_CONTROL_KEY=false
LOGIN_CHECK=false
ASSUME_YES=false
TMP_DIR=""
LOG_FILE="/tmp/${APP_NAME}-installer-$(date +%Y%m%d-%H%M%S).log"
# Der fertige Einzeiler für Hinweise/Fehlerausgaben – exakt kopierbar (Optionen
# hinter dem schließenden Anführungszeichen; der Installer erkennt sie via $0-Fallback)
# shellcheck disable=SC2016  # Absicht: Literal, das zum Ausgeben gedacht ist
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DoDaiOS-Server-MultiAiOrchestrator/main/install/dodaios.sh)"'

# ── Farben & Logging ───────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

# ── Vollständiges Log mitschneiden ─────────────────────────────────────────
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    # if statt [[ ]] && – sonst gibt cleanup() bei leerer TMP_DIR Exit-Code 1
    # zurück und überschreibt den eigentlichen Exit-Status des Scripts.
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

# Gibt bei Fehlern die KOMPLETTE Fehlerkette aus: Zeile, Befehl, Exit-Code,
# letzte Logzeilen sowie Container-Logs (Setup + Services), falls schon ein
# Container existiert.
on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 20 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ -n "${CT_ID:-}" ]] && pct status "$CT_ID" &>/dev/null; then
        info "Container-Logs (Setup + Services):"
        pct exec "$CT_ID" -- sh -c '
            tail -n 40 /var/log/dodaios-setup.log 2>/dev/null
            echo "--- journalctl -u dodaios ---"
            journalctl -u dodaios --no-pager 2>/dev/null | tail -n 25
            echo "--- journalctl -u dodaios-ttyd / nginx ---"
            journalctl -u dodaios-ttyd --no-pager 2>/dev/null | tail -n 10
            journalctl -u nginx --no-pager 2>/dev/null | tail -n 10
            echo "--- nginx-Konfigtest ---"
            nginx -t 2>&1 || true
        ' 2>/dev/null | sed 's/^/    /' || true
        info "Container $CT_ID wurde NICHT gelöscht – Inspektion: pct enter $CT_ID"
        info "Aufräumen: pct stop $CT_ID && pct destroy $CT_ID --purge"
    fi
    info "Vollständiges Log: $LOG_FILE"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# ── Debug-Modus (voller bash -x-Trace) ─────────────────────────────────────
# (Vor parse_args, damit --debug selbst noch mitgetraced wird.)
if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
    set -x
fi

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
ct_exists() {
    # if statt [[ ]] && … – Rückgabewert sauber halten.
    # Name ist in `pct list` IMMER die letzte Spalte (Lock kann leer sein).
    if pct list 2>/dev/null | awk '{print $NF}' | grep -qx "${1:-}"; then
        return 0
    fi
    return 1
}

find_free_id() {
    local id="$ID_SCAN_START"
    while pct list 2>/dev/null | awk '{print $1}' | grep -qx "$id"; do
        id=$((id + 1))
    done
    echo "$id"
}

resolve_ct_id() {
    # Explizite --id gewinnt; sonst Suche über den letzten Spaltenwert von
    # `pct list` (nicht portabel) mit Fallback über die CT-Configs (Grube 27).
    local id=""
    if [[ -n "$CT_ID" ]]; then
        if pct status "$CT_ID" &>/dev/null; then
            echo "$CT_ID"
        else
            echo ""
        fi
        return 0
    fi
    id=$(pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" '$NF==h {print $1; exit}' || true)
    if [[ -z "$id" ]]; then
        local cand name
        while read -r cand; do
            [[ -z "$cand" ]] && continue
            name=$(pct config "$cand" 2>/dev/null | awk -F': ' '/^hostname:/ {print $2}' || true)
            if [[ "$name" == "$CT_HOSTNAME" ]]; then
                id="$cand"
                break
            fi
        done < <(pct list 2>/dev/null | awk 'NR>1 {print $1}' || true)
    fi
    echo "${id:-}"
}

get_ct_ip() {
    # Grube (pipefail): bei pct-exec-Fehlschlag stirbt die Substitution –
    # deshalb || true INNERHALB von $(). Bei statischer IP direkt nutzen.
    local ct_id="$1"
    if [[ "$CT_IP" != "dhcp" ]]; then
        echo "${CT_IP%%/*}"
        return 0
    fi
    pct exec "$ct_id" -- hostname -I 2>/dev/null | awk '{print $1}' || true
    return 0
}

wait_for_ct_network() {
    # Nach pct start nicht blind sleep 3 (DHCP/DNS-Race) – aktiv pollen.
    local id="$1" tries=0 ip=""
    info "Warte auf Netzwerk im Container (DHCP) ..."
    while true; do
        ip=$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
        if [[ -n "$ip" ]]; then
            ok "Container-IP: $ip"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            err "Container hat nach 60 s keine IP bekommen."
            info "Prüfe: pct exec $id -- ip a   und DHCP am Bridge-Interface ($CT_BRIDGE)"
            return 1
        fi
        sleep 1
    done
}

verify_ct_dns() {
    # IP allein reicht nicht – git/pip/curl brauchen Namensauflösung.
    # DNS kann FLAKY sein: 3 Erfolge in Folge verlangen; eine Störung →
    # Fallback (DNS des Hosts + öffentliche Resolver) + dhclient-Hook.
    local id="$1" ok_count=0 tries=0
    info "Prüfe DNS im Container (3x hintereinander) ..."
    while true; do
        if pct exec "$id" -- getent hosts github.com >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
            if [[ $ok_count -ge 3 ]]; then
                ok "DNS im Container funktioniert (3x bestätigt)"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 10 ]]; then
            break
        fi
        sleep 2
    done
    local host_ns ns_list
    host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
    if [[ -n "$host_ns" ]]; then
        ns_list="$host_ns $ns_list"
    fi
    warn "DNS im Container defekt – schreibe Fallback-Nameserver ($ns_list) nach /etc/resolv.conf"
    pct exec "$id" -- sh -c "printf 'nameserver %s\n' $ns_list > /etc/resolv.conf"
    # Dauerhaft: dhclient-Hook (verhindert das Überschreiben durch Lease-Renewals —
    # chattr +i funktioniert in unprivilegierten LXCs nicht).
    pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns'
    if pct exec "$id" -- getent hosts github.com >/dev/null 2>&1; then
        ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt – Auflösung funktioniert"
        return 0
    fi
    die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).\n  Prüfe: pct exec $id -- cat /etc/resolv.conf && pct exec $id -- ping -c2 1.1.1.1\n  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

ensure_ct_running() {
    # Update-/Verwaltungs-Pfade müssen einen GESTOPPTEN CT selbst starten –
    # pct exec auf gestopptem CT scheitert kryptisch (Exit 255).
    local ct_id="$1"
    local state
    state=$(pct status "$ct_id" 2>/dev/null || echo "unknown")
    if [[ "$state" == *"running"* ]]; then
        return 0
    fi
    warn "Container $ct_id läuft nicht (Status: ${state}) – starte ihn ..."
    if ! pct start "$ct_id" 2>&1 | tail -2; then
        die "Container $ct_id konnte nicht gestartet werden.\n  Manuell prüfen: pct start $ct_id && pct status $ct_id"
    fi
    info "Warte auf Netzwerk des Containers ..."
    local i ip=""
    for i in $(seq 1 60); do
        ip=$(pct exec "$ct_id" -- hostname -I 2>/dev/null | tr -d ' \n' || true)
        if [[ -n "$ip" ]]; then
            ok "Container läuft (IP: ${ip%% *})"
            return 0
        fi
        sleep 1
    done
    die "Container $ct_id hat nach 60 s keine IP (Bridge/Netz prüfen: pct exec $ct_id -- ip a)"
}

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
    # Grube (bash -c): `bash -c "$(wget -qLO - URL)" --id 5` belegt das ERSTE
    # Argument nach dem Script-String mit $0, nicht $1 – die Option würde
    # still geschluckt. Fallback: startet $0 mit "-", ist es eine Option.
    # Zusätzlich kann $0 "--" sein (Trenner) – der gehört nicht in die Optionen.
    if [[ "$0" == "--" ]]; then
        shift || true
    elif [[ "$0" == -* ]]; then
        set -- "$0" "$@"
    fi
    local args=("$@")
    local i=0
    while [[ $i -lt ${#args[@]} ]]; do
        case "${args[$i]}" in
            --)               i=$((i+1)) ;;
            --id)             CT_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)       CT_HOSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)        CT_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --rootfs)         CT_ROOTFS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cores)          CT_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory)         CT_MEMORY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --swap)           CT_SWAP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)         CT_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ip)             CT_IP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gateway)        CT_GATEWAY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --password)       CT_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --sshkey)         CT_SSHKEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --port)           PORT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ui-password)    UI_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --terminal-port)  TTYD_PORT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --terminal-password) TTYD_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ref)            APP_REF="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --no-agents)      WITH_AGENTS=false; i=$((i+1)) ;;
            --api-key)        API_KEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --api-provider)   API_PROVIDER="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --force)          FORCE_RECREATE=true; i=$((i+1)) ;;
            --yes|-y)         ASSUME_YES=true; i=$((i+1)) ;;
            --update)         UPDATE=true; i=$((i+1)) ;;
            --uninstall)      UNINSTALL=true; i=$((i+1)) ;;
            --status)         STATUS_CHECK=true; i=$((i+1)) ;;
            --show-control-key) SHOW_CONTROL_KEY=true; i=$((i+1)) ;;
            --login-check)    LOGIN_CHECK=true; i=$((i+1)) ;;
            --debug)          set -x; i=$((i+1)) ;;
            --help|-h)        print_help; exit 0 ;;
            *) die "Unbekannte Option: ${args[$i]}  (–help zeigt alle Optionen)" ;;
        esac
    done
    # Ports hart validieren – sie landen direkt in Unit/nginx-Konfig im Container.
    local p
    for p in "$PORT" "$TTYD_PORT"; do
        if ! [[ "$p" =~ ^[0-9]+$ ]] || [[ "$p" -lt 1 || "$p" -gt 65535 ]]; then
            die "Ungültiger Port: '$p' (1–65535 erwartet, z. B. --port 8095)"
        fi
    done
    if [[ "$PORT" == "$TTYD_PORT" ]]; then
        die "Proxy-Port und Terminal-Port dürfen nicht identisch sein ($PORT)."
    fi
    if [[ "$PORT" == "$APP_PORT" || "$TTYD_PORT" == "$APP_PORT" ]]; then
        die "Port ${APP_PORT} ist intern von Dodaios belegt – anderen Port wählen."
    fi
    # Ref = Git-Tag oder Commit-SHA (landet in einer URL → restriktiv).
    if [[ -n "$APP_REF" ]] && ! [[ "$APP_REF" =~ ^[A-Za-z0-9._/-]{1,80}$ ]]; then
        die "--ref erwartet ein Release-Tag oder einen Commit (z. B. v6.0.0) – nur Buchstaben, Ziffern, . _ - / erlaubt."
    fi
    case "$API_PROVIDER" in
        anthropic|openai|gemini|openrouter) ;;
        *) die "Ungültiger --api-provider: '$API_PROVIDER' (anthropic | openai | gemini | openrouter)" ;;
    esac
    if [[ -n "$API_KEY" ]] && [[ "$API_KEY" == *[$' \t"\'\\$']* ]]; then
        die "--api-key enthält ungültige Zeichen (keine Leerzeichen/Anführungszeichen/$)."
    fi
    if [[ "$UI_PASSWORD" == *:* ]]; then
        die "UI-Passwort darf keinen Doppelpunkt enthalten (Basic-Auth user:pass)."
    fi
    if [[ "$TTYD_PASSWORD" == *:* ]]; then
        die "Terminal-Passwort darf keinen Doppelpunkt enthalten (ttyd-Basic-Auth user:pass)."
    fi
}

print_help() {
    cat <<EOF
🤖 Dodaios – Proxmox-Installer (lokaler Multi-Agenten-Orchestrierer, headless)

Installation:   ${ONE_LINER}

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --id 210):
  --id ID             Container-ID (Default: nächste freie ab 200)
  --hostname NAME     Container-Hostname (Default: dodaios)
  --storage NAME      Storage für rootfs (Default: local-lvm)
  --rootfs GB         Disk-Größe (Default: 16)
  --cores N           vCPUs (Default: 2)
  --memory MB         RAM (Default: 4096)
  --swap MB           Swap (Default: 512)
  --bridge BR         Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR           Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
  --gateway GW        Gateway für statische IP
  --password PW       Root-Passwort (Default: automatisch generiert)
  --sshkey PFAD       Public-Key-Datei oder URL – ssh-key-Login als root im CT
  --port PORT         LAN-Port der Web-UI im Container (Default: 8095; dahinter:
                      nginx-Basic-Auth → Dodaios auf 127.0.0.1:47821, Host/Origin
                      werden auf localhost umgeschrieben)
  --ui-password PW    Basic-Auth-Passwort der Web-UI (Default: automatisch; User: admin)
  --terminal-port P   ttyd-Webterminal-Port (Default: 8094)
  --terminal-password PW  ttyd-Basic-Auth-Passwort (Default: automatisch; User: dodaios)
  --ref REF           Dodaios-Release-Tag oder Commit (Default: ${PINNED_REF}).
                      --update geht immer auf das neueste Release.
  --no-agents         Claude Code + Codex NICHT vorinstallieren (nur Server+UI)
  --api-key KEY       Provider-Key für den Supervisor-Agenten (optional; landet
                      0600 in /etc/dodaios/dodaios.env, nie in der Summary)
  --api-provider P    anthropic | openai (Default) | gemini | openrouter
  --force             Vorhandenen Container mit gleichem Hostname löschen und neu anlegen
  --yes / -y          Rückfragen überspringen
  --update            Dodaios im bestehenden Container auf das neueste Release ziehen
  --uninstall         Container stoppen und löschen
  --status            Status anzeigen
  --show-control-key  Control-Key (Bearer für /api/control/*) ausgeben
  --login-check       Diagnose: warum zeigt die UI "please sign in"?
  --debug             Vollständiges bash -x-Trace

  Modus:  Install (Default) / --update / --uninstall / --status / --debug
EOF
}

# ── In-Container-Setup-Script (idempotent) ─────────────────────────────────
# ACHTUNG: QUOTETER Heredoc ('INNEREOF') – nichts wird vom HOST-Script expandiert.
# Alle Werte kommen als Umgebungsvariablen via `pct exec -- env …` in den
# Container. Das vermeidet Escaping-Gruben komplett.
write_inner_script() {
    cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# Dodaios In-Container-Setup (idempotent – safe für Update & Re-Run)
# Variablen via env: APP_NAME, APP_USER, APP_UID, APP_GID, INSTALL_REF,
#   UPSTREAM_SLUG, PORT, APP_PORT, UI_USER, UI_PASSWORD, TTYD_PORT, TTYD_USER,
#   TTYD_PASSWORD, TTYD_VERSION, WITH_AGENTS, UPDATE_MODE, API_KEY_VAR,
#   API_KEY, TZ_NAME, HOST_DNS
# =============================================================================
set -Eeuo pipefail
trap 'echo "✘ Setup-Fehler: exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C   # verhindert perl/locale-Warnungen im frischen Debian-CT

err(){ echo -e "✘ $1" >&2; }
die(){ err "$1"; exit 1; }
ok_echo(){ echo "✔ $1"; }
warn_echo(){ echo -e "⚠ $1"; }

: "${APP_NAME:?APP_NAME fehlt (env)}"
: "${APP_USER:?APP_USER fehlt (env)}"
: "${APP_UID:?APP_UID fehlt (env)}"
: "${APP_GID:?APP_GID fehlt (env)}"
# Leer ERLAUBT: der Upstream-Bootstrap löst dann selbst den NEUESTEN Release-Tag
# auf (resolve_install_ref). Genau den brauchen wir – nur ein Release-Tag bringt
# die vorgebaute Web-UI mit, main nicht (Live-Fund 2026-12-07: "No prebuilt UI
# found, and Node.js/npm is not installed"). `env VAR=` setzt eine leere
# Variable, deshalb hier ohne `:?` prüfen.
: "${INSTALL_REF-}"
: "${UPSTREAM_SLUG:?UPSTREAM_SLUG fehlt (env)}"
: "${PORT:?PORT fehlt (env)}"
: "${APP_PORT:?APP_PORT fehlt (env)}"
: "${UI_USER:?UI_USER fehlt (env)}"
: "${UI_PASSWORD:?UI_PASSWORD fehlt (env)}"
: "${TTYD_PORT:?TTYD_PORT fehlt (env)}"
: "${TTYD_USER:?TTYD_USER fehlt (env)}"
: "${TTYD_PASSWORD:?TTYD_PASSWORD fehlt (env)}"
: "${TTYD_VERSION:?TTYD_VERSION fehlt (env)}"
: "${WITH_AGENTS:?WITH_AGENTS fehlt (env)}"
UPDATE_MODE="${UPDATE_MODE:-0}"

echo ">>> Resolver-Dateien lesbar für apt-Sandbox stellen (getent-ok/apt-tot-Grube) ..."
chmod 0644 /etc/resolv.conf /etc/hosts /etc/hostname 2>/dev/null || true
mkdir -p /etc/apt/apt.conf.d
echo "APT::Sandbox::User \"root\";" > /etc/apt/apt.conf.d/99dodaios-sandbox

echo ">>> Basis-Pakete installieren (git, python3-venv, nginx, apache2-utils) ..."
# curl zuerst: das nackte Debian-Template hat KEIN curl (Grube 21).
apt-get update -qq
apt-get install -y -qq curl ca-certificates wget openssl apache2-utils tzdata git \
    python3 python3-venv nginx nano >/dev/null

echo ">>> DNS festschreiben (DHCP-DNS des Netzes ist unzuverlässig) ..."
mkdir -p /etc/dhcp/dhclient-enter-hooks.d
printf '# Dodaios: resolv.conf nicht von DHCP überschreiben lassen\nmake_resolv_conf() { :; }\n' > /etc/dhcp/dhclient-enter-hooks.d/no-dns
if [ -n "${TZ_NAME:-}" ]; then
    timedatectl set-timezone "${TZ_NAME}" 2>/dev/null || true
fi
if [ -n "${HOST_DNS:-}" ]; then
    printf 'nameserver %s\nnameserver 1.1.1.1\nnameserver 8.8.8.8\nnameserver 9.9.9.9\n' "${HOST_DNS}" > /etc/resolv.conf
fi
if ! getent hosts github.com >/dev/null 2>&1; then
    die "DNS im Container defekt – Download von GitHub nicht möglich.\n  Debug: cat /etc/resolv.conf && getent hosts github.com"
fi
PY_VER=$(python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null || echo "0.0")
case "$PY_VER" in
    3.1[1-4]|3.[2-9][0-9]) ok_echo "System-Python ${PY_VER} (Dodaios braucht 3.11–3.14)" ;;
    *) die "System-Python ${PY_VER} wird von Dodaios nicht unterstützt (3.11–3.14). Anderes Debian-Template verwenden." ;;
esac

echo ">>> Benutzer ${APP_USER} (${APP_UID}:${APP_GID}) und Ordner ..."
if ! getent group "${APP_GID}" >/dev/null 2>&1; then
    groupadd -g "${APP_GID}" "${APP_USER}"
fi
# || true: User existiert evtl. noch NICHT – getent-Exit 1 würde sonst unter
# pipefail das Setup töten, bevor useradd ihn überhaupt anlegt.
APP_HOME=$(getent passwd "${APP_USER}" | cut -d: -f6 || true)
if ! id -u "${APP_USER}" >/dev/null 2>&1; then
    useradd -u "${APP_UID}" -g "${APP_GID}" -m -d /home/"${APP_USER}" -s /bin/bash "${APP_USER}"
    APP_HOME=$(getent passwd "${APP_USER}" | cut -d: -f6)
fi
if [ ! -d "${APP_HOME}" ]; then
    install -d -o "${APP_USER}" -g "${APP_USER}" -m 0750 "${APP_HOME}"
fi
INSTALL_DIR="${APP_HOME}/.dodaios"
install -d -o "${APP_USER}" -g "${APP_USER}" -m 0755 /opt/dodaios

echo ">>> ttyd ${TTYD_VERSION} installieren (statisches Web-Terminal-Binary) ..."
ARCH=$(dpkg --print-architecture)
case "$ARCH" in
    amd64) TTYD_ASSET="ttyd.x86_64" ;;
    arm64) TTYD_ASSET="ttyd.aarch64" ;;
    *) die "ttyd: nicht unterstützte Architektur ${ARCH} (amd64/arm64)" ;;
esac
if [ ! -x /usr/local/bin/ttyd ]; then
    # Download und SHA256SUMS getrennt holen (kein curl|pipe – Fehler dürfen
    # nicht verschluckt werden), Summe explizit gegen die Release-SUMS prüfen.
    curl -fsSL --retry 3 --max-time 120 "https://github.com/tsl0922/ttyd/releases/download/${TTYD_VERSION}/${TTYD_ASSET}" -o "/tmp/${TTYD_ASSET}"
    curl -fsSL --retry 3 --max-time 60 "https://github.com/tsl0922/ttyd/releases/download/${TTYD_VERSION}/SHA256SUMS" -o /tmp/ttyd-SHA256SUMS
    TTYD_SUM=$(awk -v a="${TTYD_ASSET}" '{f=$2; sub(/^\*/, "", f); if (f==a) print $1}' /tmp/ttyd-SHA256SUMS)
    if [ -z "$TTYD_SUM" ]; then
        die "ttyd-Asset ${TTYD_ASSET} fehlt in der SHA256SUMS des Releases."
    fi
    if ! echo "${TTYD_SUM}  /tmp/${TTYD_ASSET}" | sha256sum -c - >/dev/null 2>&1; then
        die "ttyd-Checksumme stimmt NICHT mit der SHA256SUMS überein – Abbruch."
    fi
    install -m 0755 "/tmp/${TTYD_ASSET}" /usr/local/bin/ttyd
    rm -f "/tmp/${TTYD_ASSET}" /tmp/ttyd-SHA256SUMS
fi
TTYD_VER_OUT=$(/usr/local/bin/ttyd -v 2>/dev/null || true)
if grep -q "ttyd version ${TTYD_VERSION}" <<< "$TTYD_VER_OUT"; then
    ok_echo "ttyd ${TTYD_VERSION} einsatzbereit"
else
    die "/usr/local/bin/ttyd meldet nicht die erwartete Version ${TTYD_VERSION}\n  Ausgabe war: ${TTYD_VER_OUT}"
fi

echo ">>> Offiziellen Dodaios-Installer laden (Ref: ${INSTALL_REF:-neuestes Release}) ..."
# curl|bash NICHT in einer Pipeline: Download-Fehler würden still verschluckt
# und ein halbes Script ausgeführt (curl-Sicherheitstellung).
# Bootstrap (install.sh) immer von main: klein, nicht release-versioniert, und
# genau er löst bei leerem Ref den neuesten Release-Tag auf. Nur der Checkout
# (Payload) ist release-gepinnt – der trägt die vorgebaute UI.
INSTALL_URL="https://raw.githubusercontent.com/${UPSTREAM_SLUG}/main/install/install.sh"
curl -fsSL --retry 3 --max-time 120 "$INSTALL_URL" -o /tmp/dodaios-install.sh
install -o "${APP_USER}" -g "${APP_USER}" -m 0600 /tmp/dodaios-install.sh "${APP_HOME}/install.sh"
rm -f /tmp/dodaios-install.sh

echo ">>> Dodaios headless installieren (Checkout ${INSTALL_DIR}, venv, vorgebaute UI) ..."
echo "    (dauert 2–5 Minuten: pip-Abhängigkeiten hash-gepinnt + Wake-Word-Modell)"
# Upstream-Installer ist nicht-interaktiv, braucht kein sudo (Python+git sind da).
# JARVIS_INSTALL_PREREQS=auto: ohne TTY fragt der Bootstrap sonst nach Zustimmung
# und bricht ab. JARVIS_INSTALL_YES bestätigt die Rest-Fragen.
# Das Script wird als APP_USER mit eigenem HOME gestartet – alles unter
# ${INSTALL_DIR} gehört danach dem App-User (Update-Läufe ohne "dubious ownership").
# timeout: ein hängender pip/git-Prozess darf den Installer nie blockieren.
# rc VOR dem if abfangen: `if ! cmd; then rc=$?` sieht immer die Negation (0),
# die echte Fehlermeldung nannte deshalb "Exit 0" (Live 2026-12-07).
upd_rc=0
timeout 1500 runuser -u "${APP_USER}" -- env HOME="${APP_HOME}" \
        PATH="${APP_HOME}/.local/bin:/usr/local/bin:/usr/bin:/bin" \
        JARVIS_INSTALL_DIR="${INSTALL_DIR}" JARVIS_INSTALL_REF="${INSTALL_REF}" \
        JARVIS_INSTALL_PREREQS=auto JARVIS_INSTALL_YES=1 NO_COLOR=1 TERM=dumb \
        bash "${APP_HOME}/install.sh" --headless --no-launch </dev/null || upd_rc=$?
if [ "$upd_rc" -ne 0 ]; then
    die "Dodaios-Installer fehlgeschlagen (Exit ${upd_rc}).\n  Log oben prüfen; manuell im CT: pct enter <CT-ID> && runuser -u ${APP_USER} -- bash ${APP_HOME}/install.sh --headless --no-launch"
fi
LAUNCHER="${INSTALL_DIR}/.venv/bin/python"
if [ ! -x "${LAUNCHER}" ]; then
    die "Dodaios-venv fehlt nach dem Installer-Lauf: ${LAUNCHER}"
fi
if [ ! -f "${INSTALL_DIR}/dodaios/ui/web/dist/index.html" ]; then
    die "Vorgebaute Web-UI fehlt (${INSTALL_DIR}/dodaios/ui/web/dist/index.html) – ohne sie zeigt der Server nur eine Platzhalter-Seite."
fi
APP_VERSION=$(runuser -u "${APP_USER}" -- env HOME="${APP_HOME}" \
    "${INSTALL_DIR}/.venv/bin/dodaios" --version 2>/dev/null | awk '{print $2; exit}' || true)
if [ -z "${APP_VERSION}" ]; then
    die "dodaios --version lieferte keine Version – Installation unvollständig."
fi
# Klartext-Passwörter (0600, nur root im CT) – der Host liest sie für die
# Summary zurück (Benutzername UND Passwort gehören ans Ende der Installation).
for _n in ui ttyd; do
    case "$_n" in
        ui)   _v="${UI_PASSWORD}" ;;
        ttyd) _v="${TTYD_PASSWORD}" ;;
    esac
    ( umask 077; printf '%s\n' "$_v" > "/root/.dodaios-${_n}-pass.txt" )
done
echo "${APP_VERSION}" > /opt/dodaios/VERSION
chown root:root /opt/dodaios/VERSION
ok_echo "Dodaios ${APP_VERSION} installiert"

echo ">>> Provider-Key für den Supervisor (optional, 0600 in /etc/dodaios) ..."
install -d -m 0750 -o root -g "${APP_USER}" /etc/dodaios
ENV_FILE="/etc/dodaios/dodaios.env"
if [ -n "${API_KEY:-}" ]; then
    ( umask 027; printf '%s=%s\n' "${API_KEY_VAR}" "${API_KEY}" > "${ENV_FILE}" )
    chown root:"${APP_USER}" "${ENV_FILE}"
    chmod 0640 "${ENV_FILE}"
    ok_echo "Provider-Key hinterlegt (${API_KEY_VAR}) – Unit lädt ihn beim Start"
elif [ ! -f "${ENV_FILE}" ]; then
    ( umask 027; printf '# Optional: Provider-Key für den Supervisor-Agenten, z. B.\n# OPENAI_API_KEY=sk-...\n# danach: systemctl restart dodaios\n' > "${ENV_FILE}" )
    chown root:"${APP_USER}" "${ENV_FILE}"
    chmod 0640 "${ENV_FILE}"
    echo "    Kein Key übergeben – Key später in der Web-UI (Setup-Assistent) oder in ${ENV_FILE} setzen."
fi

if [ "${WITH_AGENTS}" = "true" ]; then
    # Agent-CLIs laufen als EIGENER Hintergrund-Job, NICHT im Installationspfad:
    # der Claude-Installer laedt ~100 MB von downloads.claude.ai ohne eigenes
    # Timeout und blockierte den Installer zweimal minutenlang (Live 2026-12-07).
    # Der Server + die Web-UI sind ohne Agenten voll funktionsfaehig; wer die
    # CLIs braucht, sieht den Fortschritt in /var/log/dodaios-agents.log.
    echo ">>> Agent-CLI-Installation als Hintergrund-Job vorbereiten (Claude Code + Codex) ..."
    cat > /usr/local/sbin/dodaios-install-agents <<'AGENTEOF'
#!/usr/bin/env bash
# Installiert die Agent-CLIs als Benutzer dodaios. Laeuft als systemd-Job
# (dodaios-agents.service), damit ein langsamer Download NIE den Installer
# blockiert. Idempotent: vorhandene Binaries werden nicht angefasst.
set -uo pipefail
APP_USER="__APP_USER__"
APP_HOME="__APP_HOME__"
AGENT_ENV="HOME=${APP_HOME} PATH=${APP_HOME}/.local/bin:/usr/local/bin:/usr/bin:/bin"
rc_all=0

install_one() {   # $1 = Name, $2 = URL, $3 = Binary-Pfad, $4 = Interpreter, $5 = Extra-Env
    local name="$1" url="$2" bin="$3" interp="$4" extra="${5:-}"
    if [ -x "$bin" ]; then
        echo "== $name: bereits vorhanden ($bin)"
        return 0
    fi
    echo "== $name: Installer laden ($url)"
    if ! curl -fsSL --retry 3 --max-time 180 "$url" -o "/tmp/${name}-install.sh"; then
        echo "!! $name: Installer-Download fehlgeschlagen"
        return 1
    fi
    chmod 0644 "/tmp/${name}-install.sh"
    echo "== $name: Installation startet (Download des Binaries kann dauern)"
    # 45 min: der Claude-Download lief im CT mehrfach in 10-30-min-Grenzen.
    # rc VOR dem Test abfangen – `if ! cmd; then rc=$?` saehe nur die Negation (0).
    local rc=0
    timeout 2700 runuser -u "$APP_USER" -- env ${AGENT_ENV} ${extra} \
            sh -c "cd \"\$HOME\" && ${interp} /tmp/${name}-install.sh" || rc=$?
    rm -f "/tmp/${name}-install.sh"
    if [ "$rc" -ne 0 ]; then
        echo "!! $name: Installation fehlgeschlagen (Exit $rc)"
        return 1
    fi
    if [ ! -x "$bin" ]; then
        echo "!! $name: Installer lief durch, Binary fehlt aber: $bin"
        return 1
    fi
    ln -sfn "$bin" "/usr/local/bin/$(basename "$bin")"
    echo "== $name: fertig ($("$bin" --version 2>/dev/null | head -n1 || echo unbekannt))"
    return 0
}

install_one claude https://claude.ai/install.sh "${APP_HOME}/.local/bin/claude" bash || rc_all=1
install_one codex  https://chatgpt.com/codex/install.sh "${APP_HOME}/.local/bin/codex" sh \
    "CODEX_NON_INTERACTIVE=true" || rc_all=1

if [ "$rc_all" -eq 0 ]; then
    echo "== Agent-CLIs vollstaendig installiert."
else
    echo "!! Mindestens eine Agent-CLI fehlt. Nachholen:"
    echo "   runuser -u ${APP_USER} -- bash -c 'curl -fsSL https://claude.ai/install.sh | bash'"
    echo "   runuser -u ${APP_USER} -- bash -c 'curl -fsSL https://chatgpt.com/codex/install.sh | sh'"
fi
exit "$rc_all"
AGENTEOF
    sed -i "s|__APP_USER__|${APP_USER}|g; s|__APP_HOME__|${APP_HOME}|g" /usr/local/sbin/dodaios-install-agents
    chmod 0755 /usr/local/sbin/dodaios-install-agents
    ok_echo "Hintergrund-Job vorbereitet (/usr/local/sbin/dodaios-install-agents)"
else
    echo "    --no-agents: Claude Code/Codex werden NICHT installiert."
fi

echo ">>> inotify-Limit anheben (Dodaios beobachtet viele Ordner) ..."
# Der Server startet Watchdog-Beobachter für Skills/Dokumente; am Default-Limit
# (oft 8192) meldet er "inotify watch limit reached" und läuft "degraded".
# Die Sysctl ist in unprivilegierten LXCs oft NICHT schreibbar → best effort;
# bei EPERM bleibt nur der Host-Wert (dann Warnung statt Abbruch).
if sysctl -w fs.inotify.max_user_watches=1048576 >/dev/null 2>&1; then
    printf 'fs.inotify.max_user_watches = 1048576\n' > /etc/sysctl.d/90-dodaios-inotify.conf
    ok_echo "fs.inotify.max_user_watches=1048576"
else
    warn_echo "fs.inotify.max_user_watches im Container nicht erhöhbar (Host-Limit gilt)."
    warn_echo "  Falls /api/health 'degraded' meldet: auf dem HOST ausführen:"
    warn_echo "    sysctl -w fs.inotify.max_user_watches=1048576 && echo 'fs.inotify.max_user_watches = 1048576' >> /etc/sysctl.d/90-dodaios.conf"
fi

echo ">>> Shell-Umgebung für das Webterminal (${APP_USER}) ..."
# ttyd startet 'bash -l': Login-Shell liest .bash_profile -> .bashrc.
if ! grep -q 'dodaios-shell-env' "${APP_HOME}/.bashrc" 2>/dev/null; then
    cat >> "${APP_HOME}/.bashrc" <<ENVEOF
# --- dodaios-shell-env (vom Installer) ---
export PATH="\$HOME/.local/bin:/usr/local/bin:\$PATH"
# --- end dodaios-shell-env ---
ENVEOF
fi
touch "${APP_HOME}/.bash_profile"
chown "${APP_USER}:${APP_USER}" "${APP_HOME}/.bashrc" "${APP_HOME}/.bash_profile" "${APP_HOME}/install.sh"

echo ">>> nginx-Reverse-Proxy (0.0.0.0:${PORT} -> 127.0.0.1:${APP_PORT}, Basic-Auth) ..."
# Dodaios lauscht loopback-only und ist dort OHNE Login erreichbar. Der Proxy
# (a) schaltet Basic-Auth davor (im LAN sonst offen), (b) schreibt Host auf
# "localhost" und einen vorhandenen Origin auf "http://localhost" um – der
# Origin-Guard verlangt Origin == "http://" + Host, sonst 403. Fehlt der
# Origin-Header (normale Browser-Navigation), wird keiner erfunden.
cat > /etc/nginx/conf.d/dodaios-origin-map.conf <<'NGINXEOF'
# Dodaios-Origin-Umschreibung – vom Installer verwaltet.
map $http_origin $dodaios_origin {
    default "http://localhost";
    ""      "";
}
NGINXEOF
cat > /etc/nginx/sites-available/dodaios.conf <<'NGINXEOF'
# Dodaios-Web-UI fürs LAN – vom Installer verwaltet.
server {
    listen 0.0.0.0:__PORT__;
    listen [::]:__PORT__;
    server_name _;

    auth_basic "Dodaios";
    auth_basic_user_file /etc/nginx/.htpasswd-dodaios;

    location / {
        proxy_pass http://127.0.0.1:__APP_PORT__;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host "localhost";
        proxy_set_header Origin $dodaios_origin;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffering off;
        proxy_request_buffering off;
        client_max_body_size 100m;
    }
}
NGINXEOF
sed -i "s/__PORT__/${PORT}/g; s/__APP_PORT__/${APP_PORT}/g" /etc/nginx/sites-available/dodaios.conf
chown root:root /etc/nginx/sites-available/dodaios.conf /etc/nginx/conf.d/dodaios-origin-map.conf
# htpasswd -c überschreibt; nur anlegen, wenn User noch fehlt (Update ändert PW nicht).
if [ ! -f /etc/nginx/.htpasswd-dodaios ] || ! grep -q "^${UI_USER}:" /etc/nginx/.htpasswd-dodaios; then
    htpasswd -bc /etc/nginx/.htpasswd-dodaios "${UI_USER}" "${UI_PASSWORD}" >/dev/null 2>&1
elif [ "${RESET_UI_PW:-0}" = "1" ]; then
    htpasswd -b /etc/nginx/.htpasswd-dodaios "${UI_USER}" "${UI_PASSWORD}" >/dev/null 2>&1
fi
chown root:www-data /etc/nginx/.htpasswd-dodaios
chmod 0640 /etc/nginx/.htpasswd-dodaios
ln -sfn /etc/nginx/sites-available/dodaios.conf /etc/nginx/sites-enabled/dodaios.conf
rm -f /etc/nginx/sites-enabled/default
if ! nginx -t >/dev/null 2>&1; then
    nginx -t
    die "nginx-Konfigtest fehlgeschlagen – siehe Ausgabe oben."
fi
systemctl enable nginx >/dev/null 2>&1
systemctl restart nginx

echo ">>> systemd-Units (User ${APP_USER}, Restart=always) ..."
cat > /etc/systemd/system/dodaios.service <<UNITEOF
[Unit]
Description=Dodaios headless (Multi-Agenten-Orchestrierer, loopback :${APP_PORT})
Documentation=https://github.com/${UPSTREAM_SLUG}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${APP_USER}
Group=${APP_USER}
WorkingDirectory=${INSTALL_DIR}
Environment=HOME=${APP_HOME}
Environment=PYTHONUNBUFFERED=1
Environment=PATH=${APP_HOME}/.local/bin:/usr/local/bin:/usr/bin:/bin
EnvironmentFile=-/etc/dodaios/dodaios.env
ExecStart=${LAUNCHER} -m dodaios.ui.web.launcher --headless
Restart=always
RestartSec=5
TimeoutStopSec=30

[Install]
WantedBy=multi-user.target
UNITEOF

cat > /etc/systemd/system/dodaios-ttyd.service <<UNITEOF
[Unit]
Description=Dodaios Webterminal (ttyd als ${APP_USER}: Claude-/Codex-Login, dodaios-CLI)
Documentation=https://github.com/${UPSTREAM_SLUG}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${APP_USER}
Group=${APP_USER}
WorkingDirectory=${APP_HOME}
Environment=HOME=${APP_HOME}
Environment=PATH=${APP_HOME}/.local/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=/usr/local/bin/ttyd --port ${TTYD_PORT} --credential ${TTYD_USER}:${TTYD_PASSWORD} --max-clients 3 -W bash -l
Restart=always
RestartSec=5
TimeoutStopSec=30

[Install]
WantedBy=multi-user.target
UNITEOF

if [ "${WITH_AGENTS}" = "true" ]; then
    # Agent-CLIs als eigener Oneshot-Job: detached (Type=oneshot + RemainAfterExit),
    # damit kein langer Download einen systemd-Start blockiert (Grube 23: angehängter
    # Main-Process hält sonst Projekt-/Unit-Locks und alle Folgebefehle warten).
    cat > /etc/systemd/system/dodaios-agents.service <<UNITEOF
[Unit]
Description=Dodaios Agent-CLIs nachinstallieren (Claude Code + Codex, im Hintergrund)
Documentation=https://github.com/${UPSTREAM_SLUG}
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=no
ExecStart=/usr/local/sbin/dodaios-install-agents
StandardOutput=append:/var/log/dodaios-agents.log
StandardError=append:/var/log/dodaios-agents.log
TimeoutStartSec=5400

[Install]
WantedBy=multi-user.target
UNITEOF
fi

systemctl daemon-reload
systemctl enable dodaios >/dev/null 2>&1
systemctl enable dodaios-ttyd >/dev/null 2>&1
systemctl restart dodaios
systemctl restart dodaios-ttyd
if [ "${WITH_AGENTS}" = "true" ]; then
    # NICHT enable: der Job soll den Boot nicht blockieren, nur jetzt einmal laufen.
    # --no-block: startet den Job asynchron, der Installer wartet NICHT darauf.
    if systemctl is-active --quiet dodaios-agents 2>/dev/null; then
        echo "    Agent-Job läuft bereits – nicht erneut gestartet."
    elif [ -x "${APP_HOME}/.local/bin/claude" ] && [ -x "${APP_HOME}/.local/bin/codex" ]; then
        echo "    Beide Agent-CLIs sind schon installiert – Job nicht nötig."
    else
        : > /var/log/dodaios-agents.log
        systemctl start --no-block dodaios-agents
        ok_echo "Agent-CLI-Installation läuft im Hintergrund (log: /var/log/dodaios-agents.log)"
    fi
fi

echo ">>> Warten auf Dodaios (127.0.0.1:${APP_PORT}/api/health) ..."
CODE=""
for _ in $(seq 1 90); do
    CODE=$(curl -s -o /dev/null --max-time 3 -w '%{http_code}' "http://127.0.0.1:${APP_PORT}/api/health" || true)
    if [ "$CODE" = "200" ]; then
        break
    fi
    sleep 1
done
if [ "$CODE" != "200" ]; then
    err "Dodaios antwortet nicht (letzter HTTP-Code: ${CODE:-000})."
    journalctl -u dodaios --no-pager 2>/dev/null | tail -n 30 || true
    die "Dodaios läuft nicht wie erwartet – Logs oben."
fi
ok_echo "Dodaios Health: $(curl -s --max-time 3 "http://127.0.0.1:${APP_PORT}/api/health" || true)"

echo ">>> Warten auf Proxy (127.0.0.1:${PORT}) ..."
PCODE=""
for _ in $(seq 1 30); do
    PCODE=$(curl -s -o /dev/null --max-time 3 -w '%{http_code}' "http://127.0.0.1:${PORT}/" || true)
    if [ "$PCODE" = "401" ]; then
        break
    fi
    sleep 1
done
if [ "$PCODE" != "401" ]; then
    err "Proxy antwortet nicht wie erwartet (letzter HTTP-Code: ${PCODE:-000}, erwartet 401 ohne Login)."
    nginx -t 2>&1 || true
    journalctl -u nginx --no-pager 2>/dev/null | tail -n 15 || true
    die "nginx-Proxy läuft nicht wie erwartet – Logs oben."
fi
ACODE=$(curl -s -o /dev/null --max-time 5 -w '%{http_code}' -u "${UI_USER}:${UI_PASSWORD}" \
    -H "Origin: http://192.0.2.10:${PORT}" "http://127.0.0.1:${PORT}/" || true)
if [ "$ACODE" != "200" ]; then
    journalctl -u dodaios --no-pager 2>/dev/null | tail -n 15 || true
    die "Proxy mit Login + fremdem Origin liefert HTTP ${ACODE:-000} (erwartet 200) – Origin-Umschreibung prüfen."
fi
ok_echo "Proxy: ohne Login 401, mit Login 200 (Origin wird umgeschrieben)"

echo ">>> Setup abgeschlossen (Dodaios ${APP_VERSION})."
INNEREOF
}

run_inner_setup() {
    local ct_id="$1"
    header "⚙️  Installiere Dodaios im Container $ct_id"
    # Passwörter: bei Update die BESTEHENDEN aus dem CT übernehmen (sonst ändert
    # ein --update lautlos die Logins), sonst frisch generieren. Ein explizit
    # per Option übergebenes Passwort wird immer gesetzt.
    local reset_ui_pw=0
    if [[ -z "$UI_PASSWORD" ]]; then
        UI_PASSWORD=$(read_ct_pw "$ct_id" ui)
        if [[ -n "$UI_PASSWORD" ]]; then
            ok "Bestehendes UI-Passwort übernommen (Update-Lauf)"
        fi
    else
        reset_ui_pw=1
    fi
    if [[ -z "$UI_PASSWORD" ]]; then
        UI_PASSWORD=$(gen_pw "ui")
    fi
    if [[ -z "$TTYD_PASSWORD" ]]; then
        TTYD_PASSWORD=$(pct exec "$ct_id" -- sh -c \
            "sed -n 's/.*--credential ${TTYD_USER}:\([^ ]*\).*/\1/p' /etc/systemd/system/dodaios-ttyd.service 2>/dev/null | head -n1" || true)
        if [[ -n "$TTYD_PASSWORD" ]]; then
            ok "Bestehendes Terminal-Passwort übernommen (Update-Lauf)"
        fi
    fi
    if [[ -z "$TTYD_PASSWORD" ]]; then
        TTYD_PASSWORD=$(gen_pw "td")
    fi
    # DNS des Hosts in den Container bringen (dort resolvert das Setup garantiert –
    # der DHCP-DNS des Zielnetzes war bei früheren Installationen unzuverlässig).
    local host_dns tz_name
    host_dns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null \
               | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    if [[ -z "$TZ_NAME" ]]; then
        if [[ -r /etc/timezone ]]; then
            TZ_NAME=$(head -n1 /etc/timezone | tr -d '[:space:]' || true)
        fi
        if [[ -z "$TZ_NAME" ]] && command -v timedatectl >/dev/null 2>&1; then
            TZ_NAME=$(timedatectl show -p Timezone --value 2>/dev/null | head -n1 || true)
        fi
        tz_name="${TZ_NAME:-Etc/UTC}"
    else
        tz_name="$TZ_NAME"
    fi
    local ref="$APP_REF" update_mode=0
    if [[ -z "$ref" ]]; then
        ref="$PINNED_REF"
    fi
    if $UPDATE; then
        # LEER übergeben (= neuestes Release): Upstreams resolve_install_ref holt
        # sich den neuesten Tag selbst, und nur ein Tag trägt die vorgebaute UI.
        # Ein `ref=main` würde einen Checkout ohne dist/ erzeugen (Live 2026-12-07).
        ref=""
        update_mode=1
    fi
    local api_key_var="OPENAI_API_KEY"
    case "$API_PROVIDER" in
        anthropic)   api_key_var="ANTHROPIC_API_KEY" ;;
        openai)      api_key_var="OPENAI_API_KEY" ;;
        gemini)      api_key_var="GEMINI_API_KEY" ;;
        openrouter)  api_key_var="OPENROUTER_API_KEY" ;;
    esac
    write_inner_script
    pct push "$ct_id" "$TMP_DIR/setup-inner.sh" /root/setup-inner.sh
    # Variablen via env in den Container (kein Expansion-Heredoc → keine
    # Escaping-Gruben). set -o pipefail: ein Crash im Inner-Script darf nicht
    # durch `tee` maskiert werden (sonst meldet der Host Erfolg, der CT nicht).
    pct exec "$ct_id" -- env APP_NAME="$APP_NAME" APP_USER="$APP_USER" APP_UID="$APP_UID" APP_GID="$APP_GID" \
        INSTALL_REF="$ref" UPSTREAM_SLUG="$UPSTREAM_SLUG" \
        PORT="$PORT" APP_PORT="$APP_PORT" UI_USER="$UI_USER" UI_PASSWORD="$UI_PASSWORD" \
        TTYD_PORT="$TTYD_PORT" TTYD_USER="$TTYD_USER" TTYD_PASSWORD="$TTYD_PASSWORD" TTYD_VERSION="$TTYD_VERSION" \
        WITH_AGENTS="$WITH_AGENTS" UPDATE_MODE="$update_mode" RESET_UI_PW="$reset_ui_pw" \
        API_KEY_VAR="$api_key_var" API_KEY="$API_KEY" \
        HOST_DNS="${host_dns:-1.1.1.1}" TZ_NAME="$tz_name" \
        bash -c 'set -o pipefail; bash /root/setup-inner.sh 2>&1 | tee /var/log/dodaios-setup.log'
}

gen_pw() {
    # Kennung + Zufallsteil, ohne Doppelpunkt (Basic-Auth) – 18 Zeichen.
    local pw=""
    pw=$(openssl rand -base64 15 2>/dev/null | tr '+/' '-_' | tr -d '=\n' || true)
    if [[ -z "$pw" ]]; then
        pw="$(date +%s)"
    fi
    echo "${1}-${pw}"
}

read_ct_pw() {
    # $1 = CT-ID, $2 = "ui" | "ttyd". Liest das im CT gespeicherte Klartext-
    # Passwort (Inner-Script legt es beim Setzen ab) – || true INNERHALB von
    # $() (pipefail-Grube bei pct-exec-Fehlschlag).
    local t=""
    t=$(pct exec "$1" -- cat "/root/.dodaios-${2}-pass.txt" 2>/dev/null | tail -n 1 || true)
    echo "$t"
}

# Zeigt den Control-Key an. Ablage (Upstream, headless): KEIN .control_api_key,
# sondern der 0600-Credential-Store <checkout>/data/credentials.json – dort als
# JSON unter dem Keyring-Slot "jarvis_control_api_key". Reihenfolge im Code:
# keyring -> Datei -> env (JARVIS_CONTROL_API_KEY). Auf einem headless CT gibt es
# keinen Keyring, also greift die Datei; der Wert entsteht beim ERSTEN Serverstart
# (launcher.py: ensure_control_key()), nicht beim Installieren.
# Liest den Control-Key. AUTORITATIV zuerst: Dodaios selbst fragen
# (control_key.ensure_control_key) – die Funktion kennt Keyring, 0600-Datei und
# env-Seed in der richtigen Reihenfolge. Nur wenn das nicht geht (z. B. venv
# kaputt), Fallback auf die bekannten Ablagen. Echte Formate (lokal verifiziert):
#   data/.control_api_key                     – 0600-Fallbackdatei, reiner Wert
#   data/credentials.json                     – {"dodaios\0jarvis_control_api_key": "jctl_…"}
print_control_key() {
    local ct_id="$1" out=""
    out=$(pct exec "$ct_id" -- env APP_USER="${APP_USER}" bash -c '
        H="/home/$APP_USER/.dodaios"
        # 1. Autoritativ: Dodaios fragen (druckt nur den Key).
        if [ -x "$H/.venv/bin/python" ]; then
            HOME="/home/$APP_USER" "$H/.venv/bin/python" -c                 "from dodaios.core import control_key; print(control_key.ensure_control_key() or \"\")" 2>/dev/null | tail -n1 && exit 0
        fi
        # 2. Fallback: 0600-Datei
        if [ -s "$H/data/.control_api_key" ]; then
            cat "$H/data/.control_api_key"; exit 0
        fi
        # 3. Fallback: Credential-Store (keyring-File-Backend)
        if [ -f "$H/data/credentials.json" ]; then
            python3 - "$H/data/credentials.json" <<PYEOF
import json,sys
d=json.load(open(sys.argv[1],encoding="utf-8"))
for k,v in d.items():
    if k.endswith("jarvis_control_api_key") or k=="jarvis_control_api_key":
        if isinstance(v,dict):
            v=v.get("jarvis_control_api_key") or v.get("password") or ""
        print(v); break
PYEOF
        fi
    ' 2>/dev/null | tail -n1 || true)
    # Leerzeichen/Steuerzeichen weg, nur ein jctl_-Token behalten.
    out=$(printf '%s' "$out" | tr -d '[:space:]' | grep -o 'jctl_[A-Za-z0-9_-]*' | head -n1 || true)
    echo "$out"
}

get_installed_version() {
    local v=""
    v=$(pct exec "$1" -- cat /opt/dodaios/VERSION 2>/dev/null | tail -n 1 || true)
    echo "$v"
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
    local ct_id="$1" tries=0 code="" state=""

    header "✅ Verifikation"

    local svc
    for svc in dodaios dodaios-ttyd nginx; do
        tries=0
        while true; do
            if pct exec "$ct_id" -- systemctl is-active --quiet "$svc" 2>/dev/null; then
                ok "Service $svc läuft"
                break
            fi
            tries=$((tries + 1))
            if [[ $tries -ge 30 ]]; then
                local diag
                diag=$(pct exec "$ct_id" -- sh -c "
                    echo \"--- journalctl -u $svc ---\"
                    journalctl -u $svc --no-pager 2>/dev/null | tail -n 20 || true
                " 2>/dev/null || true)
                die "Service $svc läuft nicht.\n\n${diag}"
            fi
            sleep 1
        done
    done

    # Dodaios direkt (Loopback im CT)
    tries=0
    while true; do
        code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
               "http://127.0.0.1:${APP_PORT}/api/health" || true)
        if [[ "$code" == "200" ]]; then
            ok "Dodaios Health antwortet (HTTP 200 auf 127.0.0.1:${APP_PORT})"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            local diag
            diag=$(pct exec "$ct_id" -- sh -c '
                echo "--- Listener (ss -tlnp) ---"
                ss -tlnp 2>/dev/null | grep -E ":47821" || echo "  (KEIN Listener auf Port 47821)"
                ss -tlnp 2>/dev/null | grep -E ":__PORT__" || echo "  (KEIN Listener auf Proxy-Port)"
                echo "--- journalctl -u dodaios ---"
                journalctl -u dodaios --no-pager 2>/dev/null | tail -n 12 || true
                echo "--- systemd-Unit ---"
                systemctl cat dodaios --no-pager 2>/dev/null | grep -E "ExecStart|User=|Restart" || true
            ' 2>/dev/null | sed "s/__PORT__/${PORT}/" || true)
            die "Dodaios antwortet nicht (letzter HTTP-Code: ${code:-unbekannt}).\n\n${diag}"
        fi
        sleep 1
    done

    # Proxy (LAN-Zugang) – im CT mit Login; vom PROXMOX-HOST aus mit Login.
    tries=0
    while true; do
        code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
               -u "${UI_USER}:${UI_PASSWORD}" "http://127.0.0.1:${PORT}/" || true)
        if [[ "$code" == "200" ]]; then
            ok "Proxy antwortet (HTTP 200 mit Login auf 127.0.0.1:${PORT}/)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            local diag
            diag=$(pct exec "$ct_id" -- sh -c '
                echo "--- nginx-Konfigtest ---"
                nginx -t 2>&1 || true
                echo "--- journalctl -u nginx ---"
                journalctl -u nginx --no-pager 2>/dev/null | tail -n 12 || true
            ' 2>/dev/null || true)
            die "Proxy antwortet nicht (letzter HTTP-Code: ${code:-unbekannt}).\n\n${diag}"
        fi
        sleep 1
    done

    local ct_ip="" host_code="" noauth=""
    ct_ip=$(get_ct_ip "$ct_id")
    if [[ -n "$ct_ip" ]]; then
        host_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -u "${UI_USER}:${UI_PASSWORD}" \
                    "http://${ct_ip}:${PORT}/" || true)
        if [[ "$host_code" == "200" ]]; then
            ok "Vom Host erreichbar: http://${ct_ip}:${PORT} (HTTP 200 mit Login)"
        else
            warn "Im CT OK, aber vom Proxmox-Host nicht erreichbar (HTTP ${host_code:-000} über http://${ct_ip}:${PORT})."
            info "Prüfe CT-Firewall (pct config $ct_id | grep -E 'net0|firewall') und Bridge-Setup."
        fi
        noauth=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${ct_ip}:${PORT}/" || true)
        if [[ "$noauth" == "401" ]]; then
            ok "Ohne Login gibt der Proxy 401 – die UI ist im LAN nicht offen."
        else
            warn "Ohne Login kommt HTTP ${noauth:-000} statt 401 – Basic-Auth prüfen (nginx)."
        fi
    fi

    # Agent-CLIs: laufen als Hintergrund-Job, dürfen die Installation NICHT aufhalten
    if $WITH_AGENTS; then
        local bin v="" agent_busy=""
        agent_busy=$(pct exec "$ct_id" -- sh -c \
            'systemctl is-active dodaios-agents 2>/dev/null || true' || true)
        for bin in claude codex; do
            v=$(pct exec "$ct_id" -- sh -c "timeout 60 /usr/local/bin/${bin} --version 2>/dev/null | head -n1" || true)
            if [[ -n "$v" ]]; then
                ok "Agent-CLI ${bin}: ${v}"
            elif [[ "$agent_busy" == "activating" || "$agent_busy" == "active" ]]; then
                info "Agent-CLI ${bin} wird noch im Hintergrund installiert"
            else
                warn "Agent-CLI ${bin} fehlt – Webterminal: ${ONE_LINER} --status"
            fi
        done
        if [[ "$agent_busy" == "activating" || "$agent_busy" == "active" ]]; then
            info "Fortschritt: pct exec $ct_id -- tail -f /var/log/dodaios-agents.log"
        fi
    fi

    # Autostart-Status (Reboot-Sicherheit)
    state=$(pct config "$ct_id" 2>/dev/null | awk -F': ' '/^onboot:/ {print $2}' | tr -d ' ' || true)
    if [[ "$state" == "1" ]]; then
        ok "Autostart: onboot=1 (Container startet nach Host-Reboot automatisch)"
    else
        warn "Autostart: onboot ist nicht gesetzt (pct set $ct_id --onboot 1)"
    fi
    local enable_ok=true
    for svc in dodaios dodaios-ttyd nginx; do
        if ! pct exec "$ct_id" -- systemctl is-enabled --quiet "$svc" 2>/dev/null; then
            enable_ok=false
            warn "Service $svc ist nicht enabled – nach Container-Reboot startet er nicht."
        fi
    done
    if $enable_ok; then
        ok "Alle Services sind enabled (starten beim Booten des Containers automatisch)"
    fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    header "🤖  Dodaios ist bereit!"

    local ct_ip installed_version="" control_key=""
    ct_ip=$(get_ct_ip "$CT_ID")
    if [[ -z "$ct_ip" ]]; then
        ct_ip="<IP-ADRESSE>"
    fi
    installed_version=$(get_installed_version "$CT_ID")
    control_key=$(print_control_key "$CT_ID")
    if [[ -z "$UI_PASSWORD" ]]; then
        UI_PASSWORD=$(read_ct_pw "$CT_ID" ui)
    fi
    if [[ -z "$TTYD_PASSWORD" ]]; then
        TTYD_PASSWORD=$(read_ct_pw "$CT_ID" ttyd)
    fi

    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}  🌐 Web-UI:     http://${ct_ip}:${PORT}${NC}"
    echo -e "  ${GREEN}     Login:      ${UI_USER} / ${UI_PASSWORD:-<PW s. Log>}${NC}"
    echo -e "  ${GREEN}  🐚 Terminal:   http://${ct_ip}:${TTYD_PORT}  (Login: ${TTYD_USER} / ${TTYD_PASSWORD:-<PW s. Log>})${NC}"
    if [[ -n "$installed_version" ]]; then
        echo -e "  ${GREEN}  📦 Version:    Dodaios ${installed_version}${NC}"
    fi
    echo -e "  ${GREEN}  🔧 Installer:  v${INSTALLER_VERSION}${NC}"
    if [[ -n "$control_key" ]]; then
        echo -e "  ${GREEN}  🔑 Control-Key: ${control_key}${NC}"
    else
        echo -e "  ${YELLOW}  🔑 Control-Key: noch nicht erzeugt${NC}"
    fi
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo ""
    if [[ -z "$control_key" ]]; then
        echo -e "  ${CYAN}Control-Key (für Skripte/Control-API, nicht für die UI):${NC}"
        echo "  Er entsteht beim ersten Serverstart und liegt headless im 0600-Store"
        echo "  des App-Users: <checkout>/data/credentials.json (Schlüssel"
        echo "  jarvis_control_api_key). Auslesen sobald der Dienst läuft:"
        echo "    pct exec ${CT_ID} -- python3 -c 'import json;print(json.load(open(\"/home/${APP_USER}/.dodaios/data/credentials.json\"))[\"jarvis_control_api_key\"])'"
        echo ""
    fi
    echo "  1. Web-UI öffnen (Login oben) – der einmalige Setup-Assistent fragt"
    echo "     Sprache und mindestens EINEN Provider-Key (OpenAI/Anthropic/Gemini/"
    echo "     OpenRouter; alternativ Ollama). Die Keys traegt der Assistent bzw."
    echo "     spaeter Settings → Provider DIREKT IN DER UI ein; sie landen im"
    echo "     Keyring/Slotstore des App-Users (Fallback: /etc/dodaios/dodaios.env,"
    echo "     dort per --api-key/--api-provider oder von Hand)."
    if $WITH_AGENTS; then
        echo "  2. Agenten-Login im Webterminal http://${ct_ip}:${TTYD_PORT}:"
        echo "       'claude' starten → OAuth/Paste-Code (Claude Pro/Max)"
        echo "       'codex login' → ChatGPT-Konto"
        echo "     Die CLIs selbst installieren sich gerade im Hintergrund:"
        echo "       pct exec ${CT_ID} -- tail -f /var/log/dodaios-agents.log"
    else
        echo "  2. Agent-CLIs bei Bedarf selbst nachziehen (Webterminal):"
        echo "       curl -fsSL https://claude.ai/install.sh | bash"
    fi
    echo "  3. Projekte für die Agenten nach /home/${APP_USER}/projects klonen"
    echo "     (die Agenten arbeiten im Container – lokale Ordner des Arbeits-PCs"
    echo "     sehen sie NICHT)."
    echo ""
    echo -e "  ${CYAN}Sicherheit & Betrieb:${NC}"
    echo "  - Dodaios ist upstream loopback-only und dort ohne Login; der nginx-Proxy"
    echo "    (Port ${PORT}) setzt Basic-Auth davor und schreibt Host/Origin um."
    echo "  - Die Steuerung von Coding-Agenten mit eigenen Keys ist mächtig – Port"
    echo "    ${PORT}/${TTYD_PORT} NICHT per Router-Portforwarding ins Internet stellen."
    echo "  - Provider-Key: /etc/dodaios/dodaios.env (0600) oder in der Web-UI setzen."
    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:    ${ONE_LINER} --status"
    echo "  Update:    ${ONE_LINER} --update"
    echo "  Deinstall: ${ONE_LINER} --uninstall"
    echo "  Logs:      pct exec ${CT_ID} -- journalctl -u dodaios -f"
    echo "  Terminal:  pct enter ${CT_ID}"
    echo ""
}

do_install() {
    header "🤖 Installiere Dodaios (LXC)"
    info "Installer-Version: v${INSTALLER_VERSION}  |  Pin: ${PINNED_REF}"
    info "Modus: headless (kein Desktop-Fenster), Web-UI :${PORT}, Agents: $(if $WITH_AGENTS; then echo 'Claude Code + Codex'; else echo 'keine'; fi)"

    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi
    if ! command -v openssl >/dev/null 2>&1; then
        die "openssl fehlt auf dem Host (Passwort-Generierung)."
    fi

    # Bereits vorhanden?
    local existing
    existing=$(resolve_ct_id || true)
    if [[ -n "$existing" ]]; then
        if $FORCE_RECREATE; then
            # Gleiche CT-ID wiederverwenden, wenn der Nutzer keine gesetzt hat –
            # sonst rutscht der Neu-Container auf die nächste freie ID ab 200.
            if [[ -z "$CT_ID" ]]; then
                CT_ID="$existing"
            fi
            warn "Container $existing ($CT_HOSTNAME) existiert – --force: lösche und lege neu an."
            warn "DAMIT VERLIEREN ALLE DATEN (Checkout, Konfiguration, Agenten-Login)!"
            pct stop "$existing" || true
            pct destroy "$existing" --purge
        else
            die "Container $existing mit Hostname '$CT_HOSTNAME' existiert bereits.\n  Update:  ${ONE_LINER} --update\n  Neu aufsetzen (Daten weg):  ${ONE_LINER} --force"
        fi
    fi

    # Debian-Template sicherstellen (13 bevorzugt = Python 3.13; Fallback 12 = 3.11)
    header "🧱 Container-Template"
    # Arch-Filter (arm64-Template-Falle): im Template-Cache kann ein Template
    # einer FREMDEN Architektur liegen. pct create nimmt es an, pct start
    # scheitert dann mit "Exec format error"/"Failed to spawn".
    local host_arch want_suffix
    host_arch=$(dpkg --print-architecture 2>/dev/null || uname -m)
    case "$host_arch" in
        amd64)          want_suffix="amd64" ;;
        arm64|aarch64)  want_suffix="arm64" ;;
        *)              want_suffix="$host_arch" ;;
    esac
    info "Host-Architektur: ${host_arch} → Templates mit '_${want_suffix}'"

    # stdin: Template-Namen; Ausgabe: neuestes zur Host-Arch passendes
    # debian-12/13-standard. `sort -rV` stellt 13 vor 12.
    tmpl_pick() {
        grep -E "debian-1[23]-standard[^ ]*_${want_suffix}\\.tar\\.zst\$" | sort -rV | head -n1 || true
    }
    local template=""
    # || true an JEDER Zuweisung: ohne Treffer liefert die Pipeline Exit 1 –
    # ohne Absicherung killt set -e die Zuweisung (Grube).
    template=$(pveam list local 2>/dev/null | awk '{print $1}' | sed 's|^.*vztmpl/||' | tmpl_pick || true)
    if [[ -z "$template" ]]; then
        info "Kein Debian-13/12-Standard-Template (${want_suffix}) im Cache – lade es herunter ..."
        pveam update
        template=$(pveam available --section system 2>/dev/null | awk '{print $2}' | tmpl_pick || true)
        if [[ -z "$template" ]]; then
            die "Kein Debian-13/12-Standard-Template für '${want_suffix}' gefunden.\n  Vorhandene (evtl. fremdarchig): $(pveam list local 2>/dev/null | awk '{print $1}' | tr '\n' ' ')"
        fi
        pveam download local "$template"
    fi
    ok "Template: $template"

    # ID & Root-Passwort
    if [[ -z "$CT_ID" ]]; then
        CT_ID=$(find_free_id)
        info "Nächste freie CT-ID: $CT_ID"
    fi
    if [[ -z "$CT_PASSWORD" ]]; then
        CT_PASSWORD=$(openssl rand -base64 12 2>/dev/null || true)
        if [[ -z "$CT_PASSWORD" ]]; then
            CT_PASSWORD="dd-$(date +%s)"
        fi
    fi

    # Container anlegen
    header "🚀 Erzeuge Container $CT_ID ($CT_HOSTNAME)"
    local net0="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP},firewall=0"
    if [[ -n "$CT_GATEWAY" ]]; then
        net0+=",gateway=${CT_GATEWAY}"
    fi
    local ssh_keys_args=()
    if [[ -n "$CT_SSHKEY" ]]; then
        if [[ "$CT_SSHKEY" == http://* || "$CT_SSHKEY" == https://* ]]; then
            info "Lade SSH-Public-Key herunter ..."
            wget -q --tries=3 -O "$TMP_DIR/sshkey.pub" "$CT_SSHKEY" || die "SSH-Key-URL nicht ladbar: $CT_SSHKEY"
        elif [[ -f "$CT_SSHKEY" ]]; then
            cp "$CT_SSHKEY" "$TMP_DIR/sshkey.pub"
        else
            die "SSH-Key-Datei nicht gefunden: $CT_SSHKEY"
        fi
        if [[ ! -s "$TMP_DIR/sshkey.pub" ]]; then
            die "SSH-Key-Datei ist leer: $CT_SSHKEY"
        fi
        ok "SSH-Public-Key wird in den Container installiert (ssh-key-Login als root)"
        ssh_keys_args=(--ssh-public-keys "$TMP_DIR/sshkey.pub")
    fi
    pct create "$CT_ID" "local:vztmpl/${template}" \
        --hostname "$CT_HOSTNAME" \
        --cores "$CT_CORES" \
        --memory "$CT_MEMORY" \
        --swap "$CT_SWAP" \
        --rootfs "${CT_STORAGE}:${CT_ROOTFS}" \
        --net0 "$net0" \
        --unprivileged 1 \
        --onboot 1 \
        --password "$CT_PASSWORD" \
        "${ssh_keys_args[@]}"
    ok "Container $CT_ID erstellt"

    # pct create --start liefert selbst bei gescheitertem Spawn Exit 0 –
    # deshalb Start + Status-Poll getrennt.
    if ! pct start "$CT_ID"; then
        die "Container $CT_ID konnte nicht gestartet werden.\n  Prüfe: pct start $CT_ID (Template-Architektur '${want_suffix}'?)"
    fi
    local state=""
    for _ in $(seq 1 15); do
        state=$(pct status "$CT_ID" 2>/dev/null | awk '{print $2}' || true)
        if [[ "$state" == "running" ]]; then
            break
        fi
        sleep 1
    done
    if [[ "$state" != "running" ]]; then
        die "Container $CT_ID startet nicht (Status: ${state:-unbekannt}) – meist ein Template der falschen Architektur.\n  Prüfe: pct start $CT_ID; pveam list local | grep ${want_suffix}"
    fi
    ok "Container $CT_ID gestartet"

    wait_for_ct_network "$CT_ID"
    verify_ct_dns "$CT_ID"

    run_inner_setup "$CT_ID"
    verify_installation "$CT_ID"
    print_summary
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
    header "🔄 Update Dodaios (neuestes Release)"

    local ct_id
    ct_id=$(resolve_ct_id || true)
    if [[ -n "$CT_ID" && -z "$ct_id" ]]; then
        die "Container mit --id ${CT_ID} existiert nicht."
    fi
    if [[ -z "$ct_id" ]]; then
        die "Kein Container mit Hostname '$CT_HOSTNAME' gefunden.\n  Erst installieren:  ${ONE_LINER}"
    fi
    CT_ID="$ct_id"
    ensure_ct_running "$ct_id"
    verify_ct_dns "$ct_id"

    run_inner_setup "$ct_id"
    verify_installation "$ct_id"

    ok "Update abgeschlossen – Konfiguration (~/.dodaios), Logins und Passwörter blieben erhalten."
    info "Agent-CLIs (claude/codex) bleiben, wie sie sind – Updates dafür: 'claude update' im Webterminal."
    print_summary
}

do_uninstall() {
    header "🗑️  Deinstalliere Dodaios"

    local ct_id
    ct_id=$(resolve_ct_id || true)
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden – nichts zu tun."
        return 0
    fi
    CT_ID="$ct_id"

    warn "Container $ct_id ($CT_HOSTNAME) wird GESTOPPT und GELÖSCHT."
    warn "Damit sind auch Checkouts, Provider-Keys und die Agenten-Logins weg!"
    warn "  Sichern:  pct exec $ct_id -- tar -C /home -czf /tmp/dodaios-home.tgz ${APP_USER}"
    if ! $ASSUME_YES; then
        local answer=""
        if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
            die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.\n  Erzwingen:  ${ONE_LINER} --uninstall --yes"
        fi
        if [[ "$answer" != "ja" ]]; then
            info "Abgebrochen – nichts gelöscht."
            return 0
        fi
    fi
    pct stop "$ct_id" || true
    pct destroy "$ct_id" --purge
    ok "Container $ct_id entfernt."
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
    header "📊 Status Dodaios"
    info "Installer-Version: v${INSTALLER_VERSION}"

    local ct_id
    ct_id=$(resolve_ct_id || true)
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden."
        info "Installieren:  ${ONE_LINER}"
        return 0
    fi
    CT_ID="$ct_id"

    pct list 2>/dev/null | awk -v id="$ct_id" '$1==id {print "Container:  " $1 " (" $2 ") – " $NF}'

    # Gestoppten CT nicht als "Service läuft nicht" fehldeklarieren
    local state
    state=$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" != "running" ]]; then
        warn "Container $ct_id ist nicht gestartet (${state:-unbekannt}) – Services/Version ohne Start nicht prüfbar."
        info "Starten:    pct start $ct_id"
        return 0
    fi

    local svc
    for svc in dodaios dodaios-ttyd nginx; do
        if pct exec "$ct_id" -- systemctl is-active --quiet "$svc" 2>/dev/null; then
            ok "Service:   $svc läuft"
        else
            err "Service:   $svc läuft NICHT"
            info "Logs:      pct exec $ct_id -- journalctl -u $svc -e"
        fi
    done

    local installed_version=""
    installed_version=$(get_installed_version "$ct_id")
    if [[ -n "$installed_version" ]]; then
        info "Version:   Dodaios ${installed_version}"
    else
        warn "Version:   nicht ermittelbar (App installiert?)"
    fi

    local ip code="" health=""
    ip=$(get_ct_ip "$ct_id")
    if [[ -n "$ip" ]]; then
        UI_PASSWORD=$(read_ct_pw "$ct_id" ui)
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -u "${UI_USER}:${UI_PASSWORD}" \
               "http://${ip}:${PORT}/" || true)
        if [[ "$code" == "200" ]]; then
            ok "Web-UI:    http://${ip}:${PORT}  (HTTP 200 mit Login)"
        else
            warn "Web-UI:    HTTP-Code ${code:-unbekannt} von http://${ip}:${PORT} (Login ${UI_USER})"
        fi
        health=$(pct exec "$ct_id" -- curl -s --max-time 5 "http://127.0.0.1:${APP_PORT}/api/health" 2>/dev/null || true)
        if [[ "$health" == *'"ok":true'* ]]; then
            ok "Health:    ${health}"
        else
            warn "Health:    ${health:-keine Antwort}"
        fi
    else
        warn "Container hat keine IP (läuft er?)."
    fi

    local onboot=""
    onboot=$(pct config "$ct_id" 2>/dev/null | awk -F': ' '/^onboot:/ {print $2}' | tr -d ' ' || true)
    if [[ "$onboot" == "1" ]]; then
        ok "Autostart: onboot=1"
    else
        warn "Autostart: onboot nicht gesetzt (pct set $ct_id --onboot 1)"
    fi
}

# ── Control-Key anzeigen ──────────────────────────────────────────────────
do_show_control_key() {
    local ct_id key=""
    ct_id=$(resolve_ct_id || true)
    if [[ -z "$ct_id" ]]; then
        die "Kein Container mit Hostname '$CT_HOSTNAME' gefunden.\n  Installation:  ${ONE_LINER}"
    fi
    CT_ID="$ct_id"
    ensure_ct_running "$ct_id" >/dev/null 2>&1 || true
    key=$(print_control_key "$ct_id")
    if [[ -n "$key" ]]; then
        echo "$key"
        return 0
    fi
    warn "Control-Key noch nicht ermittelbar (Dienst lief noch nie?)."
    info "Dienst starten und erneut abfragen: pct exec ${ct_id} -- systemctl restart dodaios"
    info "Ablagen: ~/.dodaios/data/.control_api_key oder data/credentials.json"
    return 0
}


# ── Login-Diagnose (warum "please sign in"?) ────────────────────────────────
# Fragt Dodaios selbst nach seinem Auth-Verdikt (freshest_claude_oauth) und zeigt
# die Credential-Datei. Upstream akzeptiert NUR echte OAuth-Bearer (sk-ant-oat…),
# einen API-Key zaehlt NICHT als Login (claude_credentials._parse_oauth_data).
do_login_check() {
    local ct_id
    ct_id=$(resolve_ct_id || true)
    if [[ -z "$ct_id" ]]; then
        die "Kein Container mit Hostname '$CT_HOSTNAME' gefunden.\n  Installation:  ${ONE_LINER}"
    fi
    CT_ID="$ct_id"
    ensure_ct_running "$ct_id" >/dev/null 2>&1 || true
    header "🔎 Login-Diagnose in Container $ct_id"
    pct exec "$ct_id" -- env PY_BIN="/home/${APP_USER}/.dodaios/.venv/bin/python" bash -c "$(cat <<'DIAGEOF'
H="$HOME"
echo "== HOME: $H"
echo "== Wer bin ich: $(id -un) ($(id -u))"

echo
echo "== 1) Claude-Binary"
for b in "$H/.local/bin/claude" /usr/local/bin/claude; do
    if [ -x "$b" ]; then
        printf '   %s -> %s\n' "$b" "$("$b" --version 2>/dev/null | head -n1)"
    else
        printf '   FEHLT: %s\n' "$b"
    fi
done

echo
echo "== 2) Verzeichnisse, die Dodaios prueft (claude_config_dirs)"
P="${PY_BIN}"
if [ -x "${PY_BIN}" ]; then
    "${PY_BIN}" - <<'PY' 2>/dev/null || echo "   (python-Aufruf fehlgeschlagen)"
from dodaios.claude_credentials import claude_config_dirs, freshest_claude_oauth
for d in claude_config_dirs():
    f = d / ".credentials.json"
    print(f"   {d}   Datei: {'JA' if f.is_file() else 'nein'}")
print()
s = freshest_claude_oauth()
print(f"   VERDIKT: status={s.status!r} dir={s.config_dir} sub={s.subscription_type}")
if s.status == "absent":
    print("   -> Dodaios findet KEINEN Login. Genau das zeigt die UI als 'please sign in'.")
elif s.status == "expired":
    print("   -> Login vorhanden, aber abgelaufen" + (" (Refresh-Token da: CLI erneuert beim naechsten Lauf)" if s.refresh_token_present else " OHNE Refresh-Token"))
else:
    print("   -> Login GUELTIG. Wenn die UI trotzdem meckert, ist es der Dienst-Zustand (Neustart).")
PY
else
    echo "   venv fehlt: ${PY_BIN}"
fi

echo
echo "== 3) Inhalt der Credential-Datei (Token maskiert)"
for f in "$H/.claude/.credentials.json" "$H/.claude.json"; do
    if [ -f "$f" ]; then
        ls -l "$f"
        "${PY_BIN}" - "$f" <<'PY' 2>/dev/null
import json,sys
d=json.load(open(sys.argv[1],encoding="utf-8"))
o=d.get("claudeAiOauth") if isinstance(d,dict) else None
if not isinstance(o,dict):
    print("   kein claudeAiOauth-Block -> Dodaios zaehlt das NICHT als Login")
    print("   vorhandene Top-Keys:", list(d)[:8] if isinstance(d,dict) else type(d).__name__)
else:
    t=o.get("accessToken") or ""
    print("   accessToken:", (t[:12]+"…"+t[-4:]) if len(t)>16 else ("<leer>" if not t else t))
    print("   Praefix sk-ant-oat:", t.startswith("sk-ant-oat"), "<- muss True sein")
    print("   subscriptionType:", o.get("subscriptionType"))
    exp=o.get("expiresAt")
    if isinstance(exp,(int,float)) and exp>0:
        import datetime
        secs=exp/1000 if exp>1e12 else exp
        print("   expiresAt:", datetime.datetime.fromtimestamp(secs).isoformat(), "(jetzt:", datetime.datetime.now().isoformat()+")")
    print("   refreshToken vorhanden:", bool(o.get("refreshToken")))
PY
    else
        echo "   fehlt: $f"
    fi
done

echo
echo "== 4) Sieht der DIENST denselben Home?"
systemctl show dodaios -p Environment --no-pager 2>/dev/null | tr ' ' '\n' | grep -E '^(HOME|PATH)=' || echo "   (keine Environment-Zeile lesbar)"

echo
echo "== 5) Letzte Dienst-Logzeilen zu Auth/Login"
journalctl -u dodaios --no-pager -n 300 2>/dev/null | grep -iE "claude|oauth|login|sign|auth" | tail -n 12 || echo "   (keine Treffer)"
echo
echo "== Fertig. Sag mir, welche Zeilen bei 2) VERDIKT und 3) stehen."
DIAGEOF
)"
    return 0
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"

TMP_DIR=$(mktemp -d)

if $UNINSTALL; then
    do_uninstall
elif $UPDATE; then
    do_update
elif $LOGIN_CHECK; then
    do_login_check || true
elif $SHOW_CONTROL_KEY; then
    do_show_control_key || true
elif $STATUS_CHECK; then
    do_status
else
    do_install
fi
