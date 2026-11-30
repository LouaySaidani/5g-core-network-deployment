#!/usr/bin/env bash
# =============================================================================
#  04-load-test.sh
#  Genere de la charge pour observer le reseau dans Grafana :
#    - plan de controle : vagues d'enregistrements / desenregistrements de UEs
#    - plan usager      : flux iperf3 paralleles UE -> dn-server a travers l'UPF
#
#  Usage : bash scripts/04-load-test.sh [nb_ues_supplementaires] [vagues]
#          (defaut : 10 UEs, 3 vagues)
# =============================================================================
set -uo pipefail
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")/.."
N="${1:-10}"
WAVES="${2:-3}"
CFG="$(pwd -W 2>/dev/null || pwd)/config/ueransim/uecfg.yaml"
FIRST="imsi-208930000000011"

echo "==> Provisioning de $N abonnes supplementaires a partir de $FIRST"
bash scripts/01-provision-subscribers.sh "$N" 11 | grep -E "Nombre|\[!\]"

for w in $(seq 1 "$WAVES"); do
  echo "==> Vague $w/$WAVES : enregistrement de $N UEs (conteneur ue-load)"
  docker rm -f ue-load >/dev/null 2>&1
  docker run -d --name ue-load --network free5gc-privnet --ip 10.100.200.102 \
    --label com.docker.compose.project=core5g \
    --cap-add NET_ADMIN --device /dev/net/tun \
    -v "$CFG:/ueransim/config/uecfg.yaml:ro" free5gc/ueransim:v4.3.0 \
    ./nr-ue -c ./config/uecfg.yaml -i "$FIRST" -n "$N" -t 1500 >/dev/null
  sleep $((N * 2 + 8))   # attachements echelonnes (-t 1500 ms par UE) : voir docker-compose.yaml
  echo "    sessions PDU actives dans ue-load : $(docker exec ue-load sh -c 'ls /sys/class/net | grep -c uesimtun')"

  echo "    trafic : 4 flux iperf3 paralleles de 20 s (ports 5201-5204)"
  for i in 0 1 2 3; do
    IP=$(docker exec ue-load ip -4 -br addr show "uesimtun$i" 2>/dev/null | awk '{print $3}' | cut -d/ -f1)
    [[ -z "$IP" ]] && continue
    docker run --rm -d --net container:ue-load nicolaka/netshoot:v0.14 \
      iperf3 -c 10.100.200.200 -p $((5201 + i)) -B "$IP" -t 20 -b 40M >/dev/null
  done
  docker exec ue-load sh -c 'for t in $(ls /sys/class/net | grep uesimtun); do ping -c 20 -i 0.5 -I $t 10.100.200.200 >/dev/null & done; wait'
  sleep 5

  echo "    desenregistrement de tous les UEs de la vague"
  for UE in $(docker exec ue-load ./nr-cli --dump); do
    docker exec ue-load ./nr-cli "$UE" -e "deregister switch-off" >/dev/null 2>&1
  done
  sleep 10
done
docker rm -f ue-load >/dev/null 2>&1
echo "==> Termine. Ouvrir Grafana : http://localhost:3001"
