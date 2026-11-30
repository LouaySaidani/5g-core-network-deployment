# Difficultés rencontrées et solutions

La plupart des difficultés ne venaient pas de la théorie 5G, mais de l'intégration concrète des logiciels. C'est l'un des apports principaux du projet.

**Plan usager et environnement**

| Difficulté | Analyse | Solution retenue |
|---|---|---|
| **Module gtp5g absent sous Docker Desktop** | Le noyau WSL2 n'a pas d'en-têtes. Une recompilation complète du noyau a saturé la RAM, puis **rempli le disque C:**, avec un crash de WSL/Docker et un disque Docker passé en lecture seule. | Conteneur `gcc:13` privilégié, `make modules_prepare` sur les sources exactes du noyau, chargement avec `insmod` (`CONFIG_MODULE_FORCE_LOAD`). |
| **Taille de `struct module` différente** | Sans `pahole`, `olddefconfig` désactive le BTF des modules, et le module est refusé par le noyau. | Installation de `dwarves` et contrôle par `diff` des configurations. |
| **Version de gtp5g** | L'UPF v4.3.0 exige gtp5g < 0.10.3, mais la v0.10.2 ne compile pas sur Linux 6.18. | **Backport** du correctif amont `a2a19e2` sur la v0.10.2. |
| **Script `upf-iptables.sh` non exécutable** | Fins de ligne Windows (CRLF) introduites par `git clone` sous Windows. | Conversion en LF et `.gitattributes` (`*.sh text eol=lf`). |

**Cœur de réseau**

| Difficulté | Analyse | Solution retenue |
|---|---|---|
| **Trafic bloqué au premier iperf3** | `urrThreshold: 1000` dans la SMF : l'UPF envoie un rapport d'usage PFCP par kilo-octet, et la SMF est saturée. | Seuil porté à 100 Mo, période à 60 s. Résultat : plus de 200 Mbit/s stables. |
| **3ᵉ session PDU jamais établie** | La CHF v4.3.0 se bloque sur des requêtes de taxation simultanées. Elle démarrait aussi avant le FTP de facturation de la WebUI. | Enregistrements d'UEs échelonnés (2 s), `healthcheck` sur la WebUI et `depends_on: service_healthy` pour la CHF. |

**Supervision et provisioning**

| Difficulté | Analyse | Solution retenue |
|---|---|---|
| **cAdvisor inutilisable sous Docker Desktop** | Avec le *containerd image store*, cAdvisor ne trouve pas les couches (`failed to identify the read-write layer ID`) et ne publie aucune métrique par conteneur. | Collecte CPU/mémoire/réseau ajoutée à l'**exporter Go** via l'API Docker Engine (`/containers/{id}/stats`). |
| **Bug de l'API multi-abonnés de la WebConsole** | `POST /api/subscriber/{id}/{plmn}/{N}` incrémente un entier mais réutilise la même chaîne MSISDN : erreur `duplicate gpsi` dès le 2ᵉ abonné. | Script de provisioning qui crée chaque abonné par un appel séparé avec son propre MSISDN. |
| **Ports déjà utilisés sur l'hôte** | 3000, 8080 et 9090 étaient pris par d'autres projets (un autre cluster kind, Node.js). | Ports publiés : Grafana 3001, Prometheus 9095. |
| **API NRF protégée par OAuth2** | `nrfcfg.yaml` active `oauth: true`, donc l'exporter ne peut pas lire `/nnrf-nfm/v1/nf-instances` sans jeton. | L'exporter lit directement la collection `NfProfile` dans MongoDB, que le NRF utilise comme stockage. |
| **SBI en HTTP/2 clair (h2c) non décodé** | Wireshark ne reconnaît pas HTTP/2 sans TLS sur un port non standard (8000). | *Decode As* `tcp.port == 8000` → HTTP2 (option `-d` de tshark). |
| **Messages NAS « protégés » illisibles** | Après le *Security Mode*, les messages NAS sont encapsulés dans un en-tête de sécurité. | NEA0 côté AMF + préférence Wireshark `nas-5gs.null_decipher`. |

**Kubernetes**

| Difficulté | Analyse | Solution retenue |
|---|---|---|
| **NRF en échec (`read-only file system`)** | Le NRF, autorité OAuth2, re-signe les certificats au démarrage, alors qu'un Secret est en lecture seule. | initContainer qui copie les certificats dans un `emptyDir` accessible en écriture. |
| **Une NF démarre sans serveur SBI** | La NF se lie à son propre nom DNS. Au démarrage du pod, le Service headless n'est pas encore publié (`server misbehaving`), et le pod reste `Running` sans rien servir. | initContainer `wait-dns` sur chaque NF. |
| **AMF « cannot assign requested address »** | Pendant un *RollingUpdate*, l'ancien et le nouveau pod partagent le même nom DNS. | Stratégie `Recreate` pour tous les Deployments. |
| **gNB jamais connecté** | UERANSIM ne retente pas le NG Setup si l'AMF n'est pas prêt. | initContainer `wait-amf` sur le gNB. |

# Conclusion et perspectives

Ce projet a permis de construire **de bout en bout un réseau 5G Standalone fonctionnel**, entièrement avec des logiciels libres et sur un seul poste :

- un **cœur free5GC v4.3.0 complet** (NRF, AMF, SMF, UPF, AUSF, UDM, UDR, PCF, NSSF, CHF, NEF + WebConsole et MongoDB), déployé en micro-services avec **Docker Compose** puis sur **Kubernetes** ;
- un **RAN simulé UERANSIM** (gNB + plusieurs UEs) qui s'enregistre auprès du cœur avec une authentification **5G-AKA** et obtient des **sessions PDU** sur deux slices ;
- une **connectivité de bout en bout validée** (ping, HTTP, iperf3) vers un serveur du Data Network et vers Internet à travers le tunnel GTP-U et l'UPF ;
- une **analyse détaillée de la signalisation** (NGAP, NAS-5GS, SBI HTTP/2, PFCP, GTP-U) avec Wireshark ;
- une **supervision opérationnelle** avec Prometheus et deux tableaux de bord Grafana, enrichie par un **exporter développé en Go**.

Sur le plan technique, ce projet a rendu concrets les concepts de la 5G : la SBA (chaque NF n'est qu'un serveur HTTP/2 qui s'enregistre au NRF), la séparation des plans (la SMF programme l'UPF par PFCP sans jamais voir un paquet utilisateur) et le rôle central de la base d'abonnés dans l'authentification.

**Perspectives**

- **RAN réel avec OpenAirInterface** : remplacer UERANSIM par un gNB OAI (`nr-softmodem`) avec une carte SDR USRP B210 et un smartphone 5G ou un module Quectel muni d'une carte SIM programmable (sysmoISIM) aux valeurs K/OPc du projet. Le mode `--rfsim` d'OAI permettrait déjà un essai sans matériel.
- **Kubernetes « production »** : charts Helm *towards5gs-helm* avec Multus CNI (interfaces N2/N3/N4/N6 dédiées), Prometheus Operator, et réplication des NF sans état (AMF, SMF) derrière le SCP.
- **Sécurité** : activer TLS sur les SBI, le chiffrement NEA2 et la protection du SUPI (SUCI avec schéma de profil A/B).
- **QoS et slicing avancés** : flux QoS à débit garanti (5QI 1/2), UPF par slice, ULCL et MEC (*edge computing*).
- **Alerting** : règles Prometheus/Alertmanager, par exemple « NF injoignable » ou « échecs d'authentification > seuil ».

# Références

1. 3GPP TS 23.501 – *System architecture for the 5G System (5GS)*.
2. 3GPP TS 23.502 – *Procedures for the 5G System*.
3. 3GPP TS 24.501 – *NAS protocol for 5GS* ; TS 38.413 – *NGAP* ; TS 29.244 – *PFCP* ; TS 29.281 – *GTP-U*.
4. 3GPP TS 33.501 – *Security architecture and procedures for 5G System* (5G-AKA).
5. free5GC – documentation et dépôts : https://free5gc.org, https://github.com/free5gc/free5gc-compose, https://github.com/free5gc/gtp5g
6. UERANSIM – https://github.com/aligungr/UERANSIM
7. OpenAirInterface 5G – https://gitlab.eurecom.fr/oai/openairinterface5g
8. Prometheus – https://prometheus.io/docs ; Grafana – https://grafana.com/docs
9. kind – https://kind.sigs.k8s.io ; Kubernetes – https://kubernetes.io/docs
10. Microsoft WSL2 Linux Kernel – https://github.com/microsoft/WSL2-Linux-Kernel
