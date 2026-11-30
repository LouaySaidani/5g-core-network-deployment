#!/usr/bin/env bash
# =============================================================================
#  02-test-connectivity.sh
#  Verifie l'enregistrement des UEs, les sessions PDU et la connectivite
#  de bout en bout  UE -> gNB -> (GTP-U/N3) -> UPF -> (N6) -> Data Network
#
#  Usage : bash scripts/02-test-connectivity.sh
# =============================================================================
set -uo pipefail
export MSYS_NO_PATHCONV=1        # Git Bash sous Windows : ne pas reecrire les chemins

hr() { printf '\n\033[1;34m===== %s =====\033[0m\n' "$*"; }

hr "1. Etat du gNB (nr-cli)"
GNB=$(docker exec gnb ./nr-cli --dump | head -1)
echo "gNB : $GNB"
docker exec gnb ./nr-cli "$GNB" -e status
echo "AMF connecte(s)      : $(docker exec gnb ./nr-cli "$GNB" -e amf-list | tr -d '\n')"
echo "UEs vus par le gNB   : $(docker exec gnb ./nr-cli "$GNB" -e ue-count)"

hr "2. UEs simules et sessions PDU"
for UE in $(docker exec ue ./nr-cli --dump); do
  echo "--- $UE"
  docker exec ue ./nr-cli "$UE" -e status | grep -E 'cm-state|rm-state|mm-state|current-plmn'
  docker exec ue ./nr-cli "$UE" -e ps-list | grep -E 'state|apn|sst|sd:|address|ambr'
done

hr "3. Interfaces TUN creees par UERANSIM (une par session PDU)"
docker exec ue ip -br addr | grep uesimtun

hr "4. Ping vers le Data Network et Internet depuis chaque UE"
for IF in $(docker exec ue sh -c "ls /sys/class/net | grep uesimtun"); do
  echo "--- $IF ($(docker exec ue ip -4 -br addr show "$IF" | awk '{print $3}'))"
  docker exec ue ping -c 3 -W 2 -I "$IF" 10.100.200.200 | tail -2   # serveur DN (iperf/http)
  docker exec ue ping -c 3 -W 2 -I "$IF" 8.8.8.8        | tail -2   # Internet via NAT de l'UPF
done

hr "5. HTTP a travers le tunnel GTP-U (curl lie a uesimtun0)"
docker run --rm --net container:ue nicolaka/netshoot:v0.14 \
  curl -s --interface uesimtun0 http://10.100.200.200/
docker run --rm --net container:ue nicolaka/netshoot:v0.14 \
  curl -s -o /dev/null -w 'google.com -> HTTP %{http_code} en %{time_total}s\n' --interface uesimtun0 http://www.google.com/

hr "6. Debit plan usager (iperf3 UE -> dn-server, 10 s)"
UEIP=$(docker exec ue ip -4 -br addr show uesimtun0 | awk '{print $3}' | cut -d/ -f1)
docker run --rm --net container:ue nicolaka/netshoot:v0.14 \
  iperf3 -c 10.100.200.200 -B "$UEIP" -t 10 -f m | tail -4
