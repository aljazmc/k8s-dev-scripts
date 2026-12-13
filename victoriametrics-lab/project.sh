#!/bin/bash

set -euo pipefail

## Variables

PROJECT_NAME=$(basename "$PWD") ## PROJECT_NAME = parent directory, also the namespace and the host name
CLUSTER=k8s-dev ## the container with Kubernetes, shared by all environments
NODE_IMAGE_VERSION=v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5 ## kindest/node, with the digest of the release of kind
TRAEFIK_VERSION=v3.8.2

## Functions: the cluster, the same in every environment

kubectl() {

    ## runs kubectl in the cluster, in the namespace of this environment
    local tty=()
    [[ -t 0 && -t 1 ]] && tty=(--tty)
    docker exec --interactive "${tty[@]}" "$CLUSTER" kubectl --namespace "$PROJECT_NAME" "$@"

}

run() {

    ## run <deployment>/<container> <command>...
    local tty=()
    [[ -t 0 && -t 1 ]] && tty=(--tty)
    kubectl exec --stdin "${tty[@]}" "deploy/${1%/*}" --container "${1#*/}" -- "${@:2}"

}

remove_cluster() {

    ## removes the cluster, with the databases of all environments
    docker rm --force --volumes "$CLUSTER" > /dev/null 2>&1 || true
    docker volume rm "$CLUSTER" > /dev/null 2>&1 || true

}

bootstrap() {

    ## makes a Kubernetes cluster of the container, as kind and kubeadm do: the control plane, then the
    ## network of the pods, the storage for their volumes, and Traefik for the ingresses
    local node=(docker exec --interactive "$CLUSTER")

    for _ in {1..60}; do
        "${node[@]}" crictl info > /dev/null 2>&1 && break
        sleep 1
    done

    ## the kubelet stops pods at 1 GB of free space, not already at some percent of your disk
    "${node[@]}" tee /kind/kubeadm.conf > /dev/null << EOF
apiVersion: kubeadm.k8s.io/v1beta4
kind: InitConfiguration
nodeRegistration:
    name: $CLUSTER
    criSocket: unix:///run/containerd/containerd.sock
    taints: [] ## the only node, so it runs the pods too
---
apiVersion: kubeadm.k8s.io/v1beta4
kind: ClusterConfiguration
clusterName: $CLUSTER
kubernetesVersion: ${NODE_IMAGE_VERSION%%@*}
controlPlaneEndpoint: $CLUSTER:6443 ## a name, as the address may change when the container restarts
networking:
    podSubnet: 10.244.0.0/16
    serviceSubnet: 10.96.0.0/16
---
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
cgroupDriver: systemd
failSwapOn: false
imageGCHighThresholdPercent: 100
evictionHard:
    memory.available: 100Mi
    nodefs.available: 1Gi
    imagefs.available: 1Gi
---
apiVersion: kubeproxy.config.k8s.io/v1alpha1
kind: KubeProxyConfiguration
conntrack: { maxPerCore: 0 } ## a container can't change this setting of the kernel
EOF
    "${node[@]}" kubeadm init --config /kind/kubeadm.conf --skip-phases preflight < /dev/null > /dev/null

    "${node[@]}" sed 's|{{ .PodSubnet }}|10.244.0.0/16|' /kind/manifests/default-cni.yaml < /dev/null \
        | "${node[@]}" kubectl apply --filename - > /dev/null
    "${node[@]}" kubectl apply --filename /kind/manifests/default-storage.yaml < /dev/null > /dev/null

    "${node[@]}" kubectl apply --filename - > /dev/null << EOF
apiVersion: v1
kind: ServiceAccount
metadata:
    name: traefik
    namespace: kube-system
---
## Traefik looks up the ingresses, and the pods behind their services
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
    name: traefik
rules:
    - apiGroups: [ "" ]
      resources: [ nodes, secrets, services ]
      verbs: [ get, list, watch ]
    - apiGroups: [ discovery.k8s.io ]
      resources: [ endpointslices ]
      verbs: [ get, list, watch ]
    - apiGroups: [ networking.k8s.io ]
      resources: [ ingressclasses, ingresses ]
      verbs: [ get, list, watch ]
    - apiGroups: [ networking.k8s.io ]
      resources: [ ingresses/status ]
      verbs: [ update ]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
    name: traefik
roleRef:
    apiGroup: rbac.authorization.k8s.io
    kind: ClusterRole
    name: traefik
subjects:
    - kind: ServiceAccount
      name: traefik
      namespace: kube-system
---
apiVersion: networking.k8s.io/v1
kind: IngressClass
metadata:
    name: traefik
    annotations:
        ingressclass.kubernetes.io/is-default-class: "true"
spec:
    controller: traefik.io/ingress-controller
---
apiVersion: apps/v1
kind: Deployment
metadata:
    name: traefik
    namespace: kube-system
spec:
    selector:
        matchLabels: { app.kubernetes.io/name: traefik }
    strategy: { type: Recreate }
    template:
        metadata:
            labels: { app.kubernetes.io/name: traefik }
        spec:
            serviceAccountName: traefik
            containers:
                - name: traefik
                  image: traefik:$TRAEFIK_VERSION
                  args:
                      - --entrypoints.web.address=:8000
                      - --entrypoints.metrics.address=:9100
                      - --metrics.prometheus.entrypoint=metrics
                      - --ping.entrypoint=metrics
                      - --providers.kubernetesingress
                      - --global.checknewversion=false
                      - --global.sendanonymoususage=false
                  ports:
                      - { name: web, containerPort: 8000, hostPort: 80 } ## port 80 of the container $CLUSTER
                      - { name: metrics, containerPort: 9100 }
                  readinessProbe: { httpGet: { path: /ping, port: metrics }, periodSeconds: 3 }
                  securityContext:
                      runAsUser: 65532
                      runAsNonRoot: true
                      allowPrivilegeEscalation: false
                      capabilities: { drop: [ ALL ] }
---
apiVersion: v1
kind: Service
metadata:
    name: traefik
    namespace: kube-system
spec:
    selector: { app.kubernetes.io/name: traefik }
    ports:
        - port: 80
          targetPort: web
EOF

    "${node[@]}" touch /kind/bootstrapped < /dev/null

}

restarted() {

    ## after a restart of the cluster, its pods count as ready until the kubelet has looked at them:
    ## true once none of them claims to run since before the restart
    local since times
    since=$(docker container inspect --format '{{.State.StartedAt}}' "$CLUSTER")
    times=$(kubectl get pods --all-namespaces --output \
        'jsonpath={range .items[*].status.containerStatuses[*]}{.state.running.startedAt}{"\n"}{end}' 2> /dev/null < /dev/null) || return 1
    awk -v since="${since%%.*}Z" '$0 != "" && $0 < since { old = 1 } END { exit old }' <<< "$times"

}

cluster() {

    local root port
    root=$(dirname "$PWD")

    if [[ $(docker container inspect --format '{{.State.Running}}' "$CLUSTER" 2> /dev/null) == false ]]; then
        docker start "$CLUSTER" > /dev/null
    fi

    ## a start that was interrupted leaves half a cluster, without any environment in it; only a clear
    ## "no" counts, as removing the cluster removes the databases
    if [[ $(docker exec "$CLUSTER" sh -c '[ -f /kind/bootstrapped ] || echo no' 2> /dev/null) == no ]]; then
        remove_cluster
    fi

    if ! docker container inspect "$CLUSTER" > /dev/null 2>&1; then
        echo "Creating the cluster $CLUSTER. The first time, Kubernetes takes a few minutes."
        ## pods mount the project from the same path as on the host; the port is open to this computer only
        docker run --detach --name "$CLUSTER" --hostname "$CLUSTER" --privileged --cgroupns private --tty \
            --tmpfs /run --tmpfs /tmp \
            --env KUBECONFIG=/etc/kubernetes/admin.conf \
            --volume "$CLUSTER:/var" \
            --volume /lib/modules:/lib/modules:ro \
            --volume "$root:$root" \
            --publish "127.0.0.1:${HTTP_PORT:-80}:80" \
            "kindest/node:$NODE_IMAGE_VERSION" > /dev/null \
            || { remove_cluster; exit 1; }
        bootstrap
    fi

    if ! docker exec "$CLUSTER" test -f "$PWD/project.sh"; then
        echo "The cluster $CLUSTER was created for the environments in another directory:" >&2
        docker container inspect --format '{{range .Mounts}}{{if and (eq .Type "bind") (ne .Destination "/lib/modules")}}{{.Source}}{{end}}{{end}}' "$CLUSTER" >&2
        echo "Clean those first, or remove the cluster and its databases with: docker rm -fv $CLUSTER && docker volume rm $CLUSTER" >&2
        exit 1
    fi

    port=$(docker port "$CLUSTER" 80/tcp | head -n 1)
    port=${port##*:}
    if [[ -n ${HTTP_PORT:-} && $HTTP_PORT != "$port" ]]; then
        echo "The cluster $CLUSTER uses port $port, not HTTP_PORT=$HTTP_PORT. The port is set when the first environment creates the cluster." >&2
        exit 1
    fi
    HTTP_PORT=$port
    DOMAIN=localhost
    [[ $HTTP_PORT == 80 ]] || DOMAIN=localhost:$HTTP_PORT
    SITE_URL=http://$PROJECT_NAME.$DOMAIN

    ## Traefik, which passes the requests on to the environments, starts last; it looks up a name as the
    ## network and the DNS of the pods need a while longer than their status says, above all after a restart
    for _ in {1..150}; do
        restarted && kubectl --namespace kube-system rollout status deploy/traefik --timeout 5s > /dev/null 2>&1 < /dev/null \
            && kubectl --namespace kube-system exec deploy/traefik -- \
                nslookup kubernetes.default.svc.cluster.local > /dev/null 2>&1 < /dev/null && return
        sleep 2
    done
    echo "The cluster is not ready after 5 minutes, see docker logs $CLUSTER." >&2
    exit 1

}

apply() {

    kubectl apply --filename - < k8s.yml

}

await() {

    ## waits until commands can run in a container: await <deployment>/<container>
    for _ in {1..300}; do
        run "$1" true > /dev/null 2>&1 < /dev/null && return
        sleep 2
    done
    echo "$1 has not started after 10 minutes, see ./project.sh kubectl get pods and ./project.sh kubectl get events." >&2
    exit 1

}

rollout() {

    ## waits until the services answer
    local deployment
    for deployment in "$@"; do
        kubectl rollout status "deploy/$deployment" --timeout 10m < /dev/null
    done
    reachable

}

reachable() {

    ## waits until the site answers through Traefik, which needs a moment to notice new ingresses and pods
    local address answer
    address=$(kubectl --namespace kube-system get service traefik --output 'jsonpath={.spec.clusterIP}' < /dev/null)
    for _ in {1..60}; do
        answer=$(docker exec "$CLUSTER" curl --silent --max-time 10 --write-out '\n%{http_code}' \
            --header "Host: $PROJECT_NAME.$DOMAIN" "http://$address/" 2> /dev/null | tr -d '\0') || true
        case $answer in
            *$'\n'000 | *$'\n'50[234] | "404 page not found"*) sleep 2 ;;
            *) return ;;
        esac
    done
    echo "$SITE_URL does not answer yet, see ./project.sh kubectl get pods and ./project.sh kubectl get ingress." >&2

}

generated() {

    find . -mindepth 1 -maxdepth 1 \
        | sed "
            /Dockerfile/d;
            /project.sh/d;
            /README.md/d;
        "

}

confirm() {

    if [[ ! project.sh -ef $0 ]]; then
        echo "clean removes the files of the current directory, so run it in the one of project.sh." >&2
        return 1
    fi

    [[ $1 == --force ]] && return

    echo "clean removes everything of this environment from the cluster (with the databases),"
    echo "the cluster too if nothing else runs in it, and these files in $PWD:"
    generated | sort

    if [[ ! -t 0 ]]; then
        echo "Nothing removed: run ./project.sh clean --force to remove them without being asked." >&2
        return 1
    fi

    read -r -p "Type yes to remove them: "
    [[ $REPLY == yes ]] || { echo "Nothing removed." >&2; return 1; }

}

clean() {

    confirm "${1:-}" || exit 1

    if docker container inspect "$CLUSTER" > /dev/null 2>&1; then
        cluster
        [[ ! -f k8s.yml ]] || kubectl delete --ignore-not-found --filename - < k8s.yml
        if [[ -z $(kubectl get namespaces --selector app.kubernetes.io/part-of=k8s-dev-scripts --output name < /dev/null) ]]; then
            echo "Removing the cluster $CLUSTER, as nothing else runs in it."
            remove_cluster
        fi
    fi

    generated | xargs -I {} rm -rf {}

}

## Functions: this environment

manifest() {

    if [[ ! -f k8s.yml ]]; then
        cat << EOF > k8s.yml
apiVersion: v1
kind: Namespace
metadata:
    name: $PROJECT_NAME
    labels:
        app.kubernetes.io/part-of: k8s-dev-scripts
---
apiVersion: v1
kind: Secret
metadata:
    name: credentials
    namespace: $PROJECT_NAME
stringData:
    GF_SECURITY_ADMIN_USER: "$PROJECT_NAME"
    GF_SECURITY_ADMIN_PASSWORD: "$PROJECT_NAME"
---
apiVersion: v1
kind: ServiceAccount
metadata:
    name: victoriametrics
    namespace: $PROJECT_NAME
---
## VictoriaMetrics looks up what runs in the cluster and reads the metrics of its node
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
    name: $PROJECT_NAME
rules:
    - apiGroups: [ "" ]
      resources: [ nodes, pods, services ]
      verbs: [ get, list, watch ]
    - apiGroups: [ "" ]
      resources: [ nodes/metrics ]
      verbs: [ get ]
    - apiGroups: [ networking.k8s.io ]
      resources: [ ingresses ]
      verbs: [ get, list, watch ]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
    name: $PROJECT_NAME
roleRef:
    apiGroup: rbac.authorization.k8s.io
    kind: ClusterRole
    name: $PROJECT_NAME
subjects:
    - kind: ServiceAccount
      name: victoriametrics
      namespace: $PROJECT_NAME
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
    name: victoriametrics
    namespace: $PROJECT_NAME
spec:
    accessModes: [ ReadWriteOnce ]
    resources: { requests: { storage: 5Gi } }
---
apiVersion: apps/v1
kind: Deployment
metadata:
    name: blackbox-exporter
    namespace: $PROJECT_NAME
spec:
    selector:
        matchLabels: { app: blackbox-exporter }
    strategy: { type: Recreate }
    template:
        metadata:
            labels: { app: blackbox-exporter }
        spec:
            containers:
                - name: blackbox-exporter
                  image: prom/blackbox-exporter:v0.30.0
                  args:
                      - --config.file=/config/blackbox.yml
                  ports: [ { containerPort: 9115 } ]
                  readinessProbe: { httpGet: { path: /-/healthy, port: 9115 }, periodSeconds: 3 }
                  volumeMounts: [ { name: config, mountPath: /config } ]
            volumes:
                - name: config
                  configMap: { name: blackbox }
---
apiVersion: v1
kind: Service
metadata:
    name: blackbox-exporter
    namespace: $PROJECT_NAME
spec:
    selector: { app: blackbox-exporter }
    ports:
        - port: 9115
          targetPort: 9115
---
apiVersion: apps/v1
kind: Deployment
metadata:
    name: victoriametrics
    namespace: $PROJECT_NAME
spec:
    selector:
        matchLabels: { app: victoriametrics }
    strategy: { type: Recreate }
    template:
        metadata:
            labels: { app: victoriametrics }
        spec:
            serviceAccountName: victoriametrics
            containers:
                - name: victoriametrics
                  image: victoriametrics/victoria-metrics:v1.158.0
                  args:
                      - -promscrape.config=/config/scrape.yml
                      - -retentionPeriod=30d
                      - -storageDataPath=/data
                  ports: [ { containerPort: 8428 } ]
                  readinessProbe: { httpGet: { path: /health, port: 8428 }, periodSeconds: 3 }
                  volumeMounts:
                      - { name: config, mountPath: /config }
                      - { name: data, mountPath: /data }
            volumes:
                - name: config
                  configMap: { name: victoriametrics }
                - name: data
                  persistentVolumeClaim: { claimName: victoriametrics }
---
apiVersion: v1
kind: Service
metadata:
    name: victoriametrics
    namespace: $PROJECT_NAME
spec:
    selector: { app: victoriametrics }
    ports:
        - port: 8428
          targetPort: 8428
---
apiVersion: apps/v1
kind: Deployment
metadata:
    name: grafana
    namespace: $PROJECT_NAME
spec:
    selector:
        matchLabels: { app: grafana }
    strategy: { type: Recreate }
    template:
        metadata:
            labels: { app: grafana }
        spec:
            containers:
                - name: grafana
                  image: grafana/grafana:13.4.0
                  envFrom: [ { secretRef: { name: credentials } } ]
                  env:
                      - { name: GF_DASHBOARDS_DEFAULT_HOME_DASHBOARD_PATH, value: /config/environments.json }
                      - { name: GF_ANALYTICS_REPORTING_ENABLED, value: "false" }
                      - { name: GF_ANALYTICS_CHECK_FOR_UPDATES, value: "false" }
                  ports: [ { containerPort: 3000 } ]
                  readinessProbe: { httpGet: { path: /api/health, port: 3000 }, periodSeconds: 3 }
                  volumeMounts:
                      - { name: config, mountPath: /config }
                      - { name: config, mountPath: /etc/grafana/provisioning/datasources/datasource.yml, subPath: datasource.yml }
                      - { name: config, mountPath: /etc/grafana/provisioning/dashboards/provider.yml, subPath: provider.yml }
            volumes:
                - name: config
                  configMap: { name: grafana }
---
apiVersion: v1
kind: Service
metadata:
    name: grafana
    namespace: $PROJECT_NAME
spec:
    selector: { app: grafana }
    ports:
        - port: 3000
          targetPort: 3000
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
    name: $PROJECT_NAME
    namespace: $PROJECT_NAME
spec:
    rules:
        - host: $PROJECT_NAME.localhost
          http:
              paths:
                  - path: /
                    pathType: Prefix
                    backend: { service: { name: grafana, port: { number: 3000 } } }
        - host: metrics.$PROJECT_NAME.localhost
          http:
              paths:
                  - path: /
                    pathType: Prefix
                    backend: { service: { name: victoriametrics, port: { number: 8428 } } }
EOF
    fi

}

config() {

    mkdir -p config/{blackbox,grafana,victoriametrics}

    if [[ ! -f config/blackbox/blackbox.yml ]]; then
        cat << 'EOF' > config/blackbox/blackbox.yml
modules:
    site:
        prober: http
        timeout: 10s
        http:
            ## a redirect is an answer too, and may lead out of the cluster
            follow_redirects: false
            valid_status_codes: [ 200, 301, 302, 303, 307, 308 ]
            preferred_ip_protocol: ip4
    database:
        prober: tcp
        timeout: 5s
        tcp:
            preferred_ip_protocol: ip4
EOF
    fi

    if [[ ! -f config/grafana/datasource.yml ]]; then
        cat << 'EOF' > config/grafana/datasource.yml
apiVersion: 1
datasources:
    - name: VictoriaMetrics
      uid: metrics
      type: prometheus
      url: http://victoriametrics:8428
      isDefault: true
      jsonData:
          timeInterval: 15s
EOF
    fi

    if [[ ! -f config/grafana/provider.yml ]]; then
        cat << 'EOF' > config/grafana/provider.yml
apiVersion: 1
providers:
    - name: environments
      type: file
      options:
          path: /config
EOF
    fi

    if [[ ! -f config/grafana/environments.json ]]; then
        cat << 'EOF' > config/grafana/environments.json
{
    "uid": "environments", "title": "Environments", "timezone": "browser", "refresh": "15s",
    "time": { "from": "now-30m", "to": "now" },
    "panels": [
        {"id": 1, "type": "stat", "title": "Sites", "gridPos": {"x": 0, "y": 0, "w": 12, "h": 4}, "datasource": {"type": "prometheus", "uid": "metrics"}, "fieldConfig": {"defaults": {"mappings": [{"type": "value", "options": {"0": {"text": "DOWN", "color": "red"}, "1": {"text": "UP", "color": "green"}}}]}, "overrides": []}, "options": {"textMode": "value_and_name", "colorMode": "background", "graphMode": "none"}, "targets": [{"refId": "A", "expr": "probe_success{job=\"sites\"}", "legendFormat": "{{namespace}}", "instant": true, "range": false}]},
        {"id": 2, "type": "stat", "title": "Databases", "gridPos": {"x": 12, "y": 0, "w": 12, "h": 4}, "datasource": {"type": "prometheus", "uid": "metrics"}, "fieldConfig": {"defaults": {"mappings": [{"type": "value", "options": {"0": {"text": "DOWN", "color": "red"}, "1": {"text": "UP", "color": "green"}}}]}, "overrides": []}, "options": {"textMode": "value_and_name", "colorMode": "background", "graphMode": "none"}, "targets": [{"refId": "A", "expr": "probe_success{job=\"databases\"}", "legendFormat": "{{namespace}}", "instant": true, "range": false}]},
        {"id": 3, "type": "timeseries", "title": "Response time", "gridPos": {"x": 0, "y": 4, "w": 12, "h": 8}, "datasource": {"type": "prometheus", "uid": "metrics"}, "fieldConfig": {"defaults": {"unit": "s"}, "overrides": []}, "targets": [{"refId": "A", "expr": "probe_duration_seconds{job=\"sites\"}", "legendFormat": "{{namespace}}", "instant": false, "range": true}]},
        {"id": 4, "type": "timeseries", "title": "HTTP status of the sites", "gridPos": {"x": 12, "y": 4, "w": 12, "h": 8}, "datasource": {"type": "prometheus", "uid": "metrics"}, "fieldConfig": {"defaults": {}, "overrides": []}, "targets": [{"refId": "A", "expr": "probe_http_status_code{job=\"sites\"}", "legendFormat": "{{namespace}}", "instant": false, "range": true}]},
        {"id": 5, "type": "timeseries", "title": "Requests", "gridPos": {"x": 0, "y": 12, "w": 12, "h": 8}, "datasource": {"type": "prometheus", "uid": "metrics"}, "fieldConfig": {"defaults": {"unit": "reqps"}, "overrides": []}, "targets": [{"refId": "A", "expr": "sum by (service) (rate(traefik_service_requests_total[1m]))", "legendFormat": "{{service}}", "instant": false, "range": true}]},
        {"id": 6, "type": "timeseries", "title": "Requests by status code", "gridPos": {"x": 12, "y": 12, "w": 12, "h": 8}, "datasource": {"type": "prometheus", "uid": "metrics"}, "fieldConfig": {"defaults": {"unit": "reqps"}, "overrides": []}, "targets": [{"refId": "A", "expr": "sum by (code) (rate(traefik_service_requests_total[1m]))", "legendFormat": "{{code}}", "instant": false, "range": true}]},
        {"id": 7, "type": "timeseries", "title": "Network, received", "gridPos": {"x": 0, "y": 20, "w": 12, "h": 8}, "datasource": {"type": "prometheus", "uid": "metrics"}, "fieldConfig": {"defaults": {"unit": "Bps"}, "overrides": []}, "targets": [{"refId": "A", "expr": "sum by (namespace) (rate(container_network_receive_bytes_total{namespace=~\".+-dev\"}[1m]))", "legendFormat": "{{namespace}}", "instant": false, "range": true}]},
        {"id": 8, "type": "timeseries", "title": "Network, sent", "gridPos": {"x": 12, "y": 20, "w": 12, "h": 8}, "datasource": {"type": "prometheus", "uid": "metrics"}, "fieldConfig": {"defaults": {"unit": "Bps"}, "overrides": []}, "targets": [{"refId": "A", "expr": "sum by (namespace) (rate(container_network_transmit_bytes_total{namespace=~\".+-dev\"}[1m]))", "legendFormat": "{{namespace}}", "instant": false, "range": true}]},
        {"id": 9, "type": "timeseries", "title": "Processor cores in use", "gridPos": {"x": 0, "y": 28, "w": 12, "h": 8}, "datasource": {"type": "prometheus", "uid": "metrics"}, "fieldConfig": {"defaults": {}, "overrides": []}, "targets": [{"refId": "A", "expr": "sum by (namespace) (rate(container_cpu_usage_seconds_total{container!=\"\",namespace=~\".+-dev\"}[1m]))", "legendFormat": "{{namespace}}", "instant": false, "range": true}]},
        {"id": 10, "type": "timeseries", "title": "Memory", "gridPos": {"x": 12, "y": 28, "w": 12, "h": 8}, "datasource": {"type": "prometheus", "uid": "metrics"}, "fieldConfig": {"defaults": {"unit": "bytes"}, "overrides": []}, "targets": [{"refId": "A", "expr": "sum by (namespace) (container_memory_working_set_bytes{container!=\"\",namespace=~\".+-dev\"})", "legendFormat": "{{namespace}}", "instant": false, "range": true}]}
    ]
}
EOF
    fi

    if [[ ! -f config/victoriametrics/scrape.yml ]]; then
        cat << EOF > config/victoriametrics/scrape.yml
global:
    scrape_interval: 15s

scrape_configs:
    - job_name: victoriametrics
      static_configs:
          - targets: [ "localhost:8428" ]

    ## processor, memory and network of every pod
    - job_name: containers
      scheme: https
      metrics_path: /metrics/cadvisor
      bearer_token_file: /var/run/secrets/kubernetes.io/serviceaccount/token
      tls_config: { insecure_skip_verify: true } ## the node signs its certificate itself
      kubernetes_sd_configs:
          - role: node

    ## requests that went through Traefik
    - job_name: traefik
      kubernetes_sd_configs:
          - role: pod
            namespaces: { names: [ kube-system ] }
      relabel_configs:
          - source_labels: [ __meta_kubernetes_pod_label_app_kubernetes_io_name, __meta_kubernetes_pod_container_port_name ]
            regex: traefik;metrics
            action: keep

    ## the site of every environment, requested through Traefik like from a browser
    - job_name: sites
      metrics_path: /probe
      params:
          module: [ site ]
      kubernetes_sd_configs:
          - role: ingress
      relabel_configs:
          - source_labels: [ __meta_kubernetes_ingress_host ]
            regex: '[^.]+-dev\.localhost'
            action: keep
          - source_labels: [ __meta_kubernetes_ingress_host ]
            target_label: __param_hostname
            replacement: "\$1${DOMAIN#localhost}"
          - target_label: __param_target
            replacement: http://traefik.kube-system.svc.cluster.local/
          ## the annotation k8s-dev/probe-path of an ingress names another page than the front page
          - source_labels: [ __meta_kubernetes_ingress_annotation_k8s_dev_probe_path ]
            regex: (/.+)
            target_label: __param_target
            replacement: http://traefik.kube-system.svc.cluster.local\$1
          - source_labels: [ __meta_kubernetes_ingress_host ]
            target_label: instance
          - source_labels: [ __meta_kubernetes_namespace ]
            target_label: namespace
          - target_label: __address__
            replacement: blackbox-exporter:9115

    ## every service with the name database
    - job_name: databases
      metrics_path: /probe
      params:
          module: [ database ]
      kubernetes_sd_configs:
          - role: service
      relabel_configs:
          - source_labels: [ __meta_kubernetes_service_name ]
            regex: database
            action: keep
          - source_labels: [ __address__ ]
            target_label: __param_target
          - source_labels: [ __address__ ]
            target_label: instance
          - source_labels: [ __meta_kubernetes_namespace ]
            target_label: namespace
          - target_label: __address__
            replacement: blackbox-exporter:9115
EOF
    fi

}

configmaps() {

    ## copies config/ into the cluster, and restarts what uses a file that has changed
    local name deployment output
    for name in blackbox grafana victoriametrics; do
        output=$(kubectl create configmap "$name" --from-file "$PWD/config/$name" --dry-run=client --output yaml < /dev/null \
            | kubectl apply --filename -)
        echo "$output"
        deployment=$name
        [[ $name != blackbox ]] || deployment=blackbox-exporter
        [[ $output != *configured* ]] || kubectl rollout restart "deploy/$deployment" < /dev/null
    done

}

gitignore() {

    if [[ ! -f .gitignore ]]; then
        cat << EOF > .gitignore
## Kubernetes related

/k8s.yml
EOF
    fi

}

traffic() {

    ## requests the sites for a few minutes, to have something to look at
    local hosts
    cluster
    hosts=$(kubectl get ingress --all-namespaces --output 'jsonpath={.items[*].spec.rules[0].host}' < /dev/null)
    echo "Requesting $hosts for 5 minutes, stop with Ctrl+C."
    docker exec --env "HOSTS=$hosts" --env "PORT=${DOMAIN#localhost}" "$CLUSTER" sh -c '
        address=$(kubectl --namespace kube-system get service traefik --output "jsonpath={.spec.clusterIP}")
        end=$(($(date +%s) + 300))
        while [ "$(date +%s)" -lt "$end" ]; do
            for host in $HOSTS; do
                for page in / /missing; do
                    curl --silent --max-time 10 --output /dev/null --header "Host: $host$PORT" "http://$address$page"
                done
            done
            sleep 0.5
        done'

}

start() {

    cluster
    config
    manifest
    apply
    configmaps
    gitignore
    rollout blackbox-exporter victoriametrics grafana

    echo "Grafana: $SITE_URL  VictoriaMetrics: http://metrics.$PROJECT_NAME.$DOMAIN/vmui"

}

if ! declare -F "${1:-}" > /dev/null; then
    echo "Usage: $0 {start|clean|traffic|kubectl}" >&2
    exit 1
fi

"$1" "${@:2}"
