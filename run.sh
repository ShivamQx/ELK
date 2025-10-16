#!/usr/bin/env bash
set -euo pipefail
# ELK single-script installer for Ubuntu 24 (lab only)
# Run as root: sudo ./install-elk.sh

# --- Variables (edit if needed) ---
ES_VERSION_REPO="8.x"
ES_INDEX_NAME="system-logs-%{+YYYY.MM.dd}"
LOGSTASH_PORT=5044

# --- Helper functions ---
info(){ echo -e "\e[1;34m[INFO]\e[0m $*"; }
warn(){ echo -e "\e[1;33m[WARN]\e[0m $*"; }
err(){ echo -e "\e[1;31m[ERROR]\e[0m $*"; exit 1; }

if [ "$(id -u)" -ne 0 ]; then
  err "Please run this script as root (sudo)."
fi

info "Updating system packages..."
apt update -y
apt upgrade -y

info "Installing prerequisites..."
apt install -y apt-transport-https curl gnupg lsb-release openjdk-17-jdk

info "Adding Elastic GPG key and repository..."
curl -fsSL https://artifacts.elastic.co/GPG-KEY-elasticsearch | gpg --dearmor -o /usr/share/keyrings/elastic.gpg
echo "deb [signed-by=/usr/share/keyrings/elastic.gpg] https://artifacts.elastic.co/packages/${ES_VERSION_REPO}/apt stable main" | tee /etc/apt/sources.list.d/elastic-8.x.list
apt update -y

info "Installing Elasticsearch, Logstash, Kibana, Filebeat..."
DEBIAN_FRONTEND=noninteractive apt install -y elasticsearch logstash kibana filebeat

info "Backing up default config files..."
cp /etc/elasticsearch/elasticsearch.yml /etc/elasticsearch/elasticsearch.yml.bak || true
cp /etc/kibana/kibana.yml /etc/kibana/kibana.yml.bak || true
cp /etc/filebeat/filebeat.yml /etc/filebeat/filebeat.yml.bak || true

info "Configuring Elasticsearch (single-node, lab mode; security disabled for learning)..."
cat > /etc/elasticsearch/elasticsearch.yml <<EOF
cluster.name: "elk-lab-cluster"
network.host: 0.0.0.0
http.port: 9200
discovery.type: single-node

# NOTE: disabling security only for local lab/learning. Do NOT use this in production.
xpack.security.enabled: false
xpack.security.http.ssl.enabled: false
EOF

info "Configuring Kibana..."
cat > /etc/kibana/kibana.yml <<EOF
server.host: "0.0.0.0"
server.port: 5601
elasticsearch.hosts: ["http://localhost:9200"]

# Optional: if you want Kibana to be accessible without login (security disabled above)
xpack.security.enabled: false
EOF

info "Configuring Filebeat to send to Logstash..."
cat > /etc/filebeat/filebeat.yml <<'EOF'
filebeat.inputs:
- type: log
  enabled: false

filebeat.config.modules:
  path: ${path.config}/modules.d/*.yml
  reload.enabled: false

setup.kibana:
  host: "http://localhost:5601"

output.logstash:
  hosts: ["localhost:5044"]

logging.level: info
logging.to_files: true
logging.files:
  path: /var/log/filebeat
  name: filebeat
  keepfiles: 7
  permissions: 0644
EOF

info "Enabling Filebeat system module..."
/usr/bin/filebeat modules enable system || warn "filebeat modules enable system returned non-zero"

info "Creating Logstash pipeline for beats input -> simple grok -> Elasticsearch"
cat > /etc/logstash/conf.d/syslog-pipeline.conf <<EOF
input {
  beats {
    port => ${LOGSTASH_PORT}
  }
}

filter {
  if [fileset][module] == "system" {
    # Simple grok to capture auth/syslog message format (lab/simple)
    grok {
      match => { "message" => "%{SYSLOGTIMESTAMP:timestamp} %{HOSTNAME:host} %{DATA:process}(?:\\[%{POSINT:pid}\\])?: %{GREEDYDATA:message_text}" }
      overwrite => [ "message" ]
    }
  }
}

output {
  elasticsearch {
    hosts => ["http://localhost:9200"]
    index => "${ES_INDEX_NAME}"
    # For lab: do not set user/password (security disabled)
  }
  stdout { codec => rubydebug }
}
EOF

info "Adjusting permissions where needed..."
chown root:root /etc/logstash/conf.d/syslog-pipeline.conf || true
chmod 640 /etc/logstash/conf.d/syslog-pipeline.conf || true

info "Enabling and starting services (elasticsearch, kibana, logstash, filebeat)..."
systemctl daemon-reload
systemctl enable --now elasticsearch
systemctl enable --now kibana
systemctl enable --now logstash
systemctl enable --now filebeat

# Wait for Elasticsearch to come up (simple loop)
info "Waiting for Elasticsearch (up to 60s)..."
for i in {1..12}; do
  if curl -sS --connect-timeout 2 http://localhost:9200/ >/dev/null 2>&1; then
    info "Elasticsearch is up."
    break
  fi
  sleep 5
  info "Waiting... ($i)"
done

# Start Filebeat setup (load Kibana dashboards) - best-effort
info "Running filebeat setup (Kibana dashboards) — may error if Kibana not ready yet (it's fine)..."
filebeat setup --dashboards || warn "filebeat setup --dashboards failed (Kibana may not be ready). Try again later."

# Enable Filebeat system module ingest pipeline setup
info "Setting up Filebeat (install ingest pipelines via filebeat setup)."
filebeat setup --pipelines || warn "filebeat setup --pipelines may have failed; check logs."

# Restart services to ensure config loaded
info "Restarting Logstash and Filebeat..."
systemctl restart logstash || warn "logstash restart failed"
systemctl restart filebeat || warn "filebeat restart failed"

# Final checks
info "Verifying services status..."
systemctl is-active --quiet elasticsearch && info "elasticsearch: active" || warn "elasticsearch not active"
systemctl is-active --quiet kibana && info "kibana: active" || warn "kibana not active"
systemctl is-active --quiet logstash && info "logstash: active" || warn "logstash not active"
systemctl is-active --quiet filebeat && info "filebeat: active" || warn "filebeat not active"

# Try a curl to Kibana and Elasticsearch
info "Trying HTTP checks..."
if curl -sS http://localhost:9200/ | grep -q "cluster_name"; then
  info "Elasticsearch HTTP OK (http://localhost:9200/)"
else
  warn "Elasticsearch HTTP check failed. Check /var/log/elasticsearch/ for errors."
fi

if curl -sS --connect-timeout 3 http://localhost:5601/ >/dev/null 2>&1; then
  info "Kibana HTTP reachable (http://localhost:5601/)"
else
  warn "Kibana HTTP not reachable yet; wait a bit and retry."
fi

cat <<'EOF'

===========================
ELK INSTALLATION COMPLETE
===========================

Access Kibana in your browser:
  http://<server-ip>:5601

Index pattern to create in Kibana Discover:
  system-logs-*

Quick next steps:
  1. On this host (or another), ensure Filebeat agent is running and sending logs:
     - filebeat modules list
     - tail /var/log/filebeat/filebeat

  2. To test log ingestion quickly, on any test host install filebeat and enable system module:
     sudo apt install filebeat
     sudo filebeat modules enable system
     configure filebeat.yml to point to this ELK server:5044
     sudo systemctl start filebeat

  3. If dashboards or pipelines didn't load, run:
     sudo filebeat setup --dashboards
     sudo filebeat setup --pipelines

Important notes:
  - This script disables Elasticsearch security (xpack.security.enabled: false) for lab simplicity.
    Do NOT use this on public or production systems. If you want secure production setup,
    you must enable security and create bootstrap passwords and certificates.

Logs to check if something goes wrong:
  - /var/log/elasticsearch/
  - /var/log/kibana/
  - /var/log/logstash/
  - /var/log/filebeat/

If you want, I can:
  - produce a version that keeps Elasticsearch security enabled (with auto-bootstrap),
  - or create a 1-week lab plan using this ELK deployment,
  - or produce a Filebeat remote-install script for other hosts to forward logs to this server.

EOF

exit 0
