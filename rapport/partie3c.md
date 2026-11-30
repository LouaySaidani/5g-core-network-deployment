# Déploiement sur Kubernetes

## Objectif et choix

Le même cœur 5G a été déployé sur un cluster **Kubernetes** local créé avec **kind** (*Kubernetes IN Docker*, nœud v1.37). Le but était d'aller au-delà de Docker Compose et de se rapprocher d'un déploiement « cloud-native » d'opérateur. Le fichier `k8s/free5gc-k8s.yaml` décrit **15 Deployments** (11 NF, MongoDB, WebUI, gNB, UEs) et leurs Services. Le script `k8s/deploy.sh` automatise toute la mise en place :

1. création du cluster, avec un kubeconfig dédié pour ne pas modifier le contexte kubectl par défaut ;
2. génération d'une **ConfigMap** à partir des **mêmes fichiers** `config/` que Docker Compose (les noms `xxx.free5gc.org` deviennent `xxx`) et d'un **Secret** pour les certificats ;
3. déploiement des NF, puis provisioning des abonnés via la WebConsole exposée en **NodePort 30500** ;
4. démarrage des UEs et test de connectivité.

| Problème propre à Kubernetes | Solution |
|---|---|
| Une NF se lie (*bind*) à son propre nom DNS, alors qu'un Service classique a une IP virtuelle | **Services headless** (`clusterIP: None`) avec `publishNotReadyAddresses` : le nom résout directement l'IP du pod |
| Le nom n'est pas encore publié au tout début de la vie du pod | initContainer **`wait-dns`** sur chaque NF |
| Pendant un *RollingUpdate*, deux pods partagent le même nom | stratégie **`Recreate`** |
| Le NRF écrit dans `cert/` alors que le Secret est en lecture seule | initContainer qui copie les certificats dans un **`emptyDir`** |
| Ordre de démarrage (Compose : `depends_on`) | initContainers **`wait-amf`** (gNB) et **`wait-webui-ftp`** (CHF) |
| L'UPF, le gNB et les UEs créent des interfaces réseau | `securityContext: privileged`, et le module gtp5g est partagé par le nœud kind |

## Résultat

![Le cœur free5GC et UERANSIM déployés sur Kubernetes : pods, Services headless et connectivité des UEs](docs/screenshots/t-16-k8s.png){width=80%}

Les 15 pods sont `Running`, répartis par plan grâce au label `plane` : *control*, *user*, *ran*, *data*, *oam*. Les 3 UEs obtiennent une session PDU (10.60.0.41 à .43) et joignent Internet à travers l'UPF du cluster, avec **0 % de perte**.

**Comparaison Docker Compose / Kubernetes**

| Critère | Docker Compose | Kubernetes (kind) |
|---|---|---|
| Mise en route | `docker compose up -d` (≈ 30 s) | `deploy.sh` (≈ 3 min, téléchargement des images compris) |
| Adressage | IP fixes, alias DNS sur un bridge | IP dynamiques, DNS de cluster (Services headless) |
| Ordre de démarrage | `depends_on` + `healthcheck` | initContainers, *probes* |
| Résilience | redémarrage manuel | redémarrage automatique des pods, `rollout restart` |
| Mise à l'échelle | limitée | `kubectl scale` (pertinent pour les NF sans état avec un SCP) |
| Usage adapté | développement, laboratoire, débogage Wireshark | pré-production, multi-nœuds, CI/CD |

Le déploiement Kubernetes montre aussi les limites d'un cœur 5G pensé pour des IP fixes. En production, on utiliserait **Multus CNI** pour donner à l'AMF, la SMF et l'UPF des interfaces dédiées N2/N3/N4/N6 avec des IP stables (approche des charts Helm *towards5gs*).
