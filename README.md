# 🤖 DoDaiOS-Server-MultiAiOrchestrator

**Dodaios als One-Click-LXC für Proxmox VE** – im Stil der [Proxmox VE Community Scripts](https://community-scripts.github.io/ProxmoxVE/).

Dodaios ([Dodaios/Dodaios](https://github.com/Dodaios/Dodaios), Apache-2.0) ist ein **lokaler, local-first Multi-Agenten-Orchestrierer**: ein Supervisor-Agent steuert Coding-Agenten (Claude Code, Codex, Cursor CLI, OpenCode, Kimi, GLM, Grok, Antigravity, DeepSeek) parallel in eigenen Git-Worktrees – dazu Missionen, Memory Vault, Wiki, Standing Tasks und eine Browser-UI. Eigene API-Keys, kein Dodaios-Konto, keine Aufschläge.

Dies hier nutzt den **offiziellen Headless-Modus** (`install.sh --headless`, `dodaios serve`): kein Desktop-Fenster, kein Mikrofon, keine Torch-Abhängigkeiten – der Server läuft als systemd-Dienst im Container, die UI kommt aus dem Browser.

## LXC oder lieber der Arbeits-PC?

| | **LXC (dieser Installer)** | **Direkt auf dem Arbeits-PC** |
|---|---|---|
| Läuft 24/7, unabhängig vom Rechner | ✔ | ✘ (nur solange der PC an ist) |
| Agenten sehen deine lokalen Projekte | ✘ – Repos müssen in den Container (`/home/dodaios/projects`, eigener Git-Login) | ✔ direkt |
| Sprachsteuerung / Wake Word / Diktat | ✘ (Server hat kein Mikrofon; Browser-Sprache nur via HTTPS) | ✔ lokal, ohne API-Key |
| Isoliert von deinem Rechner (Agenten führen Befehle aus) | ✔ unprivilegierter Container | ✘ |
| Wartung | `--update`, Snapshot/Backup als Ganzes | im eigenen `$HOME` |

**Faustregel:** Für Standing Tasks, Missionen über Nacht und „immer erreichbar" → LXC. Wer vor allem lokal diktieren will und Agenten an den Ordnern des Rechners arbeiten lassen will → Desktop-Install (`curl -fsSL https://raw.githubusercontent.com/Dodaios/Dodaios/main/install/install.sh | bash`). Beides gleichzeitig geht auch – die Installationen sind unabhängig.

## Installation – Einzeiler

Auf dem Proxmox-Host als **root** ausführen:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DoDaiOS-Server-MultiAiOrchestrator/main/install/dodaios.sh)"
```

Optionen hängt man **hinter dem schließenden Anführungszeichen** an:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DoDaiOS-Server-MultiAiOrchestrator/main/install/dodaios.sh)" --id 210 --memory 4096 --api-provider openai --api-key sk-...
```

### Was der Installer macht

1. Erstellt einen **unprivilegierten LXC** (`dodaios`, Debian 13 bevorzugt, sonst 12; 2 vCPU / 4 GB RAM / 512 MB Swap / 16 GB Disk; DHCP; `onboot: 1`; nächste freie CT-ID ab 200, wählbar via `--id`).
2. Läuft den **offiziellen Dodaios-Installer** als Benutzer `dodaios` mit `--headless --no-launch`, gepinnt auf **v6.1.1** (anderer Stand via `--ref`). `--update` folgt dem neuesten Release-Tag (nur Tags bringen die vorgebaute UI mit, `main` nicht). Die React-UI ist im Release vorgebaut → **kein Node im Container**.
3. Startet die **Claude Code**- und **Codex**-CLI-Installation als **Hintergrund-Job** (`dodaios-agents.service`, `--no-agents` schaltet sie ab). Ein langsamer Download (~100 MB) hält die Installation **nie** auf — der Server ist vorher schon erreichbar. Fortschritt: `pct exec <CT-ID> -- tail -f /var/log/dodaios-agents.log`.
4. Startet drei Services im Container (alle `Restart=always`, `enabled`):
   - `dodaios.service` – Dodaios headless auf `127.0.0.1:47821`
   - `nginx` – **Reverse-Proxy `0.0.0.0:8095 → 127.0.0.1:47821` mit HTTP-Basic-Auth**
   - `dodaios-ttyd.service` – **ttyd-Webterminal auf `:8094`** (Basic-Auth, läuft als `dodaios`) für Agenten-Logins
5. Verifiziert selbst (Services, `/api/health`, Proxy mit/ohne Login, im CT **und** vom Host) und gibt am Ende **URLs, Benutzer und Passwörter** aus. Bei Fehlern kommt die komplette Fehlerkette (Exit-Code, Zeile, Befehl, Log-Auszüge); Neulauf mit vollem Trace: `... " --debug`.

## Erste Schritte

1. **Web-UI öffnen:** `http://CT-IP:8095` (Basic-Auth aus der Summary). Der einmalige Setup-Assistent fragt Sprache und **mindestens einen Provider-Key** (OpenAI, Anthropic, Gemini, OpenRouter, DeepSeek, LiteLLM, NVIDIA; alternativ Ollama). **Die Keys trägst du in der UI ein** — sie landen im Secret-Slotstore des App-Users. Alternativ vorab per `--api-key`/`--api-provider` oder in `/etc/dodaios/dodaios.env` (0600).
2. **Agenten-Login** im Webterminal `http://CT-IP:8094`: `claude` starten → OAuth-Login; `codex login` → ChatGPT-Konto.
3. **Projekte** nach `/home/dodaios/projects` klonen – die Agenten arbeiten **im Container** und sehen die Festplatten des Arbeits-PCs nicht.

## Zugriff & Sicherheit (wichtig!)

Dodaios lauscht upstream **loopback-only** und ist dort **ohne Browser-Login** erreichbar (nur die Control-API verlangt ihren Key). Der Installer setzt deshalb einen nginx-Proxy davor, der

- die UI per **HTTP-Basic-Auth** sperrt (Benutzer `admin`, Passwort wird generiert und in der Summary angezeigt),
- `Host` auf `localhost` umschreibt und einen vorhandenen `Origin`-Header auf `http://localhost` – Dodaios lehnt Anfragen mit fremdem Origin mit **403** ab (`Origin == "http://" + Host`),
- WebSockets durchreicht (Chat/Updates).

Das ist ein **LAN**-Setup. Die Steuerung von Coding-Agenten mit eigenen Keys ist mächtig: Ports **nicht** per Router-Portforwarding ins Internet stellen; für Fernzugriff VPN oder SSH-Tunnel (`ssh -L 8095:CT-IP:8095 root@pve`) nutzen.


## Control-Key

Dodaios erzeugt beim ersten Serverstart einen **Bearer-Key** (`jctl_…`, 256 Bit), der die **Control-API** (`/api/control/*`) schützt — also das, womit Skripte und externe Tools Dodaios fernsteuern. Die Browser-UI braucht ihn **nicht**: im LAN hängt die Basic-Auth davor, auf Loopback ist die UI offen.

```bash
# jederzeit abrufen
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DoDaiOS-Server-MultiAiOrchestrator/main/install/dodaios.sh)" --show-control-key

# oder direkt (headless-Ablage, 0600)
pct exec <CT-ID> -- python3 -c 'import json;print(json.load(open("/home/dodaios/.dodaios/data/credentials.json"))["jarvis_control_api_key"])'
```

Der Installer fragt für den Key **Dodaios selbst** (`control_key.ensure_control_key()`) — das kennt Keyring, Datei und env in der richtigen Reihenfolge. Fallback-Ablagen, falls das venv fehlt: `<checkout>/data/.control_api_key` (0600, reiner Wert) oder `<checkout>/data/credentials.json` (JSON, Schlüssel `dodaios\0jarvis_control_api_key`). Der Key entsteht erst beim ersten Serverstart. Ändern: Wert in `JARVIS_CONTROL_API_KEY` (`/etc/dodaios/dodaios.env`) setzen und `systemctl restart dodaios`. In der UI steht er nur maskiert (`jctl_…abcd`).


### „please sign in" bleibt trotz Login

Dodaios zählt **nur einen echten OAuth-Token** (`sk-ant-oat…`) als Login — ein API-Key im Bearer-Feld gilt nicht (`claude_credentials._parse_oauth_data`). Es prüft `~/.claude/.credentials.json` (bzw. `$CLAUDE_CONFIG_DIR`), und der **Dienst** muss dasselbe `HOME` sehen wie dein Login (meine Unit setzt `HOME=/home/dodaios`).

Diagnose direkt auf dem Host:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DoDaiOS-Server-MultiAiOrchestrator/main/install/dodaios.sh)" --login-check
```

Sie zeigt: Claude-Binary vorhanden, geprüfte Config-Verzeichnisse, das Auth-Verdikt (`valid` / `expired` / `absent`), den maskierten Token samt `sk-ant-oat`-Präfix und die Auth-Zeilen aus dem Dienst-Log.

## Optionen

| Option | Default | Bedeutung |
|---|---|---|
| `--id ID` | nächste freie ab 200 | Container-ID (gilt auch für `--update`/`--status`/`--uninstall`) |
| `--hostname NAME` | `dodaios` | Container-Hostname |
| `--storage NAME` | `local-lvm` | Storage für rootfs |
| `--rootfs GB` | `16` | Disk-Größe |
| `--cores N` / `--memory MB` / `--swap MB` | 2 / 4096 / 512 | Ressourcen |
| `--bridge BR` / `--ip CIDR` / `--gateway GW` | vmbr0 / DHCP / – | Netzwerk |
| `--password PW` / `--sshkey PFAD` | auto / – | Root-Zugang zum CT |
| `--port PORT` | `8095` | LAN-Port der Web-UI |
| `--ui-password PW` | auto | Basic-Auth-Passwort der Web-UI (User `admin`) |
| `--terminal-port P` / `--terminal-password PW` | `8094` / auto | ttyd-Webterminal (User `dodaios`) |
| `--ref REF` | `v6.1.1` | Release-Tag/Commit; `--update` geht aufs neueste Release |
| `--no-agents` | aus | Claude Code + Codex **nicht** vorinstallieren |
| `--api-key KEY` / `--api-provider P` | – / `openai` | Provider-Key für den Supervisor (`anthropic`/`openai`/`gemini`/`openrouter`), landet 0600 in `/etc/dodaios/dodaios.env` |
| `--force` / `--yes` | – | Container neu anlegen (Daten weg) / Rückfragen überspringen |
| `--update` / `--uninstall` / `--status` / `--show-control-key` / `--login-check` / `--debug` | – | Verwaltung |

## Betrieb

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DoDaiOS-Server-MultiAiOrchestrator/main/install/dodaios.sh)" --status
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DoDaiOS-Server-MultiAiOrchestrator/main/install/dodaios.sh)" --update
pct exec <CT-ID> -- journalctl -u dodaios -f
pct exec <CT-ID> -- runuser -u dodaios -- dodaios --doctor
```

- `--update` lässt den offiziellen Installer erneut laufen (neuestes Release) und startet den Dienst neu; Konfiguration (`~/.dodaios`), Logins und Passwörter bleiben erhalten.
- **inotify:** Dodaios beobachtet viele Ordner; meldet `/api/health` `"degraded"`, ist meist das inotify-Limit des Hosts schuld. Der Installer versucht `fs.inotify.max_user_watches=1048576` im CT zu setzen; in unprivilegierten LXCs oft nicht erlaubt → dann auf dem **Host**: `sysctl -w fs.inotify.max_user_watches=1048576`.
- **Agent-CLIs aktualisieren** (`claude update`, Codex-Installer erneut) passiert im Webterminal, nicht per `--update`.

## Bekannte Grenzen des Headless-Betriebs

- Kein Wake Word, keine lokale Spracherkennung, keine Lautsprecher – Sprache läuft über den Browser des Clients und braucht dort HTTPS oder `localhost`.
- Features, die ein Desktop-Fenster brauchen (Orb-Overlay, Tray, Desktop-Automatisierung), sind im Headless-Modus deaktiviert; Chat, Missionen, Wiki, Aufgaben und Agenten-Steuerung funktionieren.

## Lizenz

MIT (Installer). Dodaios selbst: Apache-2.0, © Dodaios-Projekt.
