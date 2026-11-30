#!/usr/bin/env bash
# =============================================================================
#  k8s/deploy.sh - Deploie free5GC + UERANSIM sur un cluster Kubernetes "kind"
#  Prerequis : kind, kubectl, Docker, module gtp5g charge (scripts/00-...)
#  Usage     : bash k8s/deploy.sh          (deploiement)
#              bash k8s/deploy.sh delete   (suppression du cluster)
# =============================================================================
set -euo pipefail
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")/.."
CLUSTER=core5g
NS=free5gc
V=v4.3.0

# kubeconfig dedie : le contexte kubectl par defaut de l'utilisateur n'est pas modifie.
# Pour utiliser kubectl ensuite :  export KUBECONFIG="$PWD/k8s/kubeconfig-core5g"
export KUBECONFIG="$(pwd -W 2>/dev/null || pwd)/k8s/kubeconfig-core5g"

if [[ "${1:-}" == "delete" ]]; then kind delete cluster --name "$CLUSTER"; rm -f "$KUBECONFIG"; exit 0; fi

echo "==> 1. Cluster kind '$CLUSTER' (kubeconfig : k8s/kubeconfig-core5g)"
kind get clusters 2>/dev/null | grep -qx "$CLUSTER" || kind create cluster --config k8s/kind-config.yaml
kind export kubeconfig --name "$CLUSTER" >/dev/null 2>&1

echo "==> 2. Images : telechargees directement par le noeud kind (Docker Hub)"
# LOAD_IMAGES=1 copie plutot les images locales dans le noeud (kind load), sans acces Internet
if [[ "${LOAD_IMAGES:-0}" == "1" ]]; then
  for img in mongo:4.4 free5gc/{nrf,amf,smf,upf,ausf,udm,udr,pcf,nssf,chf,nef,webui,ueransim}:$V; do
    kind load docker-image "$img" --name "$CLUSTER" >/dev/null && echo "    $img"
  done
fi

echo "==> 3. Namespace, ConfigMap (memes fichiers que Docker Compose) et Secret (certificats)"
kubectl apply -f k8s/free5gc-k8s.yaml --dry-run=client -o name >/dev/null   # validation
kubectl get ns "$NS" >/dev/null 2>&1 || kubectl create ns "$NS"
TMP=k8s/.generated; rm -rf "$TMP"; mkdir -p "$TMP"   # chemin relatif : lisible par kubectl.exe sous Windows
# Adaptation automatique : FQDN docker "xxx.free5gc.org" -> nom de Service Kubernetes "xxx"
for f in config/free5gc/*.yaml config/free5gc/*.sh config/ueransim/*.yaml; do
  sed -e 's/\.free5gc\.org//g' -e 's/10\.100\.200\.100/gnb/g' "$f" > "$TMP/$(basename "$f")"
done
kubectl -n "$NS" create configmap free5gc-config --from-file="$TMP" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n "$NS" create secret generic free5gc-cert --from-file=cert/ --dry-run=client -o yaml | kubectl apply -f -
rm -rf "$TMP"

echo "==> 4. Deploiement des NFs"
kubectl apply -f k8s/free5gc-k8s.yaml
kubectl -n "$NS" rollout status deploy/db deploy/nrf --timeout=180s
kubectl -n "$NS" rollout status deploy --timeout=600s

echo "==> 5. Provisioning des abonnes via la WebConsole (NodePort 30500 -> localhost:5500)"
sleep 5
WEBUI=http://localhost:5500 bash scripts/01-provision-subscribers.sh 3

echo "==> 6. Demarrage des UEs"
kubectl -n "$NS" scale deploy/ue --replicas=1
kubectl -n "$NS" rollout status deploy/ue --timeout=120s
echo "    attente des 3 sessions PDU (interfaces uesimtun)..."
for i in $(seq 1 40); do
  [[ "$(kubectl -n "$NS" exec deploy/ue -- sh -c 'ls /sys/class/net | grep -c uesimtun' 2>/dev/null)" == "3" ]] && break
  sleep 3
done
kubectl -n "$NS" get pods -o wide
kubectl -n "$NS" exec deploy/ue -- ip -br addr | grep uesimtun
kubectl -n "$NS" exec deploy/ue -- ping -c 4 -W 2 -I uesimtun0 8.8.8.8
