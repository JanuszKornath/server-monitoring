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

# ==============================================================================
# Benachrichtigung: Mail und optional ntfy
# ------------------------------------------------------------------------------
# NOTIFY wählt die Kanäle: "mail" (Standard), "ntfy" oder "mail ntfy".
# ntfy ist optional: Fehlen NTFY_URL oder NTFY_TOPIC, fehlt curl oder ist der
# Server nicht erreichbar, gibt es nur eine Warnung und das Skript läuft
# weiter. Ist ntfy der einzige Kanal und schlägt der Versand fehl, geht die
# Meldung ersatzweise per Mail raus, damit sie nicht verloren geht.
# ==============================================================================

# Standardwerte der Benachrichtigung. Aufruf vor load_config, zusammen mit
# den Standardwerten des Skripts.
notify_defaults() {
    remember_env NOTIFY NTFY_URL NTFY_TOPIC NTFY_TOKEN NTFY_MIN_PRIORITY MAIL_MIN_PRIORITY \
        NTFY_INFO_TOPIC NTFY_INFO_MAX_PRIORITY
    NOTIFY="mail"
    NTFY_URL=""             # z. B. https://ntfy.example.de
    NTFY_TOPIC=""
    NTFY_TOKEN=""           # Access-Token, falls der Server eins verlangt
    NTFY_MIN_PRIORITY=1     # Nachrichten darunter nicht an ntfy schicken
    MAIL_MIN_PRIORITY=1     # Nachrichten darunter nicht mailen (außer als Ersatz für ntfy)
    NTFY_INFO_TOPIC=""      # optional: eigenes Topic für unkritische Meldungen
    NTFY_INFO_MAX_PRIORITY=3  # bis zu dieser Priorität geht es ins NTFY_INFO_TOPIC
}

# Prüft NOTIFY und die ntfy-Einstellungen. Aufruf nach apply_env.
setup_notify() {
    local channel channels=""
    for channel in ${NOTIFY//,/ }; do
        case "$channel" in
            mail) channels="$channels mail" ;;
            ntfy)
                if [ -z "$NTFY_URL" ] || [ -z "$NTFY_TOPIC" ]; then
                    config_warn "NOTIFY enthält ntfy, aber NTFY_URL oder NTFY_TOPIC fehlt - ntfy wird übersprungen."
                elif ! command -v curl >/dev/null 2>&1; then
                    config_warn "NOTIFY enthält ntfy, aber curl ist nicht installiert - ntfy wird übersprungen."
                else
                    channels="$channels ntfy"
                fi
                ;;
            *) config_warn "Unbekannter Kanal '$channel' in NOTIFY (erlaubt: mail, ntfy) - wird ignoriert." ;;
        esac
    done
    # Ohne nutzbaren Kanal bleibt es bei Mail, damit keine Meldung verloren geht
    [ -n "$channels" ] || channels=" mail"
    NOTIFY="${channels# }"
    if ! [[ "$NTFY_MIN_PRIORITY" =~ ^[1-5]$ ]]; then
        config_warn "Ungültiger Wert NTFY_MIN_PRIORITY='$NTFY_MIN_PRIORITY' (erwartet: 1-5) - verwende 1."
        NTFY_MIN_PRIORITY=1
    fi
    if ! [[ "$MAIL_MIN_PRIORITY" =~ ^[1-5]$ ]]; then
        config_warn "Ungültiger Wert MAIL_MIN_PRIORITY='$MAIL_MIN_PRIORITY' (erwartet: 1-5) - verwende 1."
        MAIL_MIN_PRIORITY=1
    fi
    if ! [[ "$NTFY_INFO_MAX_PRIORITY" =~ ^[1-5]$ ]]; then
        config_warn "Ungültiger Wert NTFY_INFO_MAX_PRIORITY='$NTFY_INFO_MAX_PRIORITY' (erwartet: 1-5) - verwende 3."
        NTFY_INFO_MAX_PRIORITY=3
    fi
    NTFY_FAILED=0
}

channel_enabled() {
    [[ " $NOTIFY " == *" $1 "* ]]
}

# Maskiert einen Text für einen JSON-String. Steuerzeichen außer Zeilenumbruch
# und Tab werden entfernt.
json_escape() {
    local s
    s=$(printf '%s' "$1" | tr -d '\000-\010\013\014\016-\037')
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\r'/}
    s=${s//$'\t'/\\t}
    printf '%s' "$s"
}

# Schickt eine Nachricht an ntfy, falls der Kanal aktiv ist.
#   notify_ntfy <priorität 1-5> <titel> <text> [tags, kommagetrennt]
# Priorität: 1 min, 2 low, 3 default, 4 high, 5 urgent. Nachrichten unter
# NTFY_MIN_PRIORITY werden bewusst nicht verschickt. Ist NTFY_INFO_TOPIC gesetzt,
# gehen Nachrichten bis NTFY_INFO_MAX_PRIORITY dorthin statt nach NTFY_TOPIC.
# Ein Fehlschlag setzt NTFY_FAILED=1 und bricht das Skript nicht ab.
notify_ntfy() {
    local priority="$1" title="$2" message="$3" tags="${4:-}" tag tag_json="" json
    local topic="$NTFY_TOPIC"
    NTFY_FAILED=0
    channel_enabled ntfy || return 0
    [ "$priority" -ge "$NTFY_MIN_PRIORITY" ] || return 0
    if [ -n "$NTFY_INFO_TOPIC" ] && [ "$priority" -le "$NTFY_INFO_MAX_PRIORITY" ]; then
        topic="$NTFY_INFO_TOPIC"
    fi

    # ntfy nimmt standardmäßig bis 4096 Byte als Text an, längere Nachrichten
    # würden zum Dateianhang. Gekürzt wird an einer Zeilengrenze.
    if [ "$(printf '%s' "$message" | wc -c)" -gt 3800 ]; then
        message="$(printf '%s' "$message" | head -c 3800 | sed '$d')
… (gekürzt, Details in der Mail bzw. im Log)"
    fi

    for tag in ${tags//,/ }; do
        tag_json="$tag_json,\"$(json_escape "$tag")\""
    done
    json="{\"topic\":\"$(json_escape "$topic")\",\"title\":\"$(json_escape "$title")\",\"message\":\"$(json_escape "$message")\",\"priority\":$priority,\"tags\":[${tag_json#,}]}"

    # Das Token geht über eine Header-Datei statt über die Kommandozeile an
    # curl, damit es nicht in der Prozessliste auftaucht. Ohne Token ist sie leer.
    if ! curl -fsS --max-time 10 -o /dev/null \
            -H "Content-Type: application/json" \
            -H @<([ -n "$NTFY_TOKEN" ] && printf 'Authorization: Bearer %s\n' "$NTFY_TOKEN") \
            --data-binary "$json" "${NTFY_URL%/}" 2>/dev/null; then
        config_warn "ntfy-Versand an ${NTFY_URL%/} (Topic $topic) fehlgeschlagen."
        NTFY_FAILED=1
    fi
}

# Soll (auch) gemailt werden?
#   mail_wanted <priorität 1-5>
# Ja, wenn mail in NOTIFY steht und die Priorität MAIL_MIN_PRIORITY erreicht.
# Außerdem immer dann, wenn der ntfy-Versand gerade fehlgeschlagen ist - auch
# unterhalb von MAIL_MIN_PRIORITY, damit bei einem ntfy-Ausfall nichts verloren
# geht. Eine per NTFY_MIN_PRIORITY bewusst ausgefilterte Nachricht gilt nicht
# als Fehlschlag und löst keinen Ersatzversand aus.
mail_wanted() {
    local priority="${1:-5}"
    if channel_enabled mail && [ "$priority" -ge "$MAIL_MIN_PRIORITY" ]; then
        return 0
    fi
    if [ "$NTFY_FAILED" = "1" ]; then
        config_warn "ntfy nicht erreichbar - Meldung wird ersatzweise per Mail verschickt."
        return 0
    fi
    return 1
}

# === Konfiguration ===
# Serverspezifische Werte gehören nicht in dieses Skript, sondern nach
# /etc/server-monitoring/rsnapshot-error-mail.conf (siehe README). Vorrang,
# aufsteigend: Standardwert hier < common.conf < rsnapshot-error-mail.conf <
# Umgebungsvariable.
remember_env MAIL_TO LOG_FILE STATEFILE
notify_defaults

# Log von rsnapshot (Einstellung "logfile" in /etc/rsnapshot.conf)
LOG_FILE="/var/log/rsnapshot.log"
STATEFILE="/var/tmp/rsnapshot_check.state"
# Empfänger, mehrere durch Leerzeichen oder Komma getrennt.
# "root" nutzt die Weiterleitung aus /etc/aliases.
MAIL_TO="root"

load_config "$CONFIG_DIR/common.conf"
load_config "$CONFIG_DIR/rsnapshot-error-mail.conf"
apply_env
setup_notify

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

# Wenn neue Fehler gefunden → Meldung verschicken
if [ -n "$NEW_ERRORS" ]; then
    EMAIL_BODY="Fehler bei rsnapshot Backup auf $HOSTNAME am $TIMESTAMP.

Backup-Level: $LEVEL

Neue Fehlermeldungen seit letztem Lauf:
$NEW_ERRORS

Letzte 20 Zeilen aus dem Log:
$(tail -n 20 "$LOG_FILE")"

    SUBJECT="rsnapshot Backup-Fehler ($LEVEL) auf $HOSTNAME"

    # Backup-Fehler gelten als kritisch: höchste Priorität, damit sie auch bei
    # MAIL_MIN_PRIORITY=5 noch per Mail kommen
    notify_ntfy 5 "$SUBJECT" "Backup-Level: $LEVEL
$(printf '%s\n' "$NEW_ERRORS" | wc -l) neue Fehlermeldung(en):
$NEW_ERRORS" "rotating_light,floppy_disk"

    if mail_wanted 5; then
        echo "$EMAIL_BODY" | mail -s "$SUBJECT" "${MAIL_RCPTS[@]}"
    fi
fi

# Stand merken: geprüfte Zeilen und Prüfsumme der letzten davon
echo "$TOTAL $(line_signature "$TOTAL")" > "$STATEFILE"
