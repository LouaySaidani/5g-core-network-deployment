"""Genere les tableaux de bord Grafana (JSON) du reseau 5G.

Usage : python monitoring/grafana/generate_dashboards.py
Les fichiers sont ecrits dans monitoring/grafana/dashboards/ et charges
automatiquement par Grafana (provisioning).
"""
import json
import pathlib

OUT = pathlib.Path(__file__).parent / "dashboards"
DS = {"type": "prometheus", "uid": "prometheus"}
_id = 0


def nid():
    global _id
    _id += 1
    return _id


def target(expr, legend="", ref="A", instant=False, fmt=None):
    t = {"datasource": DS, "expr": expr, "legendFormat": legend, "refId": ref}
    if instant:
        t["instant"] = True
        t["range"] = False
    if fmt:
        t["format"] = fmt
    return t


def stat(title, expr, x, y, w=4, h=4, unit="none", color="blue", thresholds=None, desc=""):
    steps = thresholds or [{"color": color, "value": None}]
    return {
        "id": nid(), "type": "stat", "title": title, "description": desc,
        "gridPos": {"x": x, "y": y, "w": w, "h": h}, "datasource": DS,
        "targets": [target(expr)],
        "fieldConfig": {"defaults": {"unit": unit, "decimals": 0 if unit == "none" else None,
                                     "thresholds": {"mode": "absolute", "steps": steps},
                                     "color": {"mode": "thresholds"}}, "overrides": []},
        "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False},
                    "colorMode": "background", "graphMode": "area", "textMode": "value",
                    "justifyMode": "center", "orientation": "auto"},
    }


def ts(title, targets, x, y, w=12, h=8, unit="short", stack=False, desc="", fill=10):
    return {
        "id": nid(), "type": "timeseries", "title": title, "description": desc,
        "gridPos": {"x": x, "y": y, "w": w, "h": h}, "datasource": DS, "targets": targets,
        "fieldConfig": {"defaults": {"unit": unit, "custom": {
            "drawStyle": "line", "lineWidth": 2, "fillOpacity": fill, "showPoints": "never",
            "lineInterpolation": "smooth",
            "stacking": {"mode": "normal" if stack else "none", "group": "A"}}},
            "overrides": []},
        "options": {"legend": {"displayMode": "table", "placement": "right",
                               "calcs": ["lastNotNull", "max"]},
                    "tooltip": {"mode": "multi", "sort": "desc"}},
    }


def row(title, y):
    return {"id": nid(), "type": "row", "title": title, "collapsed": False,
            "gridPos": {"x": 0, "y": y, "w": 24, "h": 1}, "panels": []}


def dashboard(uid, title, panels, desc):
    return {
        "uid": uid, "title": title, "description": desc, "editable": True,
        "tags": ["5G", "free5GC", "monitoring"], "timezone": "browser", "schemaVersion": 41,
        "refresh": "5s", "time": {"from": "now-30m", "to": "now"},
        "templating": {"list": []}, "annotations": {"list": []}, "panels": panels,
        "links": [{"title": "Autres tableaux", "type": "dashboards", "tags": ["5G"], "asDropdown": True}],
    }


# =========================================================== Tableau 1 : vue d'ensemble
G, R, O = "green", "red", "orange"
p = [row("Etat global du reseau 5G", 0)]
p += [
    stat("UE enregistres (RM-REGISTERED)",
         'sum(free5gc_amf_business_ue_connectivity{access_type="3GPP_ACCESS"}) or vector(0)', 0, 1,
         color="blue", desc="UEs ayant un contexte enregistre aupres de l'AMF (acces 3GPP)."),
    stat("UE connectes (CM-CONNECTED)",
         'sum(free5gc_amf_business_ue_cm_gmm_state_count{access_type="3GPP_ACCESS",state="cm-connected"}) or vector(0)',
         4, 1, color="purple"),
    stat("Sessions PDU actives",
         "sum(free5gc_amf_business_active_pdu_session_current_count) or vector(0)", 8, 1, color="green"),
    stat("Abonnes provisionnes (UDR)", "free5gc_subscribers_total", 12, 1, color="semi-dark-blue",
         desc="Compte les documents authenticationSubscription dans MongoDB (exporter Go)."),
    stat("NF enregistrees au NRF", 'sum(free5gc_nf_registered{status="REGISTERED"})', 16, 1,
         color="dark-blue"),
    stat("Disponibilite SBI", "100 * avg(free5gc_nf_sbi_up)", 20, 1, unit="percent",
         thresholds=[{"color": R, "value": None}, {"color": O, "value": 80}, {"color": G, "value": 100}],
         desc="Pourcentage des interfaces SBI (TCP 8000) qui repondent."),
]
p.append(row("Sante des fonctions reseau", 5))
p.append({
    "id": nid(), "type": "state-timeline", "title": "Disponibilite de l'interface SBI par NF",
    "gridPos": {"x": 0, "y": 6, "w": 12, "h": 9}, "datasource": DS,
    "targets": [target("max by (nf) (free5gc_nf_sbi_up)", "{{nf}}")],
    "fieldConfig": {"defaults": {
        "mappings": [{"type": "value", "options": {
            "0": {"text": "DOWN", "color": R, "index": 0},
            "1": {"text": "UP", "color": G, "index": 1}}}],
        "thresholds": {"mode": "absolute", "steps": [{"color": R, "value": None}, {"color": G, "value": 1}]},
        "color": {"mode": "thresholds"}}, "overrides": []},
    "options": {"showValue": "never", "rowHeight": 0.8, "mergeValues": True,
                "legend": {"showLegend": False}},
})
p.append({
    "id": nid(), "type": "bargauge", "title": "Profils NF enregistres au NRF (par type)",
    "gridPos": {"x": 12, "y": 6, "w": 6, "h": 9}, "datasource": DS,
    "targets": [target('sum by (nf_type) (free5gc_nf_registered{status="REGISTERED"})', "{{nf_type}}",
                       instant=True)],
    "fieldConfig": {"defaults": {"min": 0, "max": 2, "decimals": 0,
                                 "color": {"mode": "fixed", "fixedColor": "blue"}}, "overrides": []},
    "options": {"orientation": "horizontal", "displayMode": "basic", "showUnfilled": True,
                "reduceOptions": {"calcs": ["lastNotNull"], "values": False}},
})
p.append(ts("Latence de connexion SBI (TCP)",
            [target("free5gc_nf_sbi_latency_seconds", "{{nf}}")], 18, 6, w=6, h=9, unit="s",
            fill=0))
p[-1]["options"]["legend"] = {"displayMode": "list", "placement": "bottom"}

p.append(row("Signalisation (plan de controle)", 15))
p.append(ts("UE enregistres et sessions PDU", [
    target('sum(free5gc_amf_business_ue_connectivity{access_type="3GPP_ACCESS"})', "UE enregistres", "A"),
    target('sum(free5gc_amf_business_ue_cm_gmm_state_count{state="cm-connected"})', "UE CM-CONNECTED", "B"),
    target("sum(free5gc_amf_business_active_pdu_session_current_count)", "Sessions PDU", "C"),
], 0, 16, unit="none"))
p.append(ts("Messages NGAP recus par l'AMF (msg/s)", [
    target("sum by (name) (rate(free5gc_ngap_msg_received_total[1m]))", "{{name}}")], 12, 16,
    unit="reqps", stack=True))
p.append(ts("Messages NAS-5GS recus par l'AMF (msg/s)", [
    target("sum by (name) (rate(free5gc_nas_msg_received_total[1m]))", "{{name}}")], 0, 24,
    unit="reqps", stack=True))
p.append(ts("Requetes SBI entrantes par NF (req/s)", [
    target("sum by (nf_type) (rate(free5gc_sbi_inbound_request_total[1m]))", "{{nf_type}}")], 12, 24,
    unit="reqps", stack=True))
p.append(ts("Latence SBI sortante - p95 par service cible", [
    target("histogram_quantile(0.95, sum by (le, target_service_name) "
           "(rate(free5gc_sbi_outbound_request_duration_seconds_bucket[2m])))",
           "{{target_service_name}}")], 0, 32, unit="s", fill=0))
p.append({
    "id": nid(), "type": "table", "title": "Requetes SBI par NF et code HTTP (15 dernieres min)",
    "gridPos": {"x": 12, "y": 32, "w": 12, "h": 8}, "datasource": DS,
    "targets": [target("sum by (nf_type, method, status_code) "
                       "(increase(free5gc_sbi_inbound_request_total[15m])) > 0", "", instant=True, fmt="table")],
    "transformations": [{"id": "organize", "options": {
        "excludeByName": {"Time": True},
        "renameByName": {"nf_type": "NF", "method": "Methode", "status_code": "Code HTTP",
                         "Value": "Requetes"}}}],
    "fieldConfig": {"defaults": {"decimals": 0}, "overrides": []},
    "options": {"showHeader": True, "sortBy": [{"displayName": "Requetes", "desc": True}]},
})
overview = dashboard("5g-core-overview", "5G Core - Vue d'ensemble (free5GC)", p,
                     "Etat du coeur 5G : UEs, sessions PDU, NFs, signalisation NGAP/NAS/SBI")

# =========================================================== Tableau 2 : ressources & plan usager
_id = 0
q = [row("Plan usager (GTP-U / N3 - N6)", 0)]
q.append(stat("Debit UPF entrant", 'sum(rate(free5gc_container_network_rx_bytes_total{container="upf"}[30s])) * 8',
              0, 1, w=6, unit="bps", color="green"))
q.append(stat("Debit UPF sortant", 'sum(rate(free5gc_container_network_tx_bytes_total{container="upf"}[30s])) * 8',
              6, 1, w=6, unit="bps", color="blue"))
q.append(stat("CPU total du coeur 5G",
              '100 * sum(rate(free5gc_container_cpu_seconds_total{container=~"nrf|amf|smf|upf|ausf|udm|udr|pcf|nssf|chf|nef"}[1m]))',
              12, 1, w=6, unit="percent", color="orange"))
q.append(stat("Memoire totale du coeur 5G",
              'sum(free5gc_container_memory_bytes{container=~"nrf|amf|smf|upf|ausf|udm|udr|pcf|nssf|chf|nef|mongodb"})',
              18, 1, w=6, unit="bytes", color="purple"))
q.append(ts("Debit traversant l'UPF (bits/s)", [
    target('rate(free5gc_container_network_rx_bytes_total{container="upf"}[30s]) * 8', "UPF - recu", "A"),
    target('rate(free5gc_container_network_tx_bytes_total{container="upf"}[30s]) * 8', "UPF - emis", "B"),
], 0, 5, unit="bps", desc="Trafic GTP-U (N3) + trafic decapsule vers le Data Network (N6)."))
q.append(ts("Debit gNB et serveur Data Network (bits/s)", [
    target('rate(free5gc_container_network_tx_bytes_total{container="gnb"}[30s]) * 8', "gNB - emis (UL vers UPF)", "A"),
    target('rate(free5gc_container_network_rx_bytes_total{container="gnb"}[30s]) * 8', "gNB - recu (DL)", "B"),
    target('rate(free5gc_container_network_rx_bytes_total{container="dn-server"}[30s]) * 8', "DN - recu", "C"),
], 12, 5, unit="bps"))
q.append(row("Ressources des conteneurs", 13))
q.append(ts("CPU par conteneur (% d'un coeur)", [
    target("100 * rate(free5gc_container_cpu_seconds_total[1m])", "{{container}}")], 0, 14, unit="percent",
    fill=0))
q.append(ts("Memoire par conteneur", [
    target("free5gc_container_memory_bytes", "{{container}}")], 12, 14, unit="bytes", fill=0))
q.append(ts("Trafic reseau recu par conteneur (bits/s)", [
    target("rate(free5gc_container_network_rx_bytes_total[1m]) * 8", "{{container}}")], 0, 22,
    unit="bps", fill=0))
q.append({
    "id": nid(), "type": "bargauge", "title": "Memoire actuelle par conteneur",
    "gridPos": {"x": 12, "y": 22, "w": 12, "h": 8}, "datasource": DS,
    "targets": [target("sort_desc(free5gc_container_memory_bytes)", "{{container}}", instant=True)],
    "fieldConfig": {"defaults": {"unit": "bytes", "min": 0,
                                 "color": {"mode": "continuous-GrYlRd"}}, "overrides": []},
    "options": {"orientation": "horizontal", "displayMode": "gradient", "showUnfilled": True,
                "reduceOptions": {"calcs": ["lastNotNull"], "values": False}},
})
resources = dashboard("5g-resources", "5G - Ressources et plan usager", q,
                      "Debit du plan usager et consommation CPU/memoire des conteneurs")

OUT.mkdir(exist_ok=True)
for name, d in [("5g-core-overview.json", overview), ("5g-resources.json", resources)]:
    (OUT / name).write_text(json.dumps(d, indent=2, ensure_ascii=False), encoding="utf-8")
    print("ecrit", OUT / name, len(d["panels"]), "panneaux")
