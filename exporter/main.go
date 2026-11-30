// free5gc-exporter : exporter Prometheus ecrit en Go pour superviser un coeur 5G free5GC.
//
// Il complete les metriques natives des NFs (port 9091) avec des indicateurs
// "metier" et de sante, calcules a chaque scrape Prometheus :
//
//   - free5gc_subscribers_total              nombre d'abonnes provisionnes (MongoDB/UDR)
//   - free5gc_nf_registered{nf_type,status}  NFs enregistrees aupres du NRF (profils NF)
//   - free5gc_nf_sbi_up{nf}                  1 si l'interface SBI (HTTP/2, TCP 8000) repond
//   - free5gc_nf_sbi_latency_seconds{nf}     temps d'etablissement TCP vers l'interface SBI
//   - free5gc_mongodb_up                     1 si MongoDB est joignable
//   - free5gc_exporter_scrape_duration_seconds
//
// et, si le socket Docker est monte, des metriques par conteneur (API Docker Engine) :
//
//   - free5gc_container_cpu_seconds_total{container}            temps CPU cumule
//   - free5gc_container_memory_bytes{container}                 memoire "working set"
//   - free5gc_container_network_{rx,tx}_bytes_total{container}  octets recus / emis
//
// Configuration par variables d'environnement :
//
//	MONGO_URI      (defaut mongodb://db:27017)
//	MONGO_DB       (defaut free5gc)
//	LISTEN_ADDR    (defaut :9200)
//	SBI_TARGETS    (defaut "nrf=nrf.free5gc.org:8000,amf=amf.free5gc.org:8000,...")
//	DOCKER_SOCK    (defaut /var/run/docker.sock, ignore s'il est absent)
//	DOCKER_PROJECT (defaut core5g : projet Docker Compose a superviser)
package main

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/collectors"
	"github.com/prometheus/client_golang/prometheus/promhttp"
	"go.mongodb.org/mongo-driver/v2/bson"
	"go.mongodb.org/mongo-driver/v2/mongo"
	"go.mongodb.org/mongo-driver/v2/mongo/options"
)

const (
	namespace         = "free5gc"
	authSubCollection = "subscriptionData.authenticationData.authenticationSubscription"
	nfProfileColl     = "NfProfile"
)

var defaultTargets = "nrf=nrf.free5gc.org:8000,amf=amf.free5gc.org:8000,smf=smf.free5gc.org:8000," +
	"ausf=ausf.free5gc.org:8000,udm=udm.free5gc.org:8000,udr=udr.free5gc.org:8000," +
	"pcf=pcf.free5gc.org:8000,nssf=nssf.free5gc.org:8000,chf=chf.free5gc.org:8000," +
	"nef=nef.free5gc.org:8000,webui=webui:5000"

// collector implemente prometheus.Collector : les valeurs sont calculees a la demande.
type collector struct {
	client  *mongo.Client
	dbName  string
	targets map[string]string

	subscribers  *prometheus.Desc
	nfRegistered *prometheus.Desc
	sbiUp        *prometheus.Desc
	sbiLatency   *prometheus.Desc
	mongoUp      *prometheus.Desc
	scrapeDur    *prometheus.Desc

	docker  *http.Client // client HTTP sur le socket Unix Docker (nil si absent)
	project string
	ctrCPU  *prometheus.Desc
	ctrMem  *prometheus.Desc
	ctrRx   *prometheus.Desc
	ctrTx   *prometheus.Desc
}

func newCollector(client *mongo.Client, dbName string, targets map[string]string,
	docker *http.Client, project string) *collector {
	ctr := []string{"container"}
	return &collector{
		client:  client,
		dbName:  dbName,
		targets: targets,
		docker:  docker,
		project: project,
		ctrCPU: prometheus.NewDesc(namespace+"_container_cpu_seconds_total",
			"Temps CPU cumule consomme par le conteneur.", ctr, nil),
		ctrMem: prometheus.NewDesc(namespace+"_container_memory_bytes",
			"Memoire utilisee par le conteneur (usage - cache inactif).", ctr, nil),
		ctrRx: prometheus.NewDesc(namespace+"_container_network_rx_bytes_total",
			"Octets recus sur les interfaces du conteneur.", ctr, nil),
		ctrTx: prometheus.NewDesc(namespace+"_container_network_tx_bytes_total",
			"Octets emis sur les interfaces du conteneur.", ctr, nil),
		subscribers: prometheus.NewDesc(namespace+"_subscribers_total",
			"Nombre d'abonnes provisionnes dans l'UDR (MongoDB).", nil, nil),
		nfRegistered: prometheus.NewDesc(namespace+"_nf_registered",
			"Nombre de profils NF enregistres aupres du NRF.", []string{"nf_type", "status"}, nil),
		sbiUp: prometheus.NewDesc(namespace+"_nf_sbi_up",
			"1 si l'interface SBI de la NF accepte les connexions TCP.", []string{"nf"}, nil),
		sbiLatency: prometheus.NewDesc(namespace+"_nf_sbi_latency_seconds",
			"Temps d'etablissement de la connexion TCP vers l'interface SBI.", []string{"nf"}, nil),
		mongoUp: prometheus.NewDesc(namespace+"_mongodb_up",
			"1 si MongoDB repond au ping.", nil, nil),
		scrapeDur: prometheus.NewDesc(namespace+"_exporter_scrape_duration_seconds",
			"Duree de la collecte des metriques.", nil, nil),
	}
}

func (c *collector) Describe(ch chan<- *prometheus.Desc) {
	ch <- c.subscribers
	ch <- c.nfRegistered
	ch <- c.sbiUp
	ch <- c.sbiLatency
	ch <- c.mongoUp
	ch <- c.scrapeDur
	ch <- c.ctrCPU
	ch <- c.ctrMem
	ch <- c.ctrRx
	ch <- c.ctrTx
}

func (c *collector) Collect(ch chan<- prometheus.Metric) {
	start := time.Now()
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()

	var wg sync.WaitGroup
	wg.Add(3)
	go func() { defer wg.Done(); c.collectMongo(ctx, ch) }()
	go func() { defer wg.Done(); c.collectSBI(ch) }()
	go func() { defer wg.Done(); c.collectContainers(ctx, ch) }()
	wg.Wait()

	ch <- prometheus.MustNewConstMetric(c.scrapeDur, prometheus.GaugeValue, time.Since(start).Seconds())
}

// collectMongo lit l'etat du coeur directement dans la base partagee par le NRF et l'UDR.
func (c *collector) collectMongo(ctx context.Context, ch chan<- prometheus.Metric) {
	if err := c.client.Ping(ctx, nil); err != nil {
		log.Printf("mongodb ping: %v", err)
		ch <- prometheus.MustNewConstMetric(c.mongoUp, prometheus.GaugeValue, 0)
		return
	}
	ch <- prometheus.MustNewConstMetric(c.mongoUp, prometheus.GaugeValue, 1)
	db := c.client.Database(c.dbName)

	if n, err := db.Collection(authSubCollection).CountDocuments(ctx, bson.D{}); err == nil {
		ch <- prometheus.MustNewConstMetric(c.subscribers, prometheus.GaugeValue, float64(n))
	} else {
		log.Printf("count subscribers: %v", err)
	}

	// Agregation : nombre de profils NF par (type, statut)
	pipeline := mongo.Pipeline{
		{{Key: "$group", Value: bson.D{
			{Key: "_id", Value: bson.D{{Key: "t", Value: "$nfType"}, {Key: "s", Value: "$nfStatus"}}},
			{Key: "n", Value: bson.D{{Key: "$sum", Value: 1}}},
		}}},
	}
	cur, err := db.Collection(nfProfileColl).Aggregate(ctx, pipeline)
	if err != nil {
		log.Printf("aggregate nf profiles: %v", err)
		return
	}
	defer cur.Close(ctx)
	for cur.Next(ctx) {
		var row struct {
			ID struct {
				T string `bson:"t"`
				S string `bson:"s"`
			} `bson:"_id"`
			N int64 `bson:"n"`
		}
		if err := cur.Decode(&row); err != nil {
			continue
		}
		ch <- prometheus.MustNewConstMetric(c.nfRegistered, prometheus.GaugeValue,
			float64(row.N), row.ID.T, row.ID.S)
	}
}

// collectSBI sonde en parallele l'interface SBI de chaque NF.
func (c *collector) collectSBI(ch chan<- prometheus.Metric) {
	var wg sync.WaitGroup
	for nf, addr := range c.targets {
		wg.Add(1)
		go func(nf, addr string) {
			defer wg.Done()
			t0 := time.Now()
			conn, err := net.DialTimeout("tcp", addr, 2*time.Second)
			if err != nil {
				ch <- prometheus.MustNewConstMetric(c.sbiUp, prometheus.GaugeValue, 0, nf)
				return
			}
			lat := time.Since(t0).Seconds()
			_ = conn.Close()
			ch <- prometheus.MustNewConstMetric(c.sbiUp, prometheus.GaugeValue, 1, nf)
			ch <- prometheus.MustNewConstMetric(c.sbiLatency, prometheus.GaugeValue, lat, nf)
		}(nf, addr)
	}
	wg.Wait()
}

// ---------------------------------------------------------------- Docker Engine API

type dockerContainer struct {
	ID    string   `json:"Id"`
	Names []string `json:"Names"`
}

type dockerStats struct {
	CPUStats struct {
		CPUUsage struct {
			TotalUsage uint64 `json:"total_usage"` // nanosecondes
		} `json:"cpu_usage"`
	} `json:"cpu_stats"`
	MemoryStats struct {
		Usage uint64            `json:"usage"`
		Stats map[string]uint64 `json:"stats"`
	} `json:"memory_stats"`
	Networks map[string]struct {
		RxBytes uint64 `json:"rx_bytes"`
		TxBytes uint64 `json:"tx_bytes"`
	} `json:"networks"`
}

func (c *collector) dockerGet(ctx context.Context, path string, out any) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://docker"+path, nil)
	if err != nil {
		return err
	}
	resp, err := c.docker.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("docker %s: HTTP %d", path, resp.StatusCode)
	}
	return json.NewDecoder(resp.Body).Decode(out)
}

// collectContainers interroge /containers/json puis /containers/{id}/stats (one-shot)
// pour chaque conteneur du projet Docker Compose.
func (c *collector) collectContainers(ctx context.Context, ch chan<- prometheus.Metric) {
	if c.docker == nil {
		return
	}
	filter := url.QueryEscape(fmt.Sprintf(`{"label":["com.docker.compose.project=%s"]}`, c.project))
	var list []dockerContainer
	if err := c.dockerGet(ctx, "/containers/json?filters="+filter, &list); err != nil {
		log.Printf("docker list: %v", err)
		return
	}
	var wg sync.WaitGroup
	for _, ctr := range list {
		if len(ctr.Names) == 0 {
			continue
		}
		wg.Add(1)
		go func(id, name string) {
			defer wg.Done()
			var s dockerStats
			if err := c.dockerGet(ctx, "/containers/"+id+"/stats?stream=false&one-shot=true", &s); err != nil {
				return
			}
			mem := s.MemoryStats.Usage
			if inactive, ok := s.MemoryStats.Stats["inactive_file"]; ok && inactive < mem {
				mem -= inactive
			}
			var rx, tx uint64
			for _, n := range s.Networks {
				rx += n.RxBytes
				tx += n.TxBytes
			}
			ch <- prometheus.MustNewConstMetric(c.ctrCPU, prometheus.CounterValue,
				float64(s.CPUStats.CPUUsage.TotalUsage)/1e9, name)
			ch <- prometheus.MustNewConstMetric(c.ctrMem, prometheus.GaugeValue, float64(mem), name)
			ch <- prometheus.MustNewConstMetric(c.ctrRx, prometheus.CounterValue, float64(rx), name)
			ch <- prometheus.MustNewConstMetric(c.ctrTx, prometheus.CounterValue, float64(tx), name)
		}(ctr.ID, strings.TrimPrefix(ctr.Names[0], "/"))
	}
	wg.Wait()
}

func newDockerClient(sock string) *http.Client {
	if _, err := os.Stat(sock); err != nil {
		log.Printf("socket Docker %s absent : metriques conteneurs desactivees", sock)
		return nil
	}
	return &http.Client{
		Timeout: 3 * time.Second,
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, "unix", sock)
			},
		},
	}
}

func parseTargets(s string) map[string]string {
	out := map[string]string{}
	for _, kv := range strings.Split(s, ",") {
		if parts := strings.SplitN(strings.TrimSpace(kv), "=", 2); len(parts) == 2 {
			out[parts[0]] = parts[1]
		}
	}
	return out
}

func env(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

func main() {
	uri := env("MONGO_URI", "mongodb://db:27017")
	dbName := env("MONGO_DB", "free5gc")
	listen := env("LISTEN_ADDR", ":9200")
	targets := parseTargets(env("SBI_TARGETS", defaultTargets))

	client, err := mongo.Connect(options.Client().ApplyURI(uri).
		SetServerSelectionTimeout(3 * time.Second))
	if err != nil {
		log.Fatalf("mongo connect: %v", err)
	}

	names := make([]string, 0, len(targets))
	for k := range targets {
		names = append(names, k)
	}
	sort.Strings(names)
	log.Printf("free5gc-exporter : mongo=%s db=%s sbi=%v ecoute=%s", uri, dbName, names, listen)

	reg := prometheus.NewRegistry()
	docker := newDockerClient(env("DOCKER_SOCK", "/var/run/docker.sock"))
	reg.MustRegister(newCollector(client, dbName, targets, docker, env("DOCKER_PROJECT", "core5g")),
		collectors.NewGoCollector(), collectors.NewProcessCollector(collectors.ProcessCollectorOpts{}))

	http.Handle("/metrics", promhttp.HandlerFor(reg, promhttp.HandlerOpts{}))
	http.HandleFunc("/", func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte("free5gc-exporter - voir /metrics\n"))
	})
	log.Fatal(http.ListenAndServe(listen, nil))
}
