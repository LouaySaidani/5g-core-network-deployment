# Introduction {.newpage}

La cinquième génération de réseaux mobiles (5G) ne se limite pas à une nouvelle interface radio plus rapide. Son cœur de réseau, le **5G Core (5GC)**, a été entièrement repensé par le 3GPP (Release 15 et suivantes) autour de principes venus du monde du *cloud* : fonctions réseau logicielles, interfaces de type API REST, séparation stricte des plans de contrôle et usager, découpage en tranches (*network slicing*). Ce changement de paradigme permet de déployer un cœur 5G complet sous forme de **conteneurs** sur du matériel standard, ce qui était impensable avec les cœurs 2G/3G/4G basés sur des équipements dédiés.

Ce TP de *Réseaux Large Bande 2* met en pratique ces principes. Il s'agit de construire, de manière autonome, un réseau 5G *Standalone* complet et fonctionnel sur un simple PC, avec uniquement des logiciels libres :

- **free5GC** pour le cœur de réseau (plans de contrôle et usager) ;
- **UERANSIM** pour simuler la partie radio (gNodeB et terminaux UE) ;
- **Docker / Docker Compose** et **Kubernetes** pour l'orchestration ;
- **MongoDB** pour la base des abonnés ;
- **Prometheus / Grafana** pour la supervision ;
- le langage **Go** (langage de free5GC) pour le développement d'un outil de supervision.

**Objectifs du travail demandé**

1. **Conception de l'architecture** : définir un environnement conteneurisé cohérent pour l'ensemble des fonctions du 5GC (AMF, SMF, UPF, etc.).
2. **Intégration RAN-Cœur** : connecter UERANSIM au cœur pour simuler l'enregistrement des UEs.
3. **Tests et génération de trafic** : établir des sessions de données, analyser la signalisation avec Wireshark et valider la connectivité de bout en bout.
4. **Supervision** : mettre en place des tableaux de bord Grafana pour surveiller la charge et la santé du réseau.

Le rapport suit ces quatre étapes, après un rappel des notions théoriques nécessaires. Toutes les configurations, tous les scripts et toutes les captures cités sont fournis dans le dossier du projet (voir le `README.md`).

# Rappels théoriques sur le système 5G

## Architecture générale du 5GS

Le système 5G (*5G System*, 5GS) se compose de trois parties :

- l'**équipement utilisateur (UE)**, identifié de manière permanente par son **SUPI** (au format IMSI : MCC + MNC + MSIN) ;
- le **réseau d'accès radio NG-RAN**, constitué de stations de base **gNodeB (gNB)** ;
- le **cœur de réseau 5GC**, qui gère l'authentification, la mobilité, les sessions et le routage des données vers un **Data Network (DN)**, par exemple Internet.

## Architecture orientée services (SBA)

Contrairement à l'EPC 4G et à ses interfaces point à point (S6a, S11, etc.), le plan de contrôle du 5GC repose sur une **Service-Based Architecture**. Chaque **fonction réseau (NF)** expose des services via une interface **SBI** (*Service-Based Interface*) en **HTTP/2 + JSON**, décrite en OpenAPI par le 3GPP. Une NF qui a besoin d'un service le découvre d'abord auprès du **NRF**, puis l'appelle directement (modèle producteur/consommateur).

| NF | Nom complet | Rôle principal |
|---|---|---|
| **AMF** | Access and Mobility Management Function | Point d'entrée de la signalisation UE (N1/N2), enregistrement, mobilité, sécurité NAS |
| **SMF** | Session Management Function | Création des sessions PDU, allocation d'adresse IP, pilotage de l'UPF (N4) |
| **UPF** | User Plane Function | Acheminement des paquets utilisateur, encapsulation GTP-U, NAT, QoS |
| **AUSF** | Authentication Server Function | Authentification 5G-AKA / EAP-AKA' |
| **UDM** | Unified Data Management | Données d'abonnement, génération des vecteurs d'authentification |
| **UDR** | Unified Data Repository | Stockage des données (abonnés, politiques) |
| **PCF** | Policy Control Function | Règles de politique (QoS, accès, sessions) |
| **NRF** | NF Repository Function | Annuaire : enregistrement et découverte des NF, jetons OAuth2 |
| **NSSF** | Network Slice Selection Function | Choix de la tranche réseau (S-NSSAI) |
| **CHF** | Charging Function | Taxation convergente |
| **NEF** | Network Exposure Function | Exposition des capacités réseau aux applications tierces |

## Interfaces de référence

| Interface | Entre | Protocole | Rôle |
|---|---|---|---|
| **N1** | UE ↔ AMF | NAS-5GS (transporté par le gNB) | enregistrement, authentification, sessions |
| **N2** | gNB ↔ AMF | NGAP sur **SCTP** (port 38412) | signalisation RAN-cœur |
| **N3** | gNB ↔ UPF | **GTP-U** sur UDP 2152 | tunnel des données utilisateur |
| **N4** | SMF ↔ UPF | **PFCP** sur UDP 8805 | programmation des règles de l'UPF |
| **N6** | UPF ↔ DN | IP | sortie vers le Data Network / Internet |
| **Nxxx** | NF ↔ NF | HTTP/2 (SBI) | services du plan de contrôle |

## Séparation des plans (CUPS) et règles PFCP

Le plan de contrôle (SMF) et le plan usager (UPF) sont séparés : la SMF décide et l'UPF exécute. Via PFCP, la SMF installe dans l'UPF, pour chaque session :

- des **PDR** (*Packet Detection Rules*) pour reconnaître les paquets (TEID GTP-U en montée, IP de l'UE en descente) ;
- des **FAR** (*Forwarding Action Rules*) pour indiquer quoi en faire (décapsuler vers N6, encapsuler vers le gNB) ;
- des **QER** / **URR** pour appliquer la QoS et mesurer l'usage.

## Identifiants et network slicing

- **PLMN** = MCC + MNC (ici 208/93, PLMN de test de free5GC).
- **S-NSSAI** = SST (*Slice/Service Type* : 1 = eMBB, 2 = URLLC, 3 = MIoT) + SD (*Slice Differentiator*). Deux tranches sont configurées : `1-010203` et `1-112233`.
- **DNN** (équivalent de l'APN en 4G) : ici `internet`.
- **TAC** : code de zone de suivi (*Tracking Area*), ici 1.

## Procédures clés

**Enregistrement (Registration)**. L'UE envoie un *Registration Request* (avec son identité masquée, le SUCI). L'AMF sollicite l'AUSF, qui obtient de l'UDM un vecteur d'authentification calculé à partir de la clé secrète **K** et de l'**OPc** de l'abonné (algorithme MILENAGE). L'authentification **5G-AKA** est mutuelle : l'UE vérifie le réseau grâce à l'AUTN et le réseau vérifie l'UE grâce au RES\*. Viennent ensuite le *Security Mode Command* (choix des algorithmes d'intégrité NIA et de chiffrement NEA), puis le *Registration Accept*.

**Établissement de session PDU**. L'UE demande une session sur un DNN et une slice. L'AMF sélectionne une SMF, qui récupère le profil de session (UDM), la politique (PCF), alloue une adresse IP, choisit un UPF et lui envoie un *PFCP Session Establishment*. L'AMF transmet ensuite au gNB les informations du tunnel N3 (*PDU Session Resource Setup*). Les données circulent alors dans le tunnel GTP-U identifié par des **TEID**.

# Outils et écosystème open source

| Composant | Outil | Version | Justification |
|---|---|---|---|
| Cœur 5G | **free5GC** | v4.3.0 | 5GC complet conforme Release 15+, écrit en Go, images Docker officielles |
| RAN simulé | **UERANSIM** | v3.2.x (image free5gc v4.3.0) | simule gNB + UEs, NGAP/NAS conformes, interfaces TUN pour le trafic réel |
| RAN réel (option) | **OpenAirInterface** | — | gNB/UE logiciels compatibles SDR (USRP), voir « Perspectives » |
| Conteneurs | **Docker / Docker Compose** | 28.5 / v2.40 | déploiement déclaratif (YAML) de tous les services |
| Orchestration | **Kubernetes (kind)** | v1.3x | déploiement en cluster, Deployments/Services/ConfigMaps |
| Données | **MongoDB** | 4.4 | base des abonnés (UDR), profils NF (NRF), données de taxation |
| Supervision | **Prometheus + Grafana** | 3.5 / 12.1 | collecte de métriques + tableaux de bord |
| Développement | **Go** | 1.26 | exporter Prometheus maison, même langage que free5GC |
| Analyse | **Wireshark / tshark** | 4.x | décodage NGAP, NAS-5GS, PFCP, HTTP/2, GTP-U |

**Pourquoi UERANSIM plutôt qu'OpenAirInterface ?** OAI implémente une vraie couche physique 5G NR. Il faut alors soit une carte SDR (USRP B210, etc.) et un terminal 5G, soit le mode *RF simulator*, très gourmand en CPU. UERANSIM simule directement les couches hautes (RRC/NAS) et produit une signalisation NGAP/NAS strictement conforme. C'est suffisant pour valider l'intégration avec le cœur, et l'outil reste léger, avec plusieurs UEs par conteneur. OAI est discuté en perspective.
