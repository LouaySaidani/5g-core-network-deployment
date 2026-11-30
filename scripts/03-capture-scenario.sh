#!/usr/bin/env bash
# =============================================================================
#  03-capture-scenario.sh
#  Capture Wireshark (pcap) d'un scenario complet sur le bridge br-free5gc :
#    1. enregistrement des UEs (NGAP + NAS-5GS, 5G-AKA, Security Mode)
#    2. etablissement des sessions PDU (NAS, SBI HTTP/2, PFCP N4)
#    3. trafic utilisateur (GTP-U N3 : ICMP + HTTP + iperf3)
#    4. desenregistrement d'un UE
#  Le fichier est ecrit dans captures/ et s'ouvre directement dans Wireshark.
#
#  Usage : bash scripts/03-capture-scenario.sh [nom_fichier]
# =============================================================================
set -uo pipefail
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")/.."
OUT="${1:-scenario-5g-complet}"
CAPDIR="$(pwd -W 2>/dev/null || pwd)/captures"

echo "==> Arret des UEs (pour capturer l'enregistrement depuis le debut)"
docker compose --profile ran-ue stop ue >/dev/null 2>&1; docker compose --profile ran-ue rm -f ue >/dev/null 2>&1

echo "==> Demarrage de tcpdump sur br-free5gc (namespace reseau de la VM Docker)"
docker rm -f pcap >/dev/null 2>&1
docker run -d --name pcap --net host -v "$CAPDIR:/cap" nicolaka/netshoot:v0.14 \
  tcpdump -i br-free5gc -s 0 -U -w "/cap/$OUT.pcap" \
  'sctp or port 8000 or port 8805 or port 2152 or host 10.100.200.200' >/dev/null
sleep 3

echo "==> 1-2. Demarrage des UEs : enregistrement + session PDU"
docker compose --profile ran-ue up -d ue
sleep 12
docker exec ue ip -br addr | grep uesimtun

echo "==> 3. Trafic utilisateur"
docker exec ue ping -c 5 -I uesimtun0 10.100.200.200 | tail -1
docker exec ue ping -c 3 -I uesimtun1 8.8.8.8 | tail -1
docker run --rm --net container:ue nicolaka/netshoot:v0.14 curl -s --interface uesimtun0 http://10.100.200.200/
UEIP=$(docker exec ue ip -4 -br addr show uesimtun0 | awk '{print $3}' | cut -d/ -f1)
docker run --rm --net container:ue nicolaka/netshoot:v0.14 iperf3 -c 10.100.200.200 -B "$UEIP" -t 3 | tail -3

echo "==> 4. Desenregistrement du 3e UE (Deregistration Request, switch-off)"
UE3=$(docker exec ue ./nr-cli --dump | sed -n 3p)
docker exec ue ./nr-cli "$UE3" -e "deregister switch-off"
sleep 4

docker stop pcap >/dev/null && docker rm pcap >/dev/null
echo "==> Capture enregistree : captures/$OUT.pcap"
ls -lh "captures/$OUT.pcap"
cat <<'EOF'

Dans Wireshark :
  - Decode As... : TCP port 8000 -> HTTP2   (interfaces SBI en HTTP/2 clair "h2c")
  - Preferences > Protocols > NAS-5GS : cocher "Try to detect and decode 5G-EA0 ciphered messages"
  - Filtres utiles : ngap | nas-5gs | pfcp | http2 | gtp | icmp
  - Telephony > ... / Statistics > Flow Graph pour le diagramme de sequence
EOF
