#!/usr/bin/env bash
# =============================================================================
#  01-provision-subscribers.sh
#  Cree N abonnes dans free5GC via l'API REST de la WebConsole
#  (equivalent de "Subscribers > New Subscriber" dans l'interface web).
#  Les donnees sont ecrites par la WebConsole dans MongoDB (base "free5gc"),
#  puis lues par l'UDR/UDM lors de l'authentification 5G-AKA.
#
#  Usage : bash scripts/01-provision-subscribers.sh [N] [PREMIER_INDEX]
#          N=5, PREMIER_INDEX=1  ->  imsi-208930000000001 ... imsi-208930000000005
#
#  Remarque : l'API "multi-abonnes" (/api/subscriber/{id}/{plmn}/{N}) de la
#  WebConsole v4.3.0 n'incremente pas le MSISDN (erreur "duplicate gpsi") :
#  on cree donc chaque abonne par un appel separe avec son propre MSISDN.
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."

WEBUI="${WEBUI:-http://localhost:5000}"
N="${1:-5}"
START="${2:-1}"
PLMN="20893"

echo "==> Authentification sur la WebConsole ($WEBUI)"
TOKEN=""
for i in $(seq 1 30); do
  RESP=$(curl -s -X POST "$WEBUI/api/login" -H 'Content-Type: application/json' \
         -d '{"username":"admin","password":"free5gc"}' || true)
  TOKEN=$(echo "$RESP" | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p')
  [[ -n "$TOKEN" ]] && break
  echo "    WebConsole pas encore prete, nouvel essai ($i)..." ; sleep 2
done
[[ -z "$TOKEN" ]] && { echo "Echec de connexion a la WebConsole"; exit 1; }
echo "    jeton JWT obtenu (${TOKEN:0:20}...)"

echo "==> Creation de $N abonne(s) (PLMN $PLMN)"
for idx in $(seq "$START" $((START + N - 1))); do
  IMSI=$(printf "imsi-20893%010d" "$idx")
  MSISDN=$(printf "msisdn-09%08d" "$idx")
  # corps JSON passe sur l'entree standard (--data @-) : aucun fichier temporaire
  RESP=$(sed -e "s/imsi-208930000000001/$IMSI/" -e "s/msisdn-0900000001/$MSISDN/" \
           config/subscriber-template.json \
         | curl -s -w '\n%{http_code}' -X POST "$WEBUI/api/subscriber/$IMSI/$PLMN" \
             -H "Token: $TOKEN" -H 'Content-Type: application/json' --data @-)
  HTTP=$(echo "$RESP" | tail -1)
  case "$HTTP" in
    201) echo "    [+] $IMSI  ($MSISDN)  cree" ;;
    409) echo "    [=] $IMSI  deja present" ;;
    *)   echo "    [!] $IMSI  HTTP $HTTP $(echo "$RESP" | head -1)" ;;
  esac
done

echo "==> Nombre total d'abonnes dans la base : $(curl -s "$WEBUI/api/subscriber" -H "Token: $TOKEN" \
     | grep -o '"ueId":"[^"]*"' | sort -u | wc -l)"
