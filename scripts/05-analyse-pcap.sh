#!/usr/bin/env bash
# =============================================================================
#  05-analyse-pcap.sh
#  Analyse automatique d'une capture avec tshark (Wireshark en ligne de commande)
#  et production de rapports texte dans captures/analyse/ :
#    - hierarchie des protocoles
#    - diagramme d'echanges (NGAP / NAS / PFCP / SBI) avec noms des NFs
#    - liste des appels SBI HTTP/2 (methode, chemin, code)
#    - tunnels GTP-U (TEID) et volume du plan usager
#  Usage : bash scripts/05-analyse-pcap.sh [captures/scenario-5g-complet.pcap]
# =============================================================================
set -uo pipefail
cd "$(dirname "$0")/.."
PCAP="${1:-captures/scenario-5g-complet.pcap}"
OUT=captures/analyse
mkdir -p "$OUT"
TSHARK="${TSHARK:-tshark}"
command -v "$TSHARK" >/dev/null || TSHARK="/c/Program Files/Wireshark/tshark.exe"
OPTS=(-r "$PCAP" -d tcp.port==8000,http2 -o nas-5gs.null_decipher:TRUE)

# Remplace les IP par le nom des conteneurs pour la lisibilite
names() {
  sed -e 's/10\.100\.200\.100\b/gNB/g' -e 's/10\.100\.200\.101\b/UE/g' -e 's/10\.100\.200\.200\b/DN/g' \
      -e 's/10\.100\.200\.10\b/NRF/g' -e 's/10\.100\.200\.11\b/AMF/g' -e 's/10\.100\.200\.12\b/SMF/g' \
      -e 's/10\.100\.200\.13\b/UPF/g' -e 's/10\.100\.200\.14\b/AUSF/g' -e 's/10\.100\.200\.15\b/UDM/g' \
      -e 's/10\.100\.200\.16\b/UDR/g' -e 's/10\.100\.200\.17\b/PCF/g' -e 's/10\.100\.200\.18\b/NSSF/g' \
      -e 's/10\.100\.200\.19\b/CHF/g' -e 's/10\.100\.200\.20\b/NEF/g' -e 's/10\.100\.200\.53\b/EXPORTER/g'
}

echo "==> Hierarchie des protocoles"
"$TSHARK" "${OPTS[@]}" -q -z io,phs | tee "$OUT/1-hierarchie-protocoles.txt"

echo "==> Flux de signalisation NGAP / NAS-5GS / PFCP"
"$TSHARK" "${OPTS[@]}" -Y 'ngap || pfcp' -T fields -E separator='|' \
  -e frame.number -e frame.time_relative -e ip.src -e ip.dst -e _ws.col.Protocol -e _ws.col.Info \
  | names | awk -F'|' '{printf "%5s  %8.3f  %-5s -> %-5s  %-14s %s\n",$1,$2,$3,$4,$5,$6}' \
  | tee "$OUT/2-flux-ngap-nas-pfcp.txt"

echo "==> Appels SBI (HTTP/2) : requetes"
"$TSHARK" "${OPTS[@]}" -Y 'http2.headers.method' -T fields -E separator='|' \
  -e frame.number -e frame.time_relative -e ip.src -e ip.dst -e http2.headers.method -e http2.headers.path \
  | names | awk -F'|' '{split($6,p,","); printf "%5s  %8.3f  %-5s -> %-5s  %-6s %s\n",$1,$2,$3,$4,$5,p[1]}' \
  | tee "$OUT/3-sbi-requetes.txt"

echo "==> Appels SBI : repartition par service"
grep -oE '/n[a-z]+-[a-z]+/' "$OUT/3-sbi-requetes.txt" | sort | uniq -c | sort -rn | tee "$OUT/4-sbi-services.txt"

echo "==> Plan usager GTP-U : tunnels (TEID) et volume"
"$TSHARK" "${OPTS[@]}" -Y 'gtp' -T fields -e ip.src -e ip.dst -e gtp.teid -e frame.len \
  | names | awk '{k=$1" -> "$2"  TEID="$3; n[k]++; b[k]+=$4} END {for (k in n) printf "%-40s %6d paquets %10d octets\n", k, n[k], b[k]}' \
  | sort | tee "$OUT/5-gtpu-tunnels.txt"

echo "==> Conversations IP"
"$TSHARK" "${OPTS[@]}" -q -z conv,ip | names | tee "$OUT/6-conversations-ip.txt"
echo "Resultats dans $OUT/"
