# Déploiement d'un réseau 5G SA conteneurisé

**Cœur 5G free5GC v4.3.0, RAN simulé UERANSIM, Docker Compose et Kubernetes, supervision Prometheus et Grafana, exporter écrit en Go**

Ce dépôt contient tout le nécessaire pour déployer un réseau 5G autonome (*Standalone*) complet sur un seul PC :

| Étape | Réalisation | Où regarder |
|---|---|---|
| 1. Architecture conteneurisée du 5GC | 11 NF free5GC + MongoDB dans Docker Compose, plan d'adressage fixe | [docker-compose.yaml](docker-compose.yaml), [config/free5gc/](config/free5gc/) |
| 2. Intégration RAN-Cœur | gNB + 3 UEs UERANSIM, enregistrement 5G-AKA | [config/ueransim/](config/ueransim/), [scripts/01-provision-subscribers.sh](scripts/01-provision-subscribers.sh) |
| 3. Tests et trafic | Sessions PDU, ping, HTTP, iperf3, capture Wireshark | [scripts/02-test-connectivity.sh](scripts/02-test-connectivity.sh), [scripts/03-capture-scenario.sh](scripts/03-capture-scenario.sh), [captures/](captures/) |
| 4. Supervision | Prometheus + 2 tableaux de bord Grafana + exporter Go | [monitoring/](monitoring/), [exporter/](exporter/) |
| Bonus : Kubernetes | Même cœur déployé sur un cluster kind | [k8s/](k8s/) |

Le rapport complet se trouve dans [rapport/Rapport_Reseau_5G.pdf](rapport/Rapport_Reseau_5G.pdf), avec une version modifiable dans [rapport/Rapport_Reseau_5G.docx](rapport/Rapport_Reseau_5G.docx).

### Résultats obtenus

| Vérification | Résultat |
|---|---|
| NG Setup gNB ↔ AMF | réussi (SCTP 38412) |
| Enregistrement 5G-AKA de 3 UEs | `RM-REGISTERED` / `CM-CONNECTED`, environ 90 ms par UE |
| Sessions PDU | 3/3 `PS-ACTIVE` (10.60.0.x, slice 1-010203, DNN internet) |
| Ping UE → serveur DN / Internet | 0 % de perte, RTT ≈ 1,5 ms / ≈ 50 ms |
| HTTP dans le tunnel GTP-U | page du DN + `google.com` HTTP 200 |
| Débit TCP iperf3 (UE → DN) | **≈ 210 Mbit/s** |
| Test de charge (3 vagues de 10 UEs + 4 flux iperf3) | 10/10 sessions par vague, pics à 135 Mbit/s dans l'UPF |
| Capture Wireshark | NGAP, NAS-5GS, SBI HTTP/2 (127 requêtes), PFCP, GTP-U décodés |
| Kubernetes (kind) | 15 pods `Running`, 3 sessions PDU, ping Internet OK |

---

## Sommaire

1. [Architecture](#1-architecture)
2. [Prérequis](#2-prérequis)
3. [Installation pas à pas](#3-installation-pas-à-pas)
4. [Intégration RAN-Cœur (UERANSIM)](#4-intégration-ran-cœur-ueransim)
5. [Tests de bout en bout et génération de trafic](#5-tests-de-bout-en-bout-et-génération-de-trafic)
6. [Analyse Wireshark](#6-analyse-wireshark)
7. [Supervision Prometheus / Grafana](#7-supervision-prometheus--grafana)
8. [Déploiement Kubernetes (kind)](#8-déploiement-kubernetes-kind)
9. [Arborescence du projet](#9-arborescence-du-projet)
10. [Dépannage](#10-dépannage)
11. [Générer le rapport](#11-générer-le-rapport)

---

## 1. Architecture

![Architecture](docs/screenshots/00-architecture.png)

Le cœur 5G suit l'architecture orientée services (**SBA**) de la norme 3GPP TS 23.501. Les fonctions du plan de contrôle communiquent en **HTTP/2 (SBI)** et découvrent leurs pairs via le **NRF**. Le plan usager est assuré par l'**UPF**, qui s'appuie sur le module noyau `gtp5g`.

| Conteneur | Rôle | IP | Interfaces / ports |
|---|---|---|---|
| `nrf` | Network Repository Function : annuaire et découverte des NF, OAuth2 | 10.100.200.10 | SBI 8000 |
| `amf` | Access & Mobility Mgmt : enregistrement, NAS, mobilité | 10.100.200.11 | **N2** NGAP/SCTP 38412, SBI 8000 |
| `smf` | Session Mgmt : sessions PDU, allocation IP, pilotage UPF | 10.100.200.12 | **N4** PFCP/UDP 8805, SBI 8000 |
| `upf` | User Plane : routage GTP-U, NAT vers Internet | 10.100.200.13 | **N3** GTP-U/UDP 2152, N4, N6 |
| `ausf` | Authentification 5G-AKA | 10.100.200.14 | SBI |
| `udm` | Données abonnés, génération des vecteurs AKA | 10.100.200.15 | SBI |
| `udr` | Référentiel de données (stockage MongoDB) | 10.100.200.16 | SBI |
| `pcf` | Politiques (QoS, AM/SM policies) | 10.100.200.17 | SBI |
| `nssf` | Sélection des tranches réseau (slices) | 10.100.200.18 | SBI |
| `chf` | Charging Function (taxation) | 10.100.200.19 | SBI |
| `nef` | Exposition des capacités réseau | 10.100.200.20 | SBI |
| `webui` | WebConsole (gestion des abonnés) | 10.100.200.21 | http://localhost:5000 |
| `mongodb` | Base de données (profils abonnés, profils NF) | 10.100.200.30 | 27017 |
| `gnb` | gNodeB simulé (UERANSIM) | 10.100.200.100 | N2, N3, liaison radio simulée UDP 4997 |
| `ue` | 3 UEs simulés (UERANSIM `-n 3 -t 2000`) | 10.100.200.101 | interfaces `uesimtun0..2` |
| `dn-server` | Serveur du Data Network (iperf3, HTTP) | 10.100.200.200 | 80, 5201-5204 |
| `prometheus` | Collecte des métriques | 10.100.200.50 | http://localhost:9095 |
| `grafana` | Tableaux de bord | 10.100.200.51 | http://localhost:3001 |
| `free5gc-exporter` | Exporter Prometheus **écrit en Go** | 10.100.200.53 | http://localhost:9200/metrics |

**Paramètres radio et abonnés**

- PLMN : **MCC 208 / MNC 93** (PLMN de test), TAC 1
- Slices : `SST 1 / SD 010203` et `SST 1 / SD 112233`, DNN `internet`
- Pools d'adresses UE : `10.60.0.0/16` (slice 010203) et `10.61.0.0/16` (slice 112233)
- Sécurité NAS : intégrité **NIA2** (AES), chiffrement **NEA0** (nul), ce qui laisse les messages NAS lisibles dans Wireshark
- Abonnés : IMSI `208930000000001` à `...005`, K = `8baf473f2f8fd09487cccbd7097c6862`, OPc = `8e27b6af0e692e750f32667a3b14605d`

---

## 2. Prérequis

| Outil | Version testée | Remarque |
|---|---|---|
| Windows 11 + WSL2 (Ubuntu) | noyau `6.18.58.1-microsoft-standard-WSL2` | ou une VM Ubuntu 22.04/24.04 |
| Docker Desktop | 28.5 (Compose v2.40) | moteur WSL2 |
| Wireshark | 4.x | analyse des captures `.pcap` |
| kind + kubectl | kind 0.33 / kubectl 1.34 | uniquement pour la partie Kubernetes |
| Ressources | 4 vCPU, 8 Go RAM, **10 Go libres sur le disque** | environ 5 Go d'images Docker |

> **Point clé : le module noyau `gtp5g`.** L'UPF de free5GC ne traite pas les paquets en espace utilisateur. Il crée une interface `upfgtp` gérée par le module noyau **gtp5g**. Les conteneurs partagent le noyau de l'hôte, donc ce module doit être chargé **sur l'hôte**. Sous Docker Desktop, cet hôte est la VM WSL2.

---

## 3. Installation pas à pas

### 3.1 Compiler et charger `gtp5g`

> L'UPF free5GC v4.3.0 exige **0.9.3 ≤ gtp5g < 0.10.3**, d'où la version **v0.10.2**.

**Sous Windows ou macOS, avec Docker Desktop** (depuis Git Bash) :

```bash
bash scripts/00-install-gtp5g.sh
```

Le script lance un conteneur `gcc:13` **privilégié** qui :

1. télécharge les sources exactes du noyau de la VM Docker (ex. `linux-msft-wsl-6.18.58.1`) ;
2. reprend sa configuration (`/proc/config.gz`) et lance `make modules_prepare` (environ 1 min, sans recompiler tout le noyau) ;
3. compile gtp5g et le charge avec `insmod` ;
4. supprime ensuite les sources, pour ne garder que le `.ko` en cache dans le volume `gtp5g-build`.

Le module n'est pas persistant : **relancez le script après chaque redémarrage de Docker Desktop** (quelques secondes, car le `.ko` est en cache).

> ⚠️ Prévoir **au moins 3 Go libres sur C:** pendant la compilation. Il ne faut **pas** recompiler tout le noyau WSL dans la distribution Ubuntu : on l'a tenté (plus de 6 Go, 7,6 Go de RAM saturés). Le disque C: s'est rempli et a fait planter WSL et Docker Desktop.

**Sous Ubuntu natif / VM** :

```bash
sudo apt install -y build-essential linux-headers-$(uname -r) git
git clone -b v0.10.2 https://github.com/free5gc/gtp5g.git && cd gtp5g
make && sudo make install          # module chargé + chargé au démarrage
lsmod | grep gtp5g
```

![gtp5g chargé](docs/screenshots/t-01-gtp5g.png)

### 3.2 Démarrer le cœur 5G et la supervision

```bash
cd "projet 5g"                      # dossier du projet
docker compose up -d                # 11 NF + MongoDB + gNB + DN + Prometheus + Grafana + exporter
docker compose ps
```

Le fichier `.env` fixe la version des images (`FREE5GC_VERSION=v4.3.0`) et le nombre d'UEs simulés (`NUM_UES=3`).

![docker compose ps](docs/screenshots/t-02-compose-ps.png)

Vérifications :

```bash
docker logs nrf | grep -i register   # chaque NF s'enregistre auprès du NRF
docker logs upf | tail               # "UPF started", interface upfgtp créée
docker logs smf | grep -i pfcp       # association PFCP SMF <-> UPF établie
docker logs gnb                      # "NG Setup procedure is successful"
```

### 3.3 Provisionner les abonnés

Les UEs ne peuvent s'enregistrer que si leur profil existe dans l'UDR (MongoDB). Deux méthodes sont possibles :

- **Interface web** : http://localhost:5000 (`admin` / `free5gc`), menu *Subscribers*, bouton *New Subscriber*
- **Script, via l'API REST de la WebConsole** :

```bash
bash scripts/01-provision-subscribers.sh 5      # crée imsi-208930000000001 à ...005
```

![WebConsole](docs/screenshots/04-webui-subscribers.png)

---

## 4. Intégration RAN-Cœur (UERANSIM)

```bash
docker compose --profile ran-ue up -d ue        # démarre 3 UEs (nr-ue -n 3 -t 2000)
docker logs ue | grep -E "Registration|PDU Session|TUN"
```

Séquence observée pour chaque UE :

1. **NG Setup** gNB ↔ AMF (au démarrage du gNB, SCTP 38412)
2. **Registration Request** → Authentication (5G-AKA via AUSF/UDM/UDR) → Security Mode → **Registration Accept**
3. **PDU Session Establishment** : l'AMF sélectionne la SMF, la SMF consulte UDM et PCF, alloue l'IP `10.60.0.x` et programme l'UPF en **PFCP** (règles PDR/FAR/QER)
4. Création de l'interface `uesimtunX` dans le conteneur `ue`

> Les UEs démarrent **à 2 s d'intervalle** (`-t 2000`). Avec `nr-ue -n 3` seul, ils s'enregistrent dans la même milliseconde. La CHF de free5GC v4.3.0 se bloque alors sur l'une des requêtes de taxation simultanées, et la 3ᵉ session reste en `PS-ACTIVE-PENDING`.

![Logs UE](docs/screenshots/t-05-ue-logs.png)

Commandes utiles (`nr-cli`) :

```bash
docker exec ue ./nr-cli --dump                                # liste des UEs
docker exec ue ./nr-cli imsi-208930000000001 -e status        # état RM/CM/MM
docker exec ue ./nr-cli imsi-208930000000001 -e ps-list       # sessions PDU
docker exec gnb ./nr-cli UERANSIM-gnb-208-93-1 -e ue-list     # UEs vus par le gNB
```

---

## 5. Tests de bout en bout et génération de trafic

```bash
bash scripts/02-test-connectivity.sh
```

Le script vérifie l'état du gNB et des UEs, les sessions PDU, un ping vers le serveur du DN et vers Internet (8.8.8.8), une requête HTTP dans le tunnel et un débit iperf3.

Chemin d'un paquet : `UE (uesimtun0) → [liaison radio simulée] → gNB → GTP-U/N3 → UPF → NAT/N6 → DN / Internet`

![Tests](docs/screenshots/t-06-tests.png)

**Charge** (pour Grafana) : 10 UEs supplémentaires en 3 vagues, avec 4 flux iperf3 parallèles par vague :

```bash
bash scripts/04-load-test.sh 10 3
```

---

## 6. Analyse Wireshark

```bash
bash scripts/03-capture-scenario.sh          # produit captures/scenario-5g-complet.pcap
```

Le script capture le bridge `br-free5gc` pendant un scénario complet : enregistrement, session PDU, trafic, puis désenregistrement.

Dans Wireshark :

1. *Analyze > Decode As…* : `TCP port 8000` → **HTTP2** (les SBI sont en HTTP/2 clair, « h2c »)
2. *Preferences > Protocols > NAS-5GS* : cocher **« Try to detect and decode 5G-EA0 ciphered messages »**
3. Filtres d'affichage :

| Filtre | Ce qu'on observe |
|---|---|
| `ngap` | NG Setup, Initial UE Message, Initial Context Setup, PDU Session Resource Setup |
| `nas-5gs` | Registration, Authentication, Security Mode, PDU Session Establishment |
| `pfcp` | Association Setup, Session Establishment/Modification (N4) |
| `http2.header.value contains "nausf"` | appels SBI d'authentification |
| `gtp` | trafic utilisateur encapsulé (N3), TEID |
| `icmp && !gtp` | trafic décapsulé côté N6 |

Analyse automatique (tshark) : `bash scripts/05-analyse-pcap.sh` produit dans [captures/analyse/](captures/analyse/) la hiérarchie des protocoles, le flux NGAP/NAS/PFCP horodaté, la liste des appels SBI, les tunnels GTP-U (TEID) et les conversations IP.

![Wireshark : enregistrement et session PDU](docs/screenshots/08-wireshark-registration.png)
![Wireshark : appels SBI HTTP/2](docs/screenshots/11-wireshark-sbi.png)
![Wireshark : PFCP (N4)](docs/screenshots/09-wireshark-pfcp.png)
![Wireshark : GTP-U (N3)](docs/screenshots/10-wireshark-gtpu.png)

---

## 7. Supervision Prometheus / Grafana

| URL | Identifiants |
|---|---|
| Grafana : http://localhost:3001 | `admin` / `admin` |
| Prometheus : http://localhost:9095 | aucun |
| Exporter Go : http://localhost:9200/metrics | aucun |

Sources de métriques :

1. **Métriques natives free5GC** (`metrics.enable: true` dans chaque `*cfg.yaml`, port 9091) : messages NGAP et NAS par type, requêtes SBI entrantes et sortantes avec histogrammes de latence, UEs et sessions PDU de l'AMF.
2. **Exporter Go** ([exporter/main.go](exporter/main.go)) :
   - `free5gc_subscribers_total` : nombre d'abonnés (MongoDB)
   - `free5gc_nf_registered{nf_type,status}` : profils NF enregistrés au NRF
   - `free5gc_nf_sbi_up` / `free5gc_nf_sbi_latency_seconds` : santé des interfaces SBI
   - `free5gc_container_{cpu,memory,network}` : ressources par conteneur (API Docker Engine)

Tableaux de bord provisionnés automatiquement (dossier *5G Core - free5GC*) :

- **5G Core - Vue d'ensemble** : UEs, sessions PDU, abonnés, NF, disponibilité SBI, messages NGAP/NAS/SBI, latences
- **5G - Ressources et plan usager** : débit UPF/gNB, CPU et mémoire par conteneur

![Métriques](docs/screenshots/t-13-metrics.png)
![Grafana overview](docs/screenshots/20-grafana-overview.png)
![Grafana resources](docs/screenshots/21-grafana-resources.png)

---

## 8. Déploiement Kubernetes (kind)

Prérequis : `kind`, `kubectl` et le module `gtp5g` chargé (le nœud kind est un conteneur qui partage le noyau de la VM Docker). Pour économiser la RAM, arrêtez d'abord la stack Compose (`docker compose --profile ran-ue stop`).

```bash
bash k8s/deploy.sh                               # cluster kind "core5g" + 15 Deployments + Services headless
export KUBECONFIG="$PWD/k8s/kubeconfig-core5g"     # kubeconfig dédié (votre contexte par défaut n'est pas modifié)
kubectl -n free5gc get pods -o wide
kubectl -n free5gc exec deploy/ue -- ping -c 3 -I uesimtun0 8.8.8.8
bash k8s/deploy.sh delete                        # suppression du cluster
```

Choix de conception :

- un **Deployment + Service headless** par NF : le nom DNS `amf` résout directement l'IP du pod, ce qui permet à la NF de s'y lier, exactement comme avec Docker Compose ;
- les **mêmes fichiers de configuration** sont injectés via une ConfigMap (le script remplace `xxx.free5gc.org` par `xxx`), et les certificats via un Secret ;
- l'UPF, le gNB et les UEs sont `privileged` (création des interfaces `upfgtp` et `uesimtun`) ;
- des **initContainers** gèrent l'ordre de démarrage : `wait-dns` sur chaque NF (attente de son propre nom DNS), `wait-webui-ftp` sur la CHF et `wait-amf` sur le gNB ;
- la stratégie **`Recreate`** est utilisée, car avec un *RollingUpdate*, deux pods partageraient le même nom DNS ;
- le NRF reçoit ses certificats dans un `emptyDir` accessible en écriture, car il re-signe les certificats au démarrage ;
- la WebConsole est exposée en **NodePort 30500**, accessible sur http://localhost:5500.

![Kubernetes](docs/screenshots/t-16-k8s.png)

---

## 9. Arborescence du projet

```
.
├── docker-compose.yaml          # déploiement complet (cœur + RAN + DN + supervision)
├── .env                         # version des images, nombre d'UEs
├── config/
│   ├── free5gc/                 # amfcfg, smfcfg, upfcfg, nrfcfg ... (métriques activées)
│   ├── ueransim/                # gnbcfg.yaml, uecfg.yaml
│   └── subscriber-template.json # profil abonné (5G-AKA, slices, DNN, AMBR)
├── cert/                        # certificats TLS des NF (fournis par free5gc-compose)
├── exporter/                    # exporter Prometheus en Go (main.go, Dockerfile)
├── monitoring/
│   ├── prometheus/prometheus.yml
│   └── grafana/                 # provisioning + dashboards JSON + générateur Python
├── scripts/
│   ├── 00-install-gtp5g.sh      # compile + charge le module noyau gtp5g (conteneur privilégié)
│   ├── gtp5g-v0.10.2-linux-6.18.patch   # backport du correctif amont (noyau 6.18)
│   ├── 01-provision-subscribers.sh      # abonnés via l'API REST de la WebConsole
│   ├── 02-test-connectivity.sh          # tests de bout en bout
│   ├── 03-capture-scenario.sh           # capture pcap d'un scénario complet
│   ├── 04-load-test.sh                  # charge (vagues d'UEs + iperf3)
│   └── 05-analyse-pcap.sh               # analyse tshark automatique
├── k8s/                         # kind-config.yaml, free5gc-k8s.yaml, deploy.sh
├── captures/                    # scenario-5g-complet.pcap + analyse/ (résultats tshark)
├── docs/screenshots/            # captures d'écran
└── rapport/                     # Rapport_Reseau_5G.pdf / .docx, sources Markdown, build.sh
```

---

## 10. Dépannage

| Symptôme | Cause probable | Solution |
|---|---|---|
| `upf` s'arrête : *"open Gtp5g: ... no such file"* ou *"version mismatch"* | module `gtp5g` non chargé | `bash scripts/00-install-gtp5g.sh` |
| UE : *"Authentication Reject"* / *"MAC failure"* | K/OPc différents entre UE et UDR | comparer `uecfg.yaml` et l'abonné dans la WebConsole |
| UE : *"Registration Reject [PLMN not allowed]"* | abonné absent | `scripts/01-provision-subscribers.sh` |
| gNB : *"NG Setup failure"* | TAC ou slice non supportés par l'AMF | aligner `tac`/`slices` (gnbcfg) et `supportTaiList`/`plmnSupportList` (amfcfg) |
| Ping depuis l'UE sans réponse | NAT absent dans l'UPF | vérifier `upf-iptables.sh` (MASQUERADE sur eth0) |
| `port is already allocated` | port déjà utilisé sur l'hôte | modifier le port publié dans `docker-compose.yaml` |
| `duplicate gpsi` avec l'API multi-abonnés | bug de la WebConsole v4.3.0 (MSISDN non incrémenté) | utiliser `01-provision-subscribers.sh` (un appel par abonné) |
| 3ᵉ UE en `PS-ACTIVE-PENDING`, SMF : *Charging Data Request failed* | CHF bloquée par des requêtes simultanées | garder `-t 2000`, puis `docker compose restart free5gc-chf` et redémarrer les UEs |
| iperf3 bloqué, puis plus aucun trafic | `urrThreshold` trop bas : un rapport PFCP par Ko, SMF saturée | `urrThreshold: 100000000` dans `smfcfg.yaml` (déjà appliqué) |
| `./upf-iptables.sh: cannot execute` | fins de ligne Windows (CRLF) | `sed -i 's/\r$//' config/free5gc/upf-iptables.sh` (le `.gitattributes` l'évite) |
| `insmod: Invalid module format` | configuration du noyau différente (BTF) | le script installe `dwarves` (pahole). Vérifier le `diff` de configuration affiché |

## 11. Générer le rapport

```bash
cd rapport && npm install        # playwright-core (pilote Microsoft Edge pour le PDF)
bash build.sh                    # Markdown -> HTML (pandoc, via Docker) -> PDF (Edge) + DOCX
python ../monitoring/grafana/generate_dashboards.py   # (re)génère les tableaux de bord Grafana
```

---

Réinitialisation complète :

```bash
docker compose --profile ran-ue down -v     # supprime aussi les volumes (base MongoDB, Prometheus, Grafana)
```
