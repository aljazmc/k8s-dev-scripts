#!/bin/bash

set -euo pipefail

## Variables

PROJECT_NAME=$(basename "$PWD") ## PROJECT_NAME = parent directory, also the namespace and the host name
PROJECT_UID=$(id -u)
PROJECT_GID=$(id -g)
CLUSTER=k8s-dev ## the container with Kubernetes, shared by all environments
NODE_IMAGE_VERSION=v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5 ## kindest/node, with the digest of the release of kind
TRAEFIK_VERSION=v3.8.2
MOODLE_VERSION=5.3.2
MOODLE_CS_VERSION=3.10.0
## MoodleHQ's image for developing Moodle: PHP with every extension Moodle uses, Apache, Composer and Node.js
MOODLE_IMAGE=moodlehq/moodle-php-apache:8.4@sha256:b2a3abb49f6912064fd3a167d90234850f3b54757bad63faedc86b374e036ed8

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

clean() {

    if [[ ! project.sh -ef $0 ]]; then
        echo "clean removes the files of the current directory, so run it in the one of project.sh." >&2
        exit 1
    fi

    if docker container inspect "$CLUSTER" > /dev/null 2>&1; then
        cluster
        [[ ! -f k8s.yml ]] || kubectl delete --ignore-not-found --filename - < k8s.yml
        if [[ -z $(kubectl get namespaces --selector app.kubernetes.io/part-of=k8s-dev-scripts --output name < /dev/null) ]]; then
            echo "Removing the cluster $CLUSTER, as nothing else runs in it."
            remove_cluster
        fi
    fi

    find . -mindepth 1 -maxdepth 1 \
        | sed "
            /Dockerfile/d;
            /project.sh/d;
            /README.md/d;
        " \
        | xargs -I {} rm -rf {}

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
    MARIADB_ROOT_PASSWORD: "$PROJECT_NAME"
    MARIADB_DATABASE: "$PROJECT_NAME"
    MARIADB_USER: "$PROJECT_NAME"
    MARIADB_PASSWORD: "$PROJECT_NAME"
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
    name: database
    namespace: $PROJECT_NAME
spec:
    accessModes: [ ReadWriteOnce ]
    resources: { requests: { storage: 2Gi } }
---
apiVersion: apps/v1
kind: Deployment
metadata:
    name: database
    namespace: $PROJECT_NAME
spec:
    selector:
        matchLabels: { app: database }
    strategy: { type: Recreate }
    template:
        metadata:
            labels: { app: database }
        spec:
            containers:
                - name: database
                  image: mariadb:13.1.2-ubi
                  envFrom: [ { secretRef: { name: credentials } } ]
                  ports: [ { containerPort: 3306 } ]
                  readinessProbe:
                      exec: { command: [ healthcheck.sh, --connect, --innodb_initialized ] }
                      periodSeconds: 5
                      timeoutSeconds: 5
                  volumeMounts: [ { name: data, mountPath: /var/lib/mysql } ]
            volumes:
                - name: data
                  persistentVolumeClaim: { claimName: database }
---
apiVersion: v1
kind: Service
metadata:
    name: database
    namespace: $PROJECT_NAME
spec:
    selector: { app: database }
    ports:
        - port: 3306
          targetPort: 3306
---
apiVersion: apps/v1
kind: Deployment
metadata:
    name: phpmyadmin
    namespace: $PROJECT_NAME
spec:
    selector:
        matchLabels: { app: phpmyadmin }
    strategy: { type: Recreate }
    template:
        metadata:
            labels: { app: phpmyadmin }
        spec:
            enableServiceLinks: false
            containers:
                - name: phpmyadmin
                  image: phpmyadmin/phpmyadmin:5.2.3
                  env: [ { name: PMA_HOST, value: database } ]
                  ports: [ { containerPort: 80 } ]
                  readinessProbe: { tcpSocket: { port: 80 }, periodSeconds: 5 }
---
apiVersion: v1
kind: Service
metadata:
    name: phpmyadmin
    namespace: $PROJECT_NAME
spec:
    selector: { app: phpmyadmin }
    ports:
        - port: 80
          targetPort: 80
---
apiVersion: apps/v1
kind: Deployment
metadata:
    name: moodle
    namespace: $PROJECT_NAME
spec:
    selector:
        matchLabels: { app: moodle }
    strategy: { type: Recreate }
    template:
        metadata:
            labels: { app: moodle }
        spec:
            enableServiceLinks: false
            initContainers:
                ## the service leads to the database only once that is ready; attempts before that may hang
                - name: wait-for-database
                  image: mariadb:13.1.2-ubi
                  command: [ bash, -c, "until timeout 2 bash -c ': < /dev/tcp/database/3306' 2> /dev/null; do sleep 2; done" ]
            containers:
                ## the entrypoint of the image sets PHP and Apache up as root; Apache then serves
                ## the site as www-data, given your user and group id, so the files it creates are owned by you
                - name: moodle
                  image: $MOODLE_IMAGE
                  args: [ bash, -c, "groupmod -o -g $PROJECT_GID www-data && usermod -o -u $PROJECT_UID www-data && exec apache2-foreground" ]
                  workingDir: /var/www/html
                  env:
                      ## Moodle serves the site from public/; its code and moodledata/ stay out of reach
                      - { name: APACHE_DOCUMENT_ROOT, value: /var/www/html/public }
                  ports: [ { containerPort: 80 } ]
                  readinessProbe: { tcpSocket: { port: 80 }, periodSeconds: 3 }
                  volumeMounts:
                      - { name: project, mountPath: /var/www/html }
            volumes:
                - name: project
                  hostPath: { path: "$PWD", type: Directory }
---
apiVersion: v1
kind: Service
metadata:
    name: moodle
    namespace: $PROJECT_NAME
spec:
    selector: { app: moodle }
    ports:
        - port: 80
          targetPort: 80
---
apiVersion: apps/v1
kind: Deployment
metadata:
    name: tools
    namespace: $PROJECT_NAME
spec:
    selector:
        matchLabels: { app: tools }
    strategy: { type: Recreate }
    template:
        metadata:
            labels: { app: tools }
        spec:
            ## your user and group id, so the files it creates are owned by you
            securityContext: { runAsUser: $PROJECT_UID, runAsGroup: $PROJECT_GID }
            enableServiceLinks: false
            terminationGracePeriodSeconds: 0 ## sleep ignores the request to stop
            containers:
                ## waits for the commands of project.sh: Composer, PHPUnit and the command line of Moodle
                - name: moodle
                  image: $MOODLE_IMAGE
                  command: [ sleep, infinity ]
                  workingDir: /var/www/html
                  env:
                      - { name: COMPOSER_HOME, value: "/tmp/composer" }
                      - { name: COMPOSER_ROOT_VERSION, value: "$MOODLE_VERSION" }
                      - { name: HOME, value: "/tmp" }
                  volumeMounts:
                      - { name: project, mountPath: /var/www/html }
                ## the scheduled and ad hoc tasks of Moodle, every minute as cron would run them, once it is installed
                - name: cron
                  image: $MOODLE_IMAGE
                  command: [ bash, -c, "while true; do ! php admin/cli/cfg.php --name=version > /dev/null 2>&1 || php admin/cli/cron.php > /dev/null; sleep 60; done" ]
                  workingDir: /var/www/html
                  volumeMounts:
                      - { name: project, mountPath: /var/www/html }
            volumes:
                - name: project
                  hostPath: { path: "$PWD", type: Directory }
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
                    backend: { service: { name: moodle, port: { number: 80 } } }
        - host: phpmyadmin.$PROJECT_NAME.localhost
          http:
              paths:
                  - path: /
                    pathType: Prefix
                    backend: { service: { name: phpmyadmin, port: { number: 80 } } }
EOF
    fi

}

gitignore() {

    ## Moodle has its own .gitignore, with config.php, vendor/ and node_modules/
    if ! grep -qx "## $PROJECT_NAME" .gitignore 2> /dev/null; then
        cat << EOF >> .gitignore

## $PROJECT_NAME

/k8s.yml
/moodledata
/phpunitdata
/.phpunit.cache
EOF
    fi

}

config() {

    ## the PHPUnit settings use a database table prefix and a data folder of their own
    if [[ ! -f config.php ]]; then
        cat << EOF > config.php
<?php  // Moodle configuration file

unset(\$CFG);
global \$CFG;
\$CFG = new stdClass();

\$CFG->dbtype    = 'mariadb';
\$CFG->dblibrary = 'native';
\$CFG->dbhost    = 'database';
\$CFG->dbname    = '$PROJECT_NAME';
\$CFG->dbuser    = '$PROJECT_NAME';
\$CFG->dbpass    = '$PROJECT_NAME';
\$CFG->prefix    = 'mdl_';
\$CFG->dboptions = ['dbcollation' => 'utf8mb4_unicode_ci'];

\$CFG->wwwroot   = '$SITE_URL';
\$CFG->dataroot  = '/var/www/html/moodledata';
\$CFG->admin     = 'admin';
\$CFG->routerconfigured = false;

\$CFG->directorypermissions = 02777;

\$CFG->phpunit_prefix   = 'phpu_';
\$CFG->phpunit_dataroot = '/var/www/html/phpunitdata';

// development: show every message, do not cache the theme and the JavaScript,
\$CFG->debug = (E_ALL);
\$CFG->debugdisplay = 1;
\$CFG->cachejs = false;
\$CFG->themedesignermode = true;
// and never send an email
\$CFG->noemailever = true;

require_once(__DIR__ . '/lib/setup.php');

// There is no php closing tag in this file,
// it is intentional because it prevents trailing whitespace problems!
EOF
    fi

}

composer() {

    run tools/moodle composer "$@"

}

phpunit() {

    ## the first run installs Moodle's test site, with phpu_ tables and phpunitdata/
    run tools/moodle sh -c 'php public/admin/tool/phpunit/cli/util.php --diag > /dev/null \
        || php public/admin/tool/phpunit/cli/init.php; exec vendor/bin/phpunit "$@"' phpunit "$@"

}

autoload() {

    composer dump-autoload -o

}

install() {

    if [[ ! -f composer.json ]]; then

        ## composer create-project needs an empty directory; the README.md of this environment stays
        rm -rf moodle
        composer create-project --no-install --no-interaction moodle/moodle moodle "$MOODLE_VERSION"
        cp -a --update=none moodle/. .
        rm -rf moodle

        composer config allow-plugins.dealerdirect/phpcodesniffer-composer-installer true
        composer require --dev "moodlehq/moodle-cs:$MOODLE_CS_VERSION"

    else

        composer install

    fi

    mkdir -p moodledata phpunitdata

}

installed() {

    run tools/moodle php admin/cli/cfg.php --name=version > /dev/null 2>&1 < /dev/null

}

start() {

    cluster
    manifest
    apply
    await tools/moodle
    install
    gitignore
    config
    rollout database phpmyadmin

    ## the site is empty until Moodle installs its tables
    if ! installed; then
        echo "Installing Moodle into the database, which takes a few minutes."
        run tools/moodle php admin/cli/install_database.php \
            --agree-license \
            --lang=en \
            --fullname="$PROJECT_NAME" \
            --shortname="$PROJECT_NAME" \
            --summary="$PROJECT_NAME" \
            --adminuser="$PROJECT_NAME" \
            --adminpass="$PROJECT_NAME" \
            --adminemail=foo@bar.com \
            --supportemail=foo@bar.com < /dev/null
    fi

    rollout moodle tools

    echo "Site: $SITE_URL ($PROJECT_NAME / $PROJECT_NAME)  phpMyAdmin: http://phpmyadmin.$PROJECT_NAME.$DOMAIN"

}

if ! declare -F "${1:-}" > /dev/null; then
    echo "Usage: $0 {start|clean|autoload|composer|phpunit|kubectl}" >&2
    exit 1
fi

"$1" "${@:2}"
