## Mise en place pas à pas

La séquence complète de déploiement, documentée dans le `README.md`, se résume à quatre commandes :

```bash
bash scripts/00-install-gtp5g.sh               # 1. module noyau gtp5g (une fois par démarrage)
docker compose up -d                           # 2. cœur 5G + gNB + DN + supervision
bash scripts/01-provision-subscribers.sh 5     # 3. abonnés dans l'UDR (MongoDB)
docker compose --profile ran-ue up -d ue       # 4. démarrage des UEs
```

![Compilation et chargement du module gtp5g v0.10.2 dans le noyau WSL2](docs/screenshots/t-01-gtp5g.png){width=78%}

La sortie ci-dessus montre trois points importants :

- le contrôle de configuration ne relève que deux options liées à la version de gcc (13.5 contre 13.2), sans effet sur `struct module` ;
- le correctif noyau 6.18 est bien appliqué ;
- le *vermagic* du module est identique au noyau en cours. L'UPF crée alors son interface `upfgtp`.

# Étape 2 : intégration RAN-Cœur avec UERANSIM

## Configuration du gNB et des UEs

Le gNB (`gnbcfg.yaml`) annonce le même PLMN (208/93), le même TAC (1) et les mêmes slices que l'AMF. Sans cette cohérence, la procédure **NG Setup** est rejetée. Il écoute sur 10.100.200.100 pour la liaison radio simulée (RLS, UDP 4997), pour N2 et pour N3.

Chaque UE (`uecfg.yaml`) contient son **SUPI**, sa clé **K**, son **OPc** et l'AMF d'authentification. Ces valeurs doivent être **strictement identiques** à celles de l'abonné dans l'UDR, faute de quoi l'authentification 5G-AKA échoue (*MAC failure*). L'UE demande une session PDU de type IPv4 sur le DNN `internet` et la slice `1-010203`.

> **Choix de mise en œuvre.** UERANSIM permet de lancer N UEs dans un seul processus (`nr-ue -n N`). Ils s'enregistrent alors tous dans la même milliseconde. Nous avons constaté que la **CHF de free5GC v4.3.0 se bloque** quand elle reçoit simultanément plusieurs *Charging Data Request [Initial]* : sur 3 requêtes, une ne reçoit jamais de réponse, la SMF expire au bout de 10 s et la session PDU de cet UE échoue (`PS-ACTIVE-PENDING`). Une fois bloquée, la CHF ne répond plus à aucune requête et il faut la redémarrer. Les UEs sont donc lancés avec l'option `-t 2000` (`nr-ue -n 3 -t 2000`), qui espace leurs démarrages de 2 secondes. C'est aussi plus réaliste que des terminaux qui s'allument tous au même instant.

## Provisioning des abonnés (MongoDB)

Un UE ne peut s'enregistrer que si son profil existe dans l'UDR. La WebConsole free5GC écrit ce profil dans MongoDB (base `free5gc`), dans plusieurs collections :

- `subscriptionData.authenticationData.authenticationSubscription` : K, OPc, SQN, méthode 5G_AKA ;
- `subscriptionData.provisionedData.amData` : slices autorisées, UE-AMBR, MSISDN ;
- `subscriptionData.provisionedData.smData` : DNN, type de session, Session-AMBR, 5QI ;
- `policyData.ues.amData` / `smData` : données de politique pour la PCF.

Le provisioning a été automatisé par le script `01-provision-subscribers.sh`. Il s'authentifie sur l'API REST de la WebConsole (`POST /api/login`, jeton JWT), puis crée chaque abonné à partir du modèle `config/subscriber-template.json` (`POST /api/subscriber/{imsi}/{plmn}`).

> **Bug relevé.** L'appel de création en lot (`/api/subscriber/{imsi}/{plmn}/{N}`) de la WebConsole v4.3.0 incrémente un compteur MSISDN mais réutilise la même chaîne, ce qui provoque l'erreur `duplicate gpsi` dès le 2ᵉ abonné. Le script crée donc chaque abonné par un appel séparé.

![WebConsole : abonnés provisionnés (PLMN 20893)](docs/screenshots/04-webui-subscribers.png){width=72%}

## Enregistrement des UEs

Au démarrage, le gNB établit l'association SCTP avec l'AMF puis réalise le **NG Setup**. Chaque UE effectue ensuite la séquence complète, visible dans ses journaux :

![Journaux UERANSIM : NG Setup, Registration, 5G-AKA, Security Mode, session PDU, interface TUN](docs/screenshots/t-05-ue-logs.png){width=92%}

Plusieurs lignes méritent d'être relevées :

- `Received SQN [00000000002B]` : l'UE vérifie le numéro de séquence contenu dans l'AUTN (protection contre le rejeu). L'UDR l'incrémente à chaque authentification ;
- `Selected integrity[2] ciphering[0]` : le *Security Mode Command* impose **NIA2** et **NEA0**, conformément à la configuration de l'AMF ;
- `TUN interface[uesimtun2, 10.60.0.3] is up` : l'adresse IP allouée par la SMF dans le pool de la slice 1-010203. L'UE n°1 démarre en dernier à cause de l'option `-t`, il reçoit donc la 3ᵉ interface.

L'état de l'UE est confirmé par `nr-cli` : `RM-REGISTERED`, `CM-CONNECTED` et une session PDU `PS-ACTIVE` avec Session-AMBR 200/100 Mbit/s. Le gNB voit bien les 3 UEs.

![nr-cli : état de l'UE, de sa session PDU et liste des UEs côté gNB](docs/screenshots/t-07-nr-cli.png){width=62%}

La WebConsole confirme côté cœur de réseau que les trois UEs sont connectés (informations obtenues auprès de l'AMF) :

![WebConsole : UEs enregistrés auprès de l'AMF](docs/screenshots/03-webui-registered-ues.png){width=66%}

# Étape 3 : tests, génération de trafic et analyse Wireshark

## Tests de connectivité de bout en bout

Le script `02-test-connectivity.sh` vérifie automatiquement toute la chaîne :

![Résultat des tests de bout en bout](docs/screenshots/t-06-tests.png){width=70%}

| Test | Chemin | Résultat |
|---|---|---|
| Ping vers le serveur DN (10.100.200.200) | UE → gNB → GTP-U → UPF → N6 | 3/3, **0 % de perte**, RTT moyen ≈ 1,2 à 1,6 ms |
| Ping vers Internet (8.8.8.8) | … → UPF → NAT → Internet | 3/3, **0 % de perte**, RTT ≈ 50 ms |
| HTTP vers le DN | `curl --interface uesimtun0` | page reçue |
| HTTP vers google.com | tunnel + DNS 8.8.8.8 | **HTTP 200** en 0,33 s |
| Débit TCP (iperf3, 10 s) | UE → DN | **≈ 210 Mbit/s** |

Le débit observé dépasse la Session-AMBR montante de 200 Mbit/s de l'abonné. Cette limite est signalée à l'UPF dans une QER (*MBR UL 200000 kbit/s*, voir l'analyse PFCP plus bas), mais l'UPF ne l'applique pas strictement : dans gtp5g, la limitation de débit est une fonctionnalité optionnelle, désactivée par défaut. Le chiffre mesure donc surtout la capacité du plan usager gtp5g dans la VM WSL2 (le gNB UERANSIM, en espace utilisateur, est le facteur limitant).

> **Problème résolu : la saturation par les rapports d'usage.** Avec la configuration de la SMF fournie par free5gc-compose (`urrThreshold: 1000`), l'UPF doit envoyer un *PFCP Session Report* à la SMF **à chaque kilo-octet transféré**. Au premier test iperf, des milliers de rapports par seconde ont saturé la SMF. Le trafic s'est bloqué, puis même les pings ont échoué. Le seuil a été porté à 100 Mo (`urrThreshold: 100000000`, `urrPeriod: 60`), ce qui a permis d'atteindre plus de 200 Mbit/s de manière stable.

## Scénario de capture

Le script `03-capture-scenario.sh` lance `tcpdump` sur le bridge `br-free5gc` (dans l'espace réseau de la VM Docker), puis déroule le scénario suivant :

1. démarrage des 3 UEs : enregistrement + session PDU ;
2. trafic : ping vers le DN et Internet, HTTP, iperf3 pendant 3 s ;
3. désenregistrement du 3ᵉ UE (`deregister switch-off`).

La capture `captures/scenario-5g-complet.pcap` (7 914 trames) s'ouvre dans Wireshark. Le script `05-analyse-pcap.sh` produit automatiquement les statistiques présentées ci-dessous. Deux réglages sont indispensables :

- *Decode As* `TCP 8000 → HTTP2`, car les SBI sont en HTTP/2 sans TLS (h2c) ;
- la préférence NAS-5GS `null_decipher`, pour lire les messages protégés par NEA0.

| Protocole | Trames | Interface | Rôle |
|---|---|---|---|
| NGAP / SCTP | 45 | N2 | signalisation gNB ↔ AMF, transporte le NAS (N1) |
| HTTP/2 (+ JSON, multipart) | 1 074 | SBI | 127 requêtes entre NF |
| PFCP | 28 | N4 | règles de session SMF → UPF |
| GTP-U | 2 515 | N3 | trafic utilisateur encapsulé |

## Procédure d'enregistrement (NGAP / NAS-5GS)

![Wireshark : flux NGAP et PFCP de l'enregistrement et de l'établissement de la session PDU](docs/screenshots/08-wireshark-registration.png)

Extrait de la séquence relevée pour l'UE n°1 (temps en secondes depuis le début de la capture) :

| t (s) | Sens | Message | Commentaire |
|---|---|---|---|
| 3,663 | gNB → AMF | InitialUEMessage, **Registration request** | SUCI (identité masquée), cause *mo-Signalling* |
| 3,708 | AMF → gNB | DownlinkNASTransport, **Authentication request** | RAND + AUTN (5G-AKA) |
| 3,710 | gNB → AMF | UplinkNASTransport, **Authentication response** | RES\* calculé par l'UE |
| 3,731 | AMF → gNB | **Security mode command** | choix NIA2 / NEA0 |
| 3,733 | gNB → AMF | **Security mode complete** + Registration request | message initial complet, désormais protégé |
| 3,752 | AMF → gNB | **InitialContextSetupRequest** + **Registration accept** | contexte UE créé dans le gNB, 5G-GUTI attribué |
| 3,956 | gNB → AMF | Registration complete + **PDU session establishment request** | |
| 4,147 | SMF → UPF | **PFCP Session Establishment Request** | voir analyse N4 |
| 4,160 | AMF → gNB | **PDUSessionResourceSetupRequest** + PDU session establishment accept | tunnel N3 + adresse IP |
| 4,161 | gNB → AMF | PDUSessionResourceSetupResponse | TEID descendant du gNB |
| 4,168 | SMF → UPF | **PFCP Session Modification Request** | ajout du TEID gNB (FAR descendante) |
| 28,775 | gNB → AMF | **Deregistration request** (UE originating) | UE n°3 éteint |
| 28,821 | SMF → UPF | PFCP Session Deletion Request | suppression des règles |
| 28,872 | AMF → gNB | UEContextReleaseCommand [*Nas=deregister*] | |

**L'enregistrement complet d'un UE prend environ 90 ms** (de 3,663 à 3,752 s), et l'établissement de la session PDU environ 210 ms. Le message *Authentication request* décodé montre les paramètres du défi 5G-AKA :

![NAS 5GS : Authentication Request, avec RAND et AUTN = (SQN ⊕ AK) ‖ AMF ‖ MAC](docs/screenshots/t-12-nas-auth.png){width=78%}

L'AUTN se décompose en `SQN ⊕ AK` (6 octets), le champ **AMF = 8000**, identique à celui configuré dans l'abonné et dans l'UE, et le **MAC** (8 octets). L'UE recalcule le MAC avec sa clé K. S'il correspond, le réseau est authentifié, et l'UE renvoie RES\*.

Le message *PDU session establishment accept* contient tous les paramètres de la session :

![NAS 5GS : PDU Session Establishment Accept et PDUSessionResourceSetupRequestTransfer (NGAP)](docs/screenshots/t-13-nas-pdu-accept.png){width=82%}

On y lit :

- le mode **SSC 1** ;
- le type **IPv4** et l'adresse **10.60.0.4** ;
- la règle QoS par défaut (DQR) ;
- la **Session-AMBR de 100 Mbit/s en descente et 200 Mbit/s en montée** ;
- le **5QI 9** ;
- la slice **SST 1 (eMBB)** ;
- le **DNN internet** et le **DNS 8.8.8.8**.

La partie NGAP donne au gNB l'adresse de l'UPF (**10.100.200.13**) et le TEID montant.

## Interfaces SBI (HTTP/2)

![Wireshark : requêtes SBI HTTP/2 entre fonctions réseau](docs/screenshots/11-wireshark-sbi.png)

Pour un seul UE, l'enregistrement et la session PDU déclenchent une trentaine d'appels SBI. On y voit la logique SBA, où chaque NF découvre son interlocuteur auprès du NRF avant de l'appeler :

1. `AMF → NRF  GET /nnrf-disc/v1/nf-instances?target-nf-type=AUSF` (découverte) ;
2. `AMF → AUSF POST /nausf-auth/v1/ue-authentications` ;
3. `AUSF → UDM POST /nudm-ueau/v1/suci-0-208-93-…/security-information/generate-auth-data` ;
4. `UDM → UDR GET /nudr-dr/v2/subscription-data/imsi-…/authentication-data/authentication-subscription` : lecture de K/OPc/SQN dans MongoDB ;
5. `UDM → UDR PATCH …/authentication-subscription` : incrémentation du SQN ;
6. `AMF → AUSF PUT …/5g-aka-confirmation` : vérification du RES\* ;
7. `AMF → PCF POST /npcf-am-policy-control/v1/policies` ;
8. `AMF → NSSF GET /nnssf-nsselection/v2/network-slice-information` : sélection de la slice ;
9. `AMF → SMF POST /nsmf-pdusession/v1/sm-contexts` : création du contexte de session ;
10. `SMF → UDM GET /nudm-sdm/v2/imsi-…/sm-data`, puis `SMF → PCF POST /npcf-smpolicycontrol/v1/sm-policies` ;
11. `SMF → CHF POST /nchf-convergedcharging/v3/chargingdata` (taxation) ;
12. `SMF → AMF POST /namf-comm/v1/ue-contexts/imsi-…/n1-n2-messages` : envoi du NAS/NGAP vers l'UE.

Voici la répartition des requêtes de toute la capture par service :

| Service SBI | Requêtes | | Service SBI | Requêtes |
|---|---|---|---|---|
| `nudr-dr` (UDR) | 37 | | `npcf-smpolicycontrol` | 7 |
| `nnrf-disc` (découverte) | 27 | | `nchf-convergedcharging` | 7 |
| `nsmf-pdusession` | 12 | | `nudm-ueau` / `nausf-auth` | 6 / 6 |
| `nudm-sdm` | 11 | | `nnssf-nsselection` | 3 |

L'**UDR est la fonction la plus sollicitée** : toutes les autres NF passent par elle pour lire ou écrire les données d'abonnement, de politique et de contexte.

## Interface N4 (PFCP)

![PFCP Session Establishment Request : règles PDR / FAR / QER / URR installées dans l'UPF](docs/screenshots/t-14-pfcp.png){width=72%}

La SMF installe dans l'UPF, en une seule requête, toutes les règles de la session :

| Règle | Contenu | Signification |
|---|---|---|
| **PDR 7** (montant) | Source *Access*, F-TEID `0x0e` @ 10.100.200.13, UE 10.60.0.4, *Outer Header Removal* GTP-U | reconnaît les paquets venant du gNB et retire l'en-tête GTP-U |
| **FAR 7** | FORW, destination *Core*, instance `internet` | envoie le paquet vers le DN (N6) |
| **PDR 8** (descendant) | Source *Core*, UE 10.60.0.4 | reconnaît les paquets destinés à l'UE |
| **FAR 8** | FORW, destination *Access* | à ce stade, le TEID du gNB est inconnu. Il est ajouté par le *Session Modification* qui suit |
| **QER 7** | Gate ouverte, **MBR UL 200 000 / DL 100 000 kbit/s** | Session-AMBR de l'abonné |
| **URR 1/2** | mesure de volume avec seuil | comptage pour la taxation (CHF) |

## Plan usager (GTP-U, interface N3)

![Wireshark : ping encapsulé dans GTP-U (filtre gtp && icmp)](docs/screenshots/10-wireshark-gtpu.png)

Chaque paquet de l'UE est **encapsulé** : `IP(gNB → UPF) / UDP 2152 / GTP-U (TEID) / IP(10.60.0.4 → DN)`. L'en-tête GTP-U porte le **TEID** qui identifie la session, ainsi qu'une extension *PDU Session Container* contenant le **QFI** (identifiant du flux QoS). L'analyse des tunnels de la capture donne :

| Sens | TEID | Paquets | Octets |
|---|---|---|---|
| gNB → UPF (UL, UE 10.60.0.4) | `0x0000000e` | 1 830 | 2,64 Mo (iperf3) |
| UPF → gNB (DL, UE 10.60.0.4) | `0x00000004` | 679 | 75 ko (ACK TCP) |
| gNB → UPF (UL, UE 10.60.0.5) | `0x00000012` | 3 | ping 8.8.8.8 |
| UPF → gNB (DL, UE 10.60.0.5) | `0x00000005` | 3 | réponses |

Le TEID montant `0x0e` est bien celui que la SMF avait annoncé dans le PDR 7. On vérifie ainsi la cohérence de bout en bout entre le plan de contrôle (PFCP) et le plan usager (GTP-U). Côté N6, le TTL des réponses passe de 64 à 63 (DN) ou 62 (Internet) : l'UPF se comporte comme un routeur.
