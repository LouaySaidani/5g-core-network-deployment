# Étape 4 : supervision avec Prometheus et Grafana

## Architecture de supervision

La supervision repose sur trois sources de métriques, toutes collectées par **Prometheus** toutes les 5 secondes et affichées dans **Grafana** :

| Source | Port | Métriques principales |
|---|---|---|
| **Métriques natives des NF free5GC** (`metrics.enable: true`) | 9091 | `free5gc_amf_business_ue_connectivity`, `..._ue_cm_gmm_state_count`, `..._active_pdu_session_current_count`, `free5gc_ngap_msg_received_total{name}`, `free5gc_nas_msg_received_total{name}`, `free5gc_sbi_inbound_request_total{nf_type,path,status_code}`, histogrammes `free5gc_sbi_*_request_duration_seconds` |
| **Exporter Go développé pour ce projet** (`exporter/main.go`) | 9200 | `free5gc_subscribers_total`, `free5gc_nf_registered{nf_type,status}`, `free5gc_nf_sbi_up{nf}`, `free5gc_nf_sbi_latency_seconds{nf}`, `free5gc_container_{cpu_seconds_total, memory_bytes, network_rx/tx_bytes_total}{container}` |
| **Prometheus lui-même** | 9090 | santé de la collecte |

Le fichier `monitoring/prometheus/prometheus.yml` déclare ces cibles et ajoute un label lisible `nf` (`amf.free5gc.org:9091` devient `amf`). Grafana est **entièrement provisionné par fichiers**, de sorte qu'aucun clic n'est nécessaire au démarrage :

- la source de données Prometheus : `monitoring/grafana/provisioning/datasources/` ;
- les deux tableaux de bord JSON, générés par `generate_dashboards.py` : `monitoring/grafana/dashboards/`.

## L'exporter Prometheus écrit en Go

free5GC est écrit en Go. Nous avons donc développé dans ce langage un petit exporter (environ 350 lignes) pour couvrir ce que les métriques natives n'offrent pas :

1. **Données « métier » lues dans MongoDB** (driver officiel `mongo-driver/v2`) :
   - le nombre d'abonnés provisionnés (collection `authenticationSubscription`) ;
   - le nombre de NF enregistrées auprès du NRF par type et par statut, par agrégation `$group` sur la collection `NfProfile`. Cette lecture directe était nécessaire, car l'API du NRF est protégée par OAuth2.
2. **Santé des interfaces SBI** : ouverture d'une connexion TCP vers le port 8000 de chaque NF, en parallèle (goroutines), pour mesurer disponibilité et latence.
3. **Ressources des conteneurs** via l'**API Docker Engine** sur le socket Unix (`/containers/json`, puis `/containers/{id}/stats?one-shot=true`) : CPU cumulé, mémoire et octets reçus/émis de chaque conteneur du projet. Ce module remplace cAdvisor, qui ne fonctionne pas avec le *containerd image store* de Docker Desktop.

Extrait du code : le collecteur implémente l'interface `prometheus.Collector`, et les valeurs sont donc calculées **à chaque scrape**, en parallèle :

```go
func (c *collector) Collect(ch chan<- prometheus.Metric) {
    start := time.Now()
    ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
    defer cancel()
    var wg sync.WaitGroup
    wg.Add(3)
    go func() { defer wg.Done(); c.collectMongo(ctx, ch) }()      // abonnes + profils NRF
    go func() { defer wg.Done(); c.collectSBI(ch) }()             // sondes TCP SBI
    go func() { defer wg.Done(); c.collectContainers(ctx, ch) }() // API Docker
    wg.Wait()
    ch <- prometheus.MustNewConstMetric(c.scrapeDur, prometheus.GaugeValue,
        time.Since(start).Seconds())
}
```

L'image est construite en deux étapes (`golang:1.26-alpine`, puis `distroless/static`) et pèse **23 Mo**.

## Tableaux de bord Grafana

**Tableau 1 : « 5G Core - Vue d'ensemble »** (18 panneaux). Il donne l'état du réseau en un coup d'œil :

- indicateurs : UEs enregistrés, UEs en CM-CONNECTED, sessions PDU actives, abonnés provisionnés, NF enregistrées au NRF, disponibilité SBI en % ;
- disponibilité SBI de chaque NF dans le temps (*state timeline* UP/DOWN), profils NF par type et latence de connexion SBI ;
- signalisation : courbes des UEs et sessions, messages **NGAP** et **NAS** reçus par seconde par type, requêtes SBI par NF, **latence SBI p95** par service (calculée sur les histogrammes), tableau des requêtes par code HTTP.

**Tableau 2 : « 5G - Ressources et plan usager »** (12 panneaux) :

- débit entrant et sortant de l'UPF, débit du gNB et du serveur DN ;
- CPU et mémoire du cœur 5G, CPU, mémoire et trafic de chaque conteneur.

Exemples de requêtes PromQL utilisées :

```promql
# Messages NAS recus par l'AMF, par type, en messages/s
sum by (name) (rate(free5gc_nas_msg_received_total[1m]))
# Latence p95 des appels SBI sortants, par service cible
histogram_quantile(0.95, sum by (le, target_service_name)
  (rate(free5gc_sbi_outbound_request_duration_seconds_bucket[2m])))
# Debit traversant l'UPF en bit/s
rate(free5gc_container_network_rx_bytes_total{container="upf"}[30s]) * 8
```

## Test de charge et observations

Le script `04-load-test.sh` provisionne 10 abonnés supplémentaires (IMSI …011 à …020), puis enchaîne **3 vagues** composées chacune de :

1. l'enregistrement de 10 UEs (`nr-ue -n 10 -t 1500`) ;
2. 4 flux iperf3 de 20 s en parallèle (40 Mbit/s chacun) et des pings depuis chaque UE ;
3. le désenregistrement de tous les UEs.

Les 3 vagues ont abouti avec **10 sessions PDU sur 10**.

![Tableau de bord « 5G Core - Vue d'ensemble » pendant le test de charge (20 dernières minutes)](docs/screenshots/20-grafana-overview.png)

Observations sur le tableau de bord du cœur :

- **Signalisation** : chaque vague produit un pic visible de messages NGAP (`InitialUEMessage`, `InitialContextSetupResponse`, `UplinkNASTransport`, jusqu'à environ 2,3 messages/s) et NAS (`RegistrationRequest`, `AuthenticationResponse`, `SecurityModeComplete`, `ULNASTransport`, `DeregistrationRequest`).
- **Sessions** : la courbe des sessions PDU (compteur de l'AMF) monte jusqu'à **14** pendant chaque vague (UEs permanents + 10 UEs de la vague), puis redescend après les désenregistrements.
- **SBI** : l'**UDR** (≈ 6 req/s en pointe) et le **NRF** (≈ 5 req/s) sont les NF les plus sollicitées, ce qui confirme l'analyse Wireshark. Le tableau des codes HTTP ne montre que des réponses 2xx : aucune erreur SBI pendant la charge.
- **Latence** : le p95 des appels SBI sortants se situe le plus souvent entre 10 et 50 ms. La valeur de 50 ms est un plafond de mesure : c'est le plus grand seuil d'histogramme défini par free5GC (5, 10, 20, 25, 50 ms), et des buckets plus fins seraient nécessaires pour mesurer au-delà. La latence de connexion TCP aux SBI reste sous 25 ms.
- **Disponibilité** : 100 % des SBI sont UP. Les courtes bandes rouges (chf, webui) correspondent aux redémarrages volontaires effectués pendant la mise au point.
- **NRF** : le compteur « NF enregistrées » (19) dépasse le nombre de NF (11). Après chaque redémarrage, une NF se réenregistre avec un **nouvel identifiant d'instance**, et le NRF de free5GC conserve l'ancien profil en base. C'est une limite à connaître si l'on veut superviser le NRF : il faudrait filtrer sur le *heartbeat*.

![Tableau de bord « 5G - Ressources et plan usager » pendant le test de charge](docs/screenshots/21-grafana-resources.png)

Observations sur le tableau de bord des ressources :

- **Plan usager** : le débit traversant l'UPF atteint **≈ 135 Mbit/s** pendant les vagues (moyenne sur 30 s de 4 flux iperf3), avec des courbes « reçu » et « émis » superposées. L'UPF route autant qu'il reçoit : il décapsule le GTP-U vers le DN et réencapsule les réponses vers le gNB.
- **CPU** : le **gNB UERANSIM** est le conteneur le plus chargé (jusqu'à 54 % d'un cœur), car il traite le plan usager en espace utilisateur. L'UPF reste très léger, puisque gtp5g travaille dans le noyau. Le serveur DN monte à 20 % (iperf3).
- **Mémoire** : le cœur 5G complet (11 NF + MongoDB) occupe environ **390 Mio**. Chaque NF en Go consomme entre 20 et 50 Mio, et MongoDB (172 Mio) est le plus gros consommateur.
