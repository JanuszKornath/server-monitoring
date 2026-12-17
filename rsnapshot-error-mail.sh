#!/bin/bash

# ==============================================================================
# Script: rsnapshot-error-mail.sh
# Description: Meldet neue rsnapshot-Fehler per Mail. Gemeldet wird nur, was
#              seit dem letzten Lauf hinzugekommen ist, damit ein einmaliger
#              Fehler nicht bei jedem Lauf erneut verschickt wird.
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

# === Konfiguration ===
# Serverspezifische Werte gehören nicht in dieses Skript, sondern nach
# /etc/server-monitoring/rsnapshot-error-mail.conf (siehe README). Vorrang,
# aufsteigend: Standardwert hier < common.conf < rsnapshot-error-mail.conf <
# Umgebungsvariable.
remember_env MAIL_TO LOG_FILE STATEFILE

# Log von rsnapshot (Einstellung "logfile" in /etc/rsnapshot.conf)
LOG_FILE="/var/log/rsnapshot.log"
STATEFILE="/var/tmp/rsnapshot_check.state"
# Empfänger, mehrere durch Leerzeichen oder Komma getrennt.
# "root" nutzt die Weiterleitung aus /etc/aliases.
MAIL_TO="root"

load_config "$CONFIG_DIR/common.conf"
load_config "$CONFIG_DIR/rsnapshot-error-mail.conf"
apply_env

[ -n "$MAIL_TO" ] || MAIL_TO="root"
read -ra MAIL_RCPTS <<< "${MAIL_TO//,/ }"

HOSTNAME=$(hostname)
TIMESTAMP=$(date +"%Y-%m-%d %H:%M:%S")

# Ohne Log gibt es nichts zu prüfen. Ohne diese Abfrage würde awk bei jedem
# Lauf eine Fehlermeldung an Cron schicken.
[ -f "$LOG_FILE" ] || exit 0

# Zustand des letzten Laufs: bis zu welcher Zeile geprüft wurde, und eine
# Prüfsumme genau dieser Zeile.
#
# Früher stand hier ein Zeitstempel und es galt "melde Fehler, deren Log-Zeit
# nach dem letzten Lauf liegt". Fiel ein Fehler auf dieselbe Sekunde wie der
# Prüflauf, war er weder davor noch danach und wurde nie gemeldet — bei einem
# Fehlermelder für Backups der denkbar schlechteste Ausgang. Die Position im
# Log kennt diesen Grenzfall nicht: jede Zeile wird genau einmal geprüft.
LASTLINE=0
LASTSIG=""
if [ -f "$STATEFILE" ]; then
    read -r LASTLINE LASTSIG < "$STATEFILE"
    case "$LASTLINE" in ''|*[!0-9]*) LASTLINE=0 ;; esac
fi

TOTAL=$(wc -l < "$LOG_FILE")

# Prüfsumme einer einzelnen Logzeile, leer wenn es die Zeile nicht gibt.
line_signature() {
    [ "$1" -gt 0 ] || return 0
    sed -n "${1}p" "$LOG_FILE" | md5sum | cut -d' ' -f1
}

# Ist es überhaupt noch dasselbe Log? Nach einer Rotation steht an der zuletzt
# geprüften Position etwas anderes. Die reine Zeilenzahl reicht dafür nicht:
# wird das Log geleert und wieder auf dieselbe Länge gefüllt, bliebe die
# Rotation unbemerkt und die Fehler darin würden übersprungen. Die Prüfsumme
# fängt das ab — ebenso den ersten Lauf nach dieser Änderung, weil in der alten
# Zustandsdatei ein Unix-Zeitstempel ohne Prüfsumme steht. Ein solcher Lauf
# meldet die Fehler des aktuellen Logs einmalig erneut: lieber eine Mail zu
# viel als eine zu wenig.
if [ "$LASTLINE" -gt 0 ]; then
    if [ "$TOTAL" -lt "$LASTLINE" ] || [ "$(line_signature "$LASTLINE")" != "$LASTSIG" ]; then
        LASTLINE=0
    fi
fi

# Backup-Level aus dem Log ziehen (letzte "started"-Zeile, z. B.
# "[ts] /usr/bin/rsnapshot beta: started"). Das Level ist das Feld direkt vor
# "started", unabhängig von weiteren Argumenten wie "-c /etc/rsnapshot.conf".
# Es trägt im Log einen Doppelpunkt ("beta:"), der für den Betreff weg muss.
LEVEL=$(tac "$LOG_FILE" | awk '$NF == "started" { print $(NF-1); exit }' | tr -d ':' | tr '[:lower:]' '[:upper:]')

# Falls nichts gefunden, Standardwert setzen
if [ -z "$LEVEL" ]; then
    LEVEL="UNKNOWN"
fi

# Nur den seit dem letzten Lauf hinzugekommenen Abschnitt durchsuchen. Die
# Obergrenze ist bewusst $TOTAL und nicht das Dateiende: schreibt rsnapshot
# währenddessen weiter, gehören die neuen Zeilen zum nächsten Lauf.
NEW_ERRORS=$(sed -n "$((LASTLINE + 1)),${TOTAL}p" "$LOG_FILE" | grep "ERROR")

# Wenn neue Fehler gefunden → Mail verschicken
if [ -n "$NEW_ERRORS" ]; then
    EMAIL_BODY="Fehler bei rsnapshot Backup auf $HOSTNAME am $TIMESTAMP.

Backup-Level: $LEVEL

Neue Fehlermeldungen seit letztem Lauf:
$NEW_ERRORS

Letzte 20 Zeilen aus dem Log:
$(tail -n 20 "$LOG_FILE")"

    echo "$EMAIL_BODY" | mail -s "rsnapshot Backup-Fehler ($LEVEL) auf $HOSTNAME" "${MAIL_RCPTS[@]}"
fi

# Stand merken: geprüfte Zeilen und Prüfsumme der letzten davon
echo "$TOTAL $(line_signature "$TOTAL")" > "$STATEFILE"
