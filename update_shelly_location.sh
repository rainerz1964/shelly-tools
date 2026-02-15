#!/bin/bash

# Load configuration from .env file
ENV_FILE="$(dirname "$0")/.env"

if [ ! -f "$ENV_FILE" ]; then
    echo "ERROR: .env file not found at $ENV_FILE"
    echo "Please create a .env file based on .env.example"
    exit 1
fi

# Source the .env file
set -a
source "$ENV_FILE"
set +a

# Defaults for optional behaviour
LAT_LON_TOLERANCE=${LAT_LON_TOLERANCE:-0.0005}
GETCFG_MAX_TRIES=${GETCFG_MAX_TRIES:-30}
GETCFG_INTERVAL=${GETCFG_INTERVAL:-2}
LOG_DIR="$(dirname "$0")/logs"
mkdir -p "$LOG_DIR"

# Validate required variables
if [ -z "$LATITUDE" ] || [ -z "$LONGITUDE" ] || [ -z "$TIMEZONE" ] || [ -z "$DEVICES" ]; then
    echo "ERROR: Missing required variables in .env file"
    echo "Please check LATITUDE, LONGITUDE, TIMEZONE, and DEVICES"
    exit 1
fi

# Convert comma-separated DEVICES string to array
IFS=',' read -ra DEVICES_ARRAY <<< "$DEVICES"

# Farben für Ausgabe
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

echo "======================================"
echo "Shelly Gen3 Geo-Location Update"
echo "======================================"
echo "Latitude: $LATITUDE"
echo "Longitude: $LONGITUDE"
echo "Timezone: $TIMEZONE"
echo "Anzahl Geräte: ${#DEVICES_ARRAY[@]}"
echo "======================================"
echo ""

# Zähler für Statistik
SUCCESS=0
FAILED=0

# Durch alle Geräte iterieren
for DEVICE in "${DEVICES_ARRAY[@]}"; do
    echo -n "Verarbeite $DEVICE ... "
    
    # JSON Payload erstellen
    PAYLOAD=$(cat <<EOF
{
  "config": {
    "location": {
      "lat": $LATITUDE,
      "lon": $LONGITUDE,
      "tz": "$TIMEZONE"
    }
  }
}
EOF
)
    
    # API Call ausführen und in Log schreiben
    TIMESTAMP=$(date +%Y%m%d_%H%M%S)
    LOGFILE="$LOG_DIR/${TIMESTAMP}_${DEVICE}_setconfig.log"
    echo "REQUEST to ${DEVICE} at ${TIMESTAMP}" > "$LOGFILE"
    echo "$PAYLOAD" >> "$LOGFILE"
    # Ohne Authentifizierung:
    RESPONSE=$(curl -s -w "\n%{http_code}" -X POST \
        "http://${DEVICE}/rpc/Sys.SetConfig" \
        -H "Content-Type: application/json" \
        -d "$PAYLOAD" \
        --connect-timeout 5 \
        --max-time 10) || RESPONSE="\n000"
    
    # Mit Authentifizierung (auskommentiert):
    # RESPONSE=$(curl -s -w "\n%{http_code}" -X POST \
    #     "http://${DEVICE}/rpc/Shelly.SetConfig" \
    #     -u "${USERNAME}:${PASSWORD}" \
    #     -H "Content-Type: application/json" \
    #     -d "$PAYLOAD" \
    #     --connect-timeout 5 \
    #     --max-time 10)
    
    # HTTP Status Code extrahieren (letzte Zeile)
    HTTP_CODE=$(echo "$RESPONSE" | tail -n1)
    BODY=$(echo "$RESPONSE" | sed '$d')
    echo "HTTP_CODE: $HTTP_CODE" >> "$LOGFILE"
    echo "BODY:" >> "$LOGFILE"
    echo "$BODY" >> "$LOGFILE"
    
    # Ergebnis prüfen
    if [ "$HTTP_CODE" -eq 200 ]; then
        # Prüfen ob restart_required in der Response steht
        if echo "$BODY" | grep -q "restart_required"; then
            echo -e "${YELLOW}OK (Neustart erforderlich)${NC}"
        else
            echo -e "${GREEN}OK${NC}"
        fi
        ((SUCCESS++))
    else
        echo -e "${RED}FEHLER (HTTP $HTTP_CODE)${NC}"
        echo "  Response: $BODY"
        echo "  See log: $LOGFILE"
        ((FAILED++))
    fi
    
    # Kleine Pause zwischen Requests
    sleep 0.5
done

# Zusammenfassung
echo ""
echo "======================================"
echo "Zusammenfassung:"
echo -e "${GREEN}Erfolgreich: $SUCCESS${NC}"
echo -e "${RED}Fehlgeschlagen: $FAILED${NC}"
echo "======================================"

# Optional: Geräte neu starten, wenn erforderlich
if [ $SUCCESS -gt 0 ]; then
    echo ""
    read -p "Möchtest du alle Geräte neu starten? (j/n) " -n 1 -r
    echo
    if [[ $REPLY =~ ^[Jj]$ ]]; then
        echo "Starte Geräte neu..."
        # Helper: wait until device responds to Sys.GetConfig
        wait_for_device() {
            local dev="$1"
            local tries=0
            while [ $tries -lt $GETCFG_MAX_TRIES ]; do
                HTTP=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 3 --max-time 5 "http://${dev}/rpc/Sys.GetConfig" || true)
                if [ "$HTTP" = "200" ]; then
                    return 0
                fi
                tries=$((tries+1))
                sleep $GETCFG_INTERVAL
            done
            return 1
        }

        # Helper: fetch location values from Sys.GetConfig response
        get_device_location() {
            local dev="$1"
            local resp
            resp=$(curl -s --connect-timeout 5 --max-time 8 "http://${dev}/rpc/Sys.GetConfig" 2>/dev/null) || resp=""
            # extract lat/lon/tz more robustly
            dev_lat=$(echo "$resp" | sed -n 's/.*"lat"[[:space:]]*:[[:space:]]*\([-0-9.]*\).*/\1/p' | head -n1)
            dev_lon=$(echo "$resp" | sed -n 's/.*"lon"[[:space:]]*:[[:space:]]*\([-0-9.]*\).*/\1/p' | head -n1)
            dev_tz=$(echo "$resp" | sed -n 's/.*"tz"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)
            echo "$dev_lat|$dev_lon|$dev_tz|$resp"
        }

        for DEVICE in "${DEVICES_ARRAY[@]}"; do
            echo -n "Neustart $DEVICE ... "
            curl -s -X POST "http://${DEVICE}/rpc/Shelly.Reboot" \
                -H "Content-Type: application/json" \
                -d '{}' > /dev/null || true
            echo "OK"

            # Wait for device to come back online
            echo -n "Warte auf $DEVICE ... "
            if wait_for_device "$DEVICE"; then
                echo "erreichbar"
                # Query new location and verify
                loc=$(get_device_location "$DEVICE")
                device_lat=$(echo "$loc" | cut -d'|' -f1)
                device_lon=$(echo "$loc" | cut -d'|' -f2)
                device_tz=$(echo "$loc" | cut -d'|' -f3)
                raw_resp=$(echo "$loc" | cut -d'|' -f4-)
                # write Sys.GetConfig response to log
                echo "Sys.GetConfig response after reboot:" >> "$LOGFILE"
                echo "$raw_resp" >> "$LOGFILE"

                # Numeric comparison with small tolerance for lat/lon
                lat_ok=$(awk -v a="$device_lat" -v b="$LATITUDE" -v tol="$LAT_LON_TOLERANCE" 'BEGIN{ if(a==""||b=="") {print "no"; exit} diff=a-b; if(diff<0) diff=-diff; print (diff<tol?"yes":"no") }')
                lon_ok=$(awk -v a="$device_lon" -v b="$LONGITUDE" -v tol="$LAT_LON_TOLERANCE" 'BEGIN{ if(a==""||b=="") {print "no"; exit} diff=a-b; if(diff<0) diff=-diff; print (diff<tol?"yes":"no") }')
                if [ "$device_tz" = "$TIMEZONE" ]; then
                    tz_ok="yes"
                else
                    tz_ok="no"
                fi

                if [ "$lat_ok" = "yes" ] && [ "$lon_ok" = "yes" ] && [ "$tz_ok" = "yes" ]; then
                    echo -e "\e[0;32mVerifikation erfolgreich: Standort stimmt mit Anforderung überein\e[0m"
                else
                    echo -e "\e[0;31mVerifikation fehlgeschlagen: Abweichung entdeckt\e[0m"
                    echo "  Erwartet: lat=$LATITUDE lon=$LONGITUDE tz=$TIMEZONE"
                    echo "  Gerät meldet: lat=${device_lat:-N/A} lon=${device_lon:-N/A} tz=${device_tz:-N/A}"
                    echo "  See log: $LOGFILE"

                    # Versuch: alternativer API-Endpunkt Shelly.SetConfig (nicht automatisch rebooten)
                    echo "Versuche alternativen SetConfig-Endpunkt (Shelly.SetConfig) auf $DEVICE..." 
                    ALT_LOGFILE="$LOG_DIR/${TIMESTAMP}_${DEVICE}_alt_setconfig.log"
                    echo "ALT REQUEST to ${DEVICE} at ${TIMESTAMP}" > "$ALT_LOGFILE"
                    echo "$PAYLOAD" >> "$ALT_LOGFILE"
                    if [ -n "$USERNAME" ] && [ -n "$PASSWORD" ]; then
                        ALT_RESPONSE=$(curl -s -w "\n%{http_code}" -X POST "http://${DEVICE}/rpc/Shelly.SetConfig" -u "${USERNAME}:${PASSWORD}" -H "Content-Type: application/json" -d "$PAYLOAD" --connect-timeout 5 --max-time 10) || ALT_RESPONSE="\n000"
                    else
                        ALT_RESPONSE=$(curl -s -w "\n%{http_code}" -X POST "http://${DEVICE}/rpc/Shelly.SetConfig" -H "Content-Type: application/json" -d "$PAYLOAD" --connect-timeout 5 --max-time 10) || ALT_RESPONSE="\n000"
                    fi
                    ALT_HTTP=$(echo "$ALT_RESPONSE" | tail -n1)
                    ALT_BODY=$(echo "$ALT_RESPONSE" | sed '$d')
                    echo "HTTP_CODE: $ALT_HTTP" >> "$ALT_LOGFILE"
                    echo "BODY:" >> "$ALT_LOGFILE"
                    echo "$ALT_BODY" >> "$ALT_LOGFILE"
                    echo "Alt endpoint response saved to $ALT_LOGFILE"
                fi
            else
                echo -e "\e[0;31mnicht erreichbar nach Wartezeit\e[0m"
            fi
        done
    fi
fi