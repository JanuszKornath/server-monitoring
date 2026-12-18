#!/bin/bash

# Pfade setzen, da Crontab oft keine vollständige PATH-Variable hat
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# Sicherstellen, dass Sonderzeichen korrekt gehandhabt werden
export LC_ALL=C.UTF-8
export LANG=C.UTF-8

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
# /etc/server-monitoring/disk_usage.conf (siehe README). Vorrang, aufsteigend:
# Standardwert hier < common.conf < disk_usage.conf < Umgebungsvariable.
# WHITELIST und BLACKLIST sind Listen und lassen sich nur in der Config setzen.
remember_env MAIL_TO THRESHOLD LOGFILE MAX_RETRIES RETRY_INTERVAL

# Schwellenwert für die Festplattenbelegung in Prozent
THRESHOLD=90

# Empfänger der Warnung, mehrere durch Leerzeichen oder Komma getrennt.
# "root" nutzt die Weiterleitung aus /etc/aliases.
MAIL_TO="root"

# Log-Datei
LOGFILE="/var/log/disk_usage.log"

# Maximale Anzahl von Sendeversuchen
MAX_RETRIES=3
# Zeit zwischen den Sendeversuchen (in Sekunden)
RETRY_INTERVAL=60

# Optional: Whitelist & Blacklist
WHITELIST=("/" "/boot" "/var")       # wird immer überwacht, wenn vorhanden
BLACKLIST=("/snap" "/run" "/tmp" "/etc/pve" "/sys/firmware/efi/efivars")    # wird nie überwacht

load_config "$CONFIG_DIR/common.conf"
load_config "$CONFIG_DIR/disk_usage.conf"
apply_env

[ -n "$MAIL_TO" ] || MAIL_TO="root"
read -ra MAIL_RCPTS <<< "${MAIL_TO//,/ }"
require_number THRESHOLD 90
require_number MAX_RETRIES 3
require_number RETRY_INTERVAL 60

# Hostname des Servers
HOSTNAME=$(hostname -f)

# Alle relevanten Mountpoints automatisch ermitteln
# loop-Geräte erscheinen in df als /dev/loopN (z. B. Snap-squashfs, immer 100 %)
ALL_MOUNTS=($(df -hP | awk 'NR>1 && $1 !~ /^(tmpfs|udev|overlay|\/dev\/loop)/ {print $6}'))

# Mountpoints zusammenführen: ALL_MOUNTS + WHITELIST - BLACKLIST
DISKS=()
for MNT in "${ALL_MOUNTS[@]}" "${WHITELIST[@]}"; do
    # Whitelist-Pfade, die es auf diesem Host nicht gibt, überspringen
    [ -e "$MNT" ] || continue
    skip=false
    for BL in "${BLACKLIST[@]}"; do
        # Blacklist-Einträge gelten auch für alles darunter (/snap/core22/1234)
        if [[ "$MNT" == "$BL" || "$MNT" == "$BL"/* ]]; then
            skip=true
            break
        fi
    done
    if [ "$skip" = false ] && [[ ! " ${DISKS[*]} " =~ " ${MNT} " ]]; then
        DISKS+=("$MNT")
    fi
done

# Ermittelt die physischen Datenträger, auf denen ein Gerät liegt.
# LVM-/dm-Ebenen werden dabei aufgelöst: /dev/mapper/pbs-root -> /dev/sda.
# Liefert nichts, wenn lsblk fehlt oder das Gerät kein Blockgerät ist
# (z. B. bei ZFS, NFS oder FUSE-Mounts).
get_physical_disks() {
    local device="$1"
    command -v lsblk >/dev/null 2>&1 || return 0
    [ -b "$device" ] || return 0
    lsblk -nsro NAME,TYPE "$device" 2>/dev/null \
        | awk '$2 == "disk" { print "/dev/" $1 }' \
        | sort -u | paste -sd ", " -
}

# Bereits gemeldete Mountpoints, um Dubletten zu vermeiden
SEEN_MOUNTS=()

# --- Hauptschleife ---
for MOUNT in "${DISKS[@]}"; do
    # Informationen zum Mountpoint abrufen (eine Zeile, POSIX-Format mit Typ)
    DISK_INFO=$(df -hPT "$MOUNT" | tail -n 1)

    # Spalten: Filesystem Type Size Used Avail Use% Mounted-on
    DEVICE=$(echo "$DISK_INFO" | awk '{ print $1 }')
    FSTYPE=$(echo "$DISK_INFO" | awk '{ print $2 }')
    TOTAL_SPACE=$(echo "$DISK_INFO" | awk '{ print $3 }')
    USED_SPACE=$(echo "$DISK_INFO" | awk '{ print $4 }')
    FREE_SPACE=$(echo "$DISK_INFO" | awk '{ print $5 }')
    USAGE=$(echo "$DISK_INFO" | awk '{ print $6 }' | sed 's/%//g')
    # Mountpoints dürfen Leerzeichen enthalten, daher alle Restfelder anhängen
    MOUNT_POINT=$(echo "$DISK_INFO" | awk '{ for (i=7; i<=NF; i++) printf "%s%s", $i, (i<NF ? " " : "") }')

    # Sicherstellen, dass die Variablen nicht leer sind
    if [ -z "$USAGE" ] || [ -z "$MOUNT_POINT" ] || [ -z "$DEVICE" ] || [ -z "$USED_SPACE" ] || [ -z "$TOTAL_SPACE" ]; then
        echo "$(date): Fehler beim Abrufen der Informationen für $MOUNT. Überprüfen Sie den Eintrag." >> "$LOGFILE"
        continue
    fi

    # Whitelist-Einträge, die kein eigener Mountpoint sind (z. B. /var auf /),
    # lösen über df auf denselben Mountpoint auf - jeden nur einmal melden
    if [[ " ${SEEN_MOUNTS[*]} " == *" ${MOUNT_POINT} "* ]]; then
        continue
    fi
    SEEN_MOUNTS+=("$MOUNT_POINT")

    # Physische Datenträger hinter dem Gerät ermitteln
    PHYSICAL_DISKS=$(get_physical_disks "$DEVICE")

    # Prüfen, ob die Belegung über dem Schwellenwert liegt
    if [ "$USAGE" -gt "$THRESHOLD" ]; then
        # Nachricht erstellen
        SUBJECT="WARNUNG: $MOUNT_POINT ($DEVICE) auf $HOSTNAME zu $USAGE% belegt"
        BODY="WARNUNG vom Server '${HOSTNAME}':\n\n"
        BODY+="Der Mountpoint ${MOUNT_POINT} ist zu ${USAGE}% belegt.\n"
        BODY+="Schwellwert: ${THRESHOLD}%\n\n"
        BODY+="Details:\n"
        BODY+="Gerät:             ${DEVICE}\n"
        if [ -n "$PHYSICAL_DISKS" ] && [ "$PHYSICAL_DISKS" != "$DEVICE" ]; then
            BODY+="Datenträger:       ${PHYSICAL_DISKS}\n"
        fi
        BODY+="Dateisystem:       ${FSTYPE}\n"
        BODY+="Belegter Speicher: ${USED_SPACE}\n"
        BODY+="Freier Speicher:   ${FREE_SPACE}\n"
        BODY+="Gesamtspeicher:    ${TOTAL_SPACE}\n\n"
        BODY+="Bitte überprüfen Sie den Speicherplatz auf dem Server ${HOSTNAME}.\n"

        # Retry-Mechanismus für das Senden der E-Mail
        for ((i=1; i<=MAX_RETRIES; i++)); do
            # Postfix leitet lokale Empfänger wie root über /etc/aliases weiter
            (
            echo "To: $(IFS=,; echo "${MAIL_RCPTS[*]}")"
            echo "From: root@$HOSTNAME"
            echo "Subject: $SUBJECT"
            echo "Content-Type: text/plain; charset=UTF-8"
            echo
            echo -e "$BODY"
            ) | sendmail -t

            if [ $? -eq 0 ]; then
                echo "$(date): E-Mail erfolgreich gesendet. $MOUNT_POINT ($DEVICE) ist zu ${USAGE}% belegt." >> "$LOGFILE"
                break
            else
                echo "$(date): Fehler beim Senden der E-Mail. Versuch $i von $MAX_RETRIES." >> "$LOGFILE"
                if [ "$i" -lt "$MAX_RETRIES" ]; then
                    sleep "$RETRY_INTERVAL"
                fi
            fi
        done
    else
        echo "$(date): $MOUNT_POINT ($DEVICE) ist zu ${USAGE}% belegt - keine E-Mail gesendet." >> "$LOGFILE"
    fi
done
