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
    "sys": {
      "location": {
        "lat": $LATITUDE,
        "lon": $LONGITUDE,
        "tz": "$TIMEZONE"
      }
    }
  }
}
EOF
)
    
    # API Call ausführen
    # Ohne Authentifizierung:
    RESPONSE=$(curl -s -w "\n%{http_code}" -X POST \
        "http://${DEVICE}/rpc/Sys.SetConfig" \
        -H "Content-Type: application/json" \
        -d "$PAYLOAD" \
        --connect-timeout 5 \
        --max-time 10)
    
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
        for DEVICE in "${DEVICES_ARRAY[@]}"; do
            echo -n "Neustart $DEVICE ... "
            curl -s -X POST "http://${DEVICE}/rpc/Shelly.Reboot" \
                -H "Content-Type: application/json" \
                -d '{}' > /dev/null
            echo "OK"
        done
    fi
fi