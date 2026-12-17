#!/bin/bash

# ==============================================================================
# Script: auto_update.sh
# Description: Automatisches Update-Skript für APT, Snap und Docker.
# ==============================================================================

# ==============================================================================
# Konfiguration aus /etc/server-monitoring/ einlesen
# ------------------------------------------------------------------------------
# Dieser Block ist in allen Skripten des Repositorys gleich. Er steht bewusst in
# jedem Skript, damit jedes einzeln kopiert werden kann.
# ==============================================================================

CONFIG_DIR="${SERVER_MONITORING_CONFIG_DIR:-/etc/server-monitoring}"

config_warn() {
    echo "WARNUNG: $*" >&2
    if command -v logger >/dev/null 2>&1; then
        logger -t server-monitoring -- "$*"
    fi
}

# Liest eine Config-Datei ein, falls vorhanden. Sie wird als Shell-Code mit
# den Rechten des Skripts (meist root) ausgeführt und deshalb nur akzeptiert,
# wenn sie root gehört und weder für die Gruppe noch für andere schreibbar ist.
load_config() {
    local file="$1" owner mode
    [ -e "$file" ] || return 0
    if [ ! -f "$file" ] || [ ! -r "$file" ]; then
        config_warn "$file ist keine lesbare Datei und wird ignoriert."
        return 0
    fi
    read -r owner mode < <(stat -c '%u %a' "$file")
    if [ "$owner" != "0" ] || (( 8#$mode & 8#022 )); then
        config_warn "$file wird ignoriert: muss root gehören und darf nur für root schreibbar sein (chown root:root, chmod 600)."
        return 0
    fi
    # shellcheck source=/dev/null
    . "$file"
}

# Werte, die beim Aufruf als Umgebungsvariable gesetzt sind (z. B. in der
# Crontab), gehen den Config-Dateien vor. remember_env merkt sie sich vor dem
# Setzen der Standardwerte, apply_env stellt sie nach dem Einlesen wieder her.
# Leere Variablen zählen als nicht gesetzt.
declare -A ENV_OVERRIDES=()
remember_env() {
    local var
    for var in "$@"; do
        if [ -n "${!var-}" ]; then
            ENV_OVERRIDES[$var]="${!var}"
        fi
    done
}
apply_env() {
    local var
    for var in "${!ENV_OVERRIDES[@]}"; do
        printf -v "$var" '%s' "${ENV_OVERRIDES[$var]}"
    done
}

# Setzt eine Variable auf den Standardwert zurück, wenn sie keine
# nicht-negative ganze Zahl enthält, damit ein Tippfehler in der Config keinen
# Zahlenvergleich abbrechen lässt.
require_number() {
    local var="$1" default="$2"
    if ! [[ "${!var}" =~ ^[0-9]+$ ]]; then
        config_warn "Ungültiger Wert $var='${!var}' (erwartet: Zahl) - verwende $default."
        printf -v "$var" '%s' "$default"
    fi
}

# Der gesamte Ablauf steckt in main(), damit die Ausgabe durch eine Pipeline
# laufen kann. Die Shell wartet auf das letzte Glied einer Pipeline, sodass
# beim Skriptende keine Zeilen mehr offen im Puffer stehen.
main() {
    HOSTNAME=$(hostname)

    # === Konfiguration ===
    # Serverspezifische Werte gehören nicht in dieses Skript, sondern nach
    # /etc/server-monitoring/auto-update.conf (siehe README). Vorrang,
    # aufsteigend: Standardwert hier < common.conf < auto-update.conf <
    # Umgebungsvariable (z. B. MAIL_MODE=reboot in der Crontab).
    remember_env MAIL_TO DOCKER_DIR MAIL_MODE

    # Empfänger der Mail, mehrere durch Leerzeichen oder Komma getrennt.
    # "root" nutzt die Weiterleitung aus /etc/aliases.
    MAIL_TO="root"
    # Verzeichnis mit den Docker-Compose-Projekten
    DOCKER_DIR="/srv/docker"
    # Wann soll eine Mail verschickt werden?
    #   all    = nach jedem Lauf, bei dem Updates installiert wurden oder ein Reboot ansteht
    #   reboot = nur, wenn ein Reboot erforderlich ist
    MAIL_MODE="all"

    load_config "$CONFIG_DIR/common.conf"
    load_config "$CONFIG_DIR/auto-update.conf"
    apply_env

    [ -n "$MAIL_TO" ] || MAIL_TO="root"
    read -ra MAIL_RCPTS <<< "${MAIL_TO//,/ }"

    case "$MAIL_MODE" in
        all|reboot) ;;
        *)
            echo "Ungültiger MAIL_MODE '$MAIL_MODE' (erlaubt: all, reboot) - verwende 'all'."
            MAIL_MODE="all"
            ;;
    esac

    # === 1. APT-Index aktualisieren (WICHTIG!) ===
    apt-get update -qq

    # === 2. APT-Updates prüfen ===
    SIM_LOG=$(mktemp)
    apt-get -s dist-upgrade > "$SIM_LOG" 2>&1
    APT_PENDING=$(grep -c '^Inst ' "$SIM_LOG")
    rm -f "$SIM_LOG"

    # === 3. Snap-Updates prüfen ===
    SNAP_PENDING=0
    if command -v snap >/dev/null 2>&1; then
        # snap refresh --list gibt bei keinen Updates einen leeren Header oder Fehler aus
        SNAP_PENDING=$(snap refresh --list 2>/dev/null | tail -n +2 | wc -l)
    fi

    # === 4. Docker-Updates prüfen & ausführen ===
    DOCKER_UPDATED=0
    if command -v docker >/dev/null 2>&1; then
        DOCKER_CMD=""
        if docker compose version >/dev/null 2>&1; then
            DOCKER_CMD="docker compose"
        elif command -v docker-compose >/dev/null 2>&1; then
            DOCKER_CMD="docker-compose"
        fi

        if [ -n "$DOCKER_CMD" ]; then        
            for dir in $(find "$DOCKER_DIR" -maxdepth 3 -name "docker-compose.yml" -exec dirname {} +); do
                (
                    cd "$dir" || exit                
                    $DOCKER_CMD pull > /dev/null 2>&1
                
                    # up -d fängt nur Änderungen ab. 
                    # Wir loggen die Ausgabe, um zu sehen, ob wirklich was "recreated" wurde.
                    UPDATED_INFO=$($DOCKER_CMD up -d 2>&1)
                
                    # Prüfen, ob in der Ausgabe 'Recreated' oder 'Started' (bei neuen Images) steht
                    if echo "$UPDATED_INFO" | grep -qE 'Recreated|Updated'; then
                        echo "1" > /tmp/docker_changed_flag
                    fi
                )
                if [ -f /tmp/docker_changed_flag ]; then
                    DOCKER_UPDATED=$((DOCKER_UPDATED + 1))
                    rm -f /tmp/docker_changed_flag
                fi
            done
        fi
    fi

    # === 5. APT & Snap Updates ausführen ===
    APT_INSTALLED=0
    SNAP_INSTALLED=0

    if [ "$APT_PENDING" -gt 0 ]; then
        # Installation der Pakete
        apt-get -y dist-upgrade -qq > /dev/null 2>&1
        apt-get -y autoremove -qq > /dev/null 2>&1
        APT_INSTALLED=$APT_PENDING
    fi

    if [ "$SNAP_PENDING" -gt 0 ]; then
        snap refresh > /dev/null 2>&1
        SNAP_INSTALLED=$SNAP_PENDING
    fi

    # === 6. Mail-Logik ===
    REBOOT_REQUIRED=0
    if [ -f /var/run/reboot-required ]; then
        REBOOT_REQUIRED=1
    fi

    UPDATES_INSTALLED=0
    if [ "$APT_INSTALLED" -gt 0 ] || [ "$SNAP_INSTALLED" -gt 0 ] || [ "$DOCKER_UPDATED" -gt 0 ]; then
        UPDATES_INSTALLED=1
    fi

    # Mail-Versand abhängig von MAIL_MODE:
    #   all    -> wenn etwas installiert wurde oder ein Reboot ansteht
    #   reboot -> nur wenn ein Reboot ansteht
    SEND_MAIL=0
    if [ "$REBOOT_REQUIRED" -eq 1 ]; then
        SEND_MAIL=1
    elif [ "$MAIL_MODE" = "all" ] && [ "$UPDATES_INSTALLED" -eq 1 ]; then
        SEND_MAIL=1
    fi

    if [ "$SEND_MAIL" -eq 1 ]; then

        if [ "$REBOOT_REQUIRED" -eq 1 ]; then
            if [ "$UPDATES_INSTALLED" -eq 1 ]; then
                MAIL_SUBJECT="[${HOSTNAME}] Reboot erforderlich (Updates installiert)"
            else
                MAIL_SUBJECT="[${HOSTNAME}] Reboot erforderlich"
            fi
            REBOOT_MSG="Ein System-Neustart ist erforderlich."
        else
            MAIL_SUBJECT="[${HOSTNAME}] Updates installiert"
            REBOOT_MSG="Kein Neustart erforderlich."
        fi

        UPDATE_DETAILS="Installierte Updates:
- APT Pakete: $APT_INSTALLED
- Snap Pakete: $SNAP_INSTALLED
- Docker Container: $DOCKER_UPDATED"

        if [ "$UPDATES_INSTALLED" -eq 1 ]; then
            INTRO="auf dem Server ${HOSTNAME} wurden Updates durchgeführt."
        else
            INTRO="auf dem Server ${HOSTNAME} wurden bei diesem Lauf keine Updates installiert, aber ein Neustart steht noch aus."
        fi

        MAIL_BODY="Hallo,

$INTRO

$REBOOT_MSG

$UPDATE_DETAILS

Viele Grüße
Dein automatisches Update-Skript"

        echo -e "$MAIL_BODY" | mail -a "Content-Type: text/plain; charset=UTF-8" -s "$MAIL_SUBJECT" "${MAIL_RCPTS[@]}"
    fi

    return 0
}

# Jede Ausgabezeile mit Zeitstempel versehen (für Cron-Logs)
main 2>&1 | while IFS= read -r line; do
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$line"
done
