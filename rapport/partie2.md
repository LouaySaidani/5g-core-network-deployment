# Étape 1 : conception de l'architecture conteneurisée {.newpage}

## Vue d'ensemble

![Architecture déployée : cœur free5GC (SBA), RAN simulé, plan usager et supervision](docs/screenshots/00-architecture.png)

Toute l'infrastructure tourne sur un seul réseau Docker en mode *bridge*, `free5gc-privnet` (10.100.200.0/24), dont l'interface côté hôte s'appelle `br-free5gc`. Ce choix a deux avantages :

- tous les échanges entre fonctions (SBI, NGAP, PFCP, GTP-U) passent par un point unique, **où Wireshark peut tout capturer** ;
- chaque conteneur reçoit une **adresse IP fixe** et un **alias DNS** (`amf.free5gc.org`, etc.), ce qui rend les traces lisibles et les configurations stables.

## Plan d'adressage

| Conteneur | IP | Alias DNS | Ports / protocoles |
|---|---|---|---|
| nrf | 10.100.200.10 | nrf.free5gc.org | SBI 8000, métriques 9091 |
| amf | 10.100.200.11 | amf.free5gc.org | NGAP/SCTP 38412, SBI 8000, 9091 |
| smf | 10.100.200.12 | smf.free5gc.org | PFCP/UDP 8805, SBI 8000, 9091 |
| upf | 10.100.200.13 | upf.free5gc.org | GTP-U/UDP 2152, PFCP 8805 |
| ausf / udm / udr / pcf | .14 / .15 / .16 / .17 | xxx.free5gc.org | SBI 8000, 9091 |
| nssf / chf / nef | .18 / .19 / .20 | xxx.free5gc.org | SBI 8000 |
| webui | 10.100.200.21 | webui | HTTP 5000 (publié sur l'hôte) |
| mongodb | 10.100.200.30 | db | 27017 |
| prometheus / grafana / exporter | .50 / .51 / .53 | — | 9095 / 3001 / 9200 (hôte) |
| gnb | 10.100.200.100 | gnb.free5gc.org | NGAP, GTP-U, RLS UDP 4997 |
| ue | 10.100.200.101 | ue.free5gc.org | TUN `uesimtun0..N` |
| dn-server | 10.100.200.200 | dn.free5gc.org | HTTP 80, iperf3 5201-5204 |

Les UEs reçoivent leurs adresses de la SMF dans deux pools distincts, un par slice : `10.60.0.0/16` (S-NSSAI 1-010203) et `10.61.0.0/16` (S-NSSAI 1-112233).

## Le fichier docker-compose.yaml

Le déploiement est décrit de manière déclarative dans un seul fichier YAML. Voici les choix principaux :

- **Images officielles `free5gc/*:v4.3.0`**, avec une version fixée via le fichier `.env` (`FREE5GC_VERSION`) pour garantir la reproductibilité.
- **Une NF par conteneur** : c'est le principe des micro-services, et chaque NF peut être redémarrée, observée et mise à l'échelle indépendamment.
- **Configurations montées en volume** (`./config/free5gc/amfcfg.yaml:/free5gc/config/amfcfg.yaml`) : elles se modifient sans reconstruire les images.
- **`depends_on`** pour l'ordre de démarrage : MongoDB, puis NRF, puis les autres NF, et enfin le gNB après l'AMF, l'UPF et la SMF.
- **Capacités minimales** : seuls l'UPF, le gNB et les UEs reçoivent `NET_ADMIN` (création d'interfaces et de règles iptables). Les UEs reçoivent aussi `/dev/net/tun`.
- **Profil `ran-ue`** : le conteneur des UEs ne démarre qu'à la demande, une fois les abonnés provisionnés.

Extrait (UPF) :

```yaml
free5gc-upf:
  image: free5gc/upf:${FREE5GC_VERSION}
  command: bash -c "./upf-iptables.sh && ./upf -c ./config/upfcfg.yaml"
  cap_add: [NET_ADMIN]          # interface gtp5g + NAT iptables
  networks:
    privnet: {ipv4_address: 10.100.200.13, aliases: [upf.free5gc.org]}
```

## Configuration des fonctions principales

**AMF (`amfcfg.yaml`)**. L'AMF annonce son identité GUAMI (PLMN 208/93, AMF-ID `cafe00`), la zone de suivi supportée (TAC 1), les slices et le DNN. Les priorités de sécurité NAS sont **NIA2** pour l'intégrité et **NEA0** pour le chiffrement. Le chiffrement nul est volontaire dans ce projet : il permet à Wireshark de décoder l'intégralité des messages NAS après le *Security Mode Command*. En production, on utiliserait NEA1/NEA2.

```yaml
ngapIpList: [amf.free5gc.org]
ngapPort: 38412
servedGuamiList:
  - plmnId: { mcc: 208, mnc: 93 }
    amfId: cafe00
supportTaiList:
  - plmnId: { mcc: 208, mnc: 93 }
    tac: 000001
plmnSupportList:
  - plmnId: { mcc: 208, mnc: 93 }
    snssaiList: [ {sst: 1, sd: 010203}, {sst: 1, sd: 112233} ]
security:
  integrityOrder: [NIA2]
  cipheringOrder: [NEA0]
```

**SMF (`smfcfg.yaml`)**. La SMF décrit la topologie du plan usager : un nœud d'accès `gNB1` relié à un nœud `UPF`. Elle indique aussi, pour chaque slice, le DNN, le DNS et le pool d'adresses. C'est grâce à cette configuration qu'elle choisit l'UPF et l'adresse IP à chaque session PDU.

```yaml
userplaneInformation:
  upNodes:
    gNB1: { type: AN }
    UPF: { type: UPF, nodeID: upf.free5gc.org, sNssaiUpfInfos: [ {sNssai: {sst: 1, sd: 010203},
           dnnUpfInfoList: [ {dnn: internet, pools: [ {cidr: 10.60.0.0/16} ]} ]} ] }
  links: [ { A: gNB1, B: UPF } ]
```

**UPF (`upfcfg.yaml`)**. L'UPF écoute le PFCP, déclare son interface N3 et utilise le *forwarder* **gtp5g**. Le script `upf-iptables.sh` ajoute une règle `MASQUERADE` sur `eth0`, qui joue le rôle de l'interface N6 : les paquets des UEs (10.60.x.x) sont ainsi translatés vers Internet.

**Activation des métriques**. Dans chaque fichier de NF, le bloc `metrics` a été passé à `enable: true` (port 9091). C'est la base de l'étape de supervision.

## Le défi du plan usager : le module noyau gtp5g

L'UPF de free5GC ne traite pas les paquets en espace utilisateur. Il délègue l'encapsulation et la décapsulation GTP-U ainsi que l'application des règles PDR/FAR/QER au module noyau **gtp5g**, pour des raisons de performance. Or un conteneur partage le noyau de son hôte. Il faut donc que ce module soit chargé **dans le noyau qui exécute Docker**.

Le projet a été réalisé sous **Windows 11 avec Docker Desktop**, dont les conteneurs tournent dans la machine virtuelle WSL2. Son noyau (`6.18.58.1-microsoft-standard-WSL2`, très récent) est fourni par Microsoft sans en-têtes de compilation. Trois contraintes se cumulent :

| Contrainte | Conséquence | Solution |
|---|---|---|
| Pas de paquet `linux-headers` pour le noyau WSL2 | impossible de compiler un module directement | télécharger les **sources exactes** du noyau (tag `linux-msft-wsl-6.18.58.1`) et lancer `make modules_prepare` avec sa configuration (`/proc/config.gz`) |
| L'UPF free5GC v4.3.0 exige **0.9.3 ≤ gtp5g < 0.10.3** | la v0.10.3 est refusée (*version mismatch*) | utiliser **gtp5g v0.10.2** |
| gtp5g v0.10.2 **ne compile pas sur Linux 6.18** (champ `flowi4_tos` supprimé du noyau) | erreurs de compilation | appliquer le **correctif amont `a2a19e2`** de la v0.10.3 (*backport*), fourni dans `scripts/gtp5g-v0.10.2-linux-6.18.patch` |

Le tout est automatisé par `scripts/00-install-gtp5g.sh`. Le script lance un **conteneur `gcc:13` privilégié** : il prépare l'arbre du noyau, compile le module et le charge avec `insmod`. Comme tous les conteneurs partagent le noyau de la VM Docker, le module devient immédiatement disponible pour l'UPF.

Deux subtilités ont été résolues en chemin :

- **Pas de `Module.symvers`**, puisque le noyau n'est pas recompilé. Le noyau WSL2 a `CONFIG_MODULE_FORCE_LOAD=y` et accepte donc un module dépourvu de CRC de symboles (avertissement « *no symbol version* »).
- **La configuration doit être strictement identique à celle du noyau en cours.** Sans l'outil `pahole` (paquet `dwarves`), `olddefconfig` désactive `CONFIG_DEBUG_INFO_BTF_MODULES`, et la taille de `struct module` change. Le noyau refuse alors le module (« *.gnu.linkonce.this_module section size must match* »). Le script affiche donc un `diff` de configuration de contrôle.

> **Première tentative abandonnée.** La première approche consistait à recompiler entièrement le noyau WSL2 dans la distribution Ubuntu, pour obtenir `Module.symvers`. Elle a consommé plus de 6 Go et saturé la RAM de la VM (7,6 Go), puis **rempli le disque C:**. Le disque virtuel de Docker est alors passé en lecture seule (erreurs d'E/S ext4) et Docker Desktop a planté. Il a fallu libérer de l'espace, redémarrer WSL et retélécharger deux images corrompues. La méthode `modules_prepare` finale ne demande qu'environ 2 Go temporaires et une minute de compilation.

Sur une machine Ubuntu native, il suffit d'installer `linux-headers-$(uname -r)`, puis de lancer `make && sudo make install` dans les sources de gtp5g.
