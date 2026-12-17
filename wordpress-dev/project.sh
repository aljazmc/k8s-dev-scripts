#!/bin/bash

set -euo pipefail

## Variables

PROJECT_NAME=$(basename "$PWD") ## PROJECT_NAME = parent directory, also the namespace and the host name
PROJECT_UID=$(id -u)
PROJECT_GID=$(id -g)
CLUSTER=k8s-dev ## the container with Kubernetes, shared by all environments
NODE_IMAGE_VERSION=v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5 ## kindest/node, with the digest of the release of kind
TRAEFIK_VERSION=v3.8.2
PHP_VERSION=8.6.0
WORDPRESS_VERSION=7.2.0
WPCLI_VERSION=3.0.1
YARN_VERSION=4.19.0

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
apiVersion: v1
kind: ConfigMap
metadata:
    name: listen
    namespace: $PROJECT_NAME
data:
    listen.conf: |
        ## Apache listens on port 80 already
        $([[ $HTTP_PORT == 80 ]] || echo "Listen $HTTP_PORT")
---
apiVersion: apps/v1
kind: Deployment
metadata:
    name: wordpress
    namespace: $PROJECT_NAME
spec:
    selector:
        matchLabels: { app: wordpress }
    strategy: { type: Recreate }
    template:
        metadata:
            labels: { app: wordpress }
        spec:
            ## your user and group id, so the files it creates are owned by you
            securityContext: { runAsUser: $PROJECT_UID, runAsGroup: $PROJECT_GID }
            enableServiceLinks: false
            ## WordPress calls itself by its URL, so this name is the pod itself and Apache listens on that port too
            hostAliases: [ { ip: 127.0.0.1, hostnames: [ $PROJECT_NAME.localhost ] } ]
            containers:
                - name: wordpress
                  image: wordpress:$WORDPRESS_VERSION-php${PHP_VERSION%.*}-apache
                  workingDir: /var/www/html
                  env:
                      - { name: WORDPRESS_DB_HOST, value: "database" }
                      - { name: WORDPRESS_DB_USER, value: "$PROJECT_NAME" }
                      - { name: WORDPRESS_DB_PASSWORD, value: "$PROJECT_NAME" }
                      - { name: WORDPRESS_DB_NAME, value: "$PROJECT_NAME" }
                  ports: [ { containerPort: 80 } ]
                  readinessProbe:
                      ## the entrypoint writes wp-config.php after copying WordPress
                      exec: { command: [ test, -f, /var/www/html/wp-config.php ] }
                      periodSeconds: 3
                  volumeMounts:
                      - { name: project, mountPath: /var/www/html }
                      - { name: listen, mountPath: /etc/apache2/conf-enabled/zz-listen.conf, subPath: listen.conf }
            volumes:
                - name: project
                  hostPath: { path: "$PWD", type: Directory }
                - name: listen
                  configMap: { name: listen }
---
apiVersion: v1
kind: Service
metadata:
    name: wordpress
    namespace: $PROJECT_NAME
spec:
    selector: { app: wordpress }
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
                ## waits for the commands of project.sh
                - name: composer
                  image: composer:2.11.4
                  command: [ sleep, infinity ]
                  workingDir: /app
                  env:
                      - { name: COMPOSER_HOME, value: "/tmp/composer" }
                  volumeMounts:
                      - { name: project, mountPath: /app }
                - name: node
                  image: aljazmc/node-alpine:26.13.1
                  command: [ sleep, infinity ]
                  workingDir: /app
                  env:
                      - { name: HOME, value: "/app" }
                      - { name: NODE_ENV, value: "development" }
                  volumeMounts:
                      - { name: project, mountPath: /app }
                - name: wpcli
                  image: wordpress:cli-$WPCLI_VERSION-php${PHP_VERSION%.*}
                  command: [ sleep, infinity ]
                  workingDir: /var/www/html
                  env:
                      - { name: HOME, value: "/tmp" }
                      - { name: WORDPRESS_DB_HOST, value: "database" }
                      - { name: WORDPRESS_DB_USER, value: "$PROJECT_NAME" }
                      - { name: WORDPRESS_DB_PASSWORD, value: "$PROJECT_NAME" }
                      - { name: WORDPRESS_DB_NAME, value: "$PROJECT_NAME" }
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
                    backend: { service: { name: wordpress, port: { number: 80 } } }
        - host: phpmyadmin.$PROJECT_NAME.localhost
          http:
              paths:
                  - path: /
                    pathType: Prefix
                    backend: { service: { name: phpmyadmin, port: { number: 80 } } }
EOF
    fi

}

composerjson() {

    if [[ ! -f composer.json ]]; then
        cat << EOF > composer.json
{
    "name": "$PROJECT_NAME/$PROJECT_NAME",
    "type": "project",
    "config": {
        "allow-plugins": {
            "dealerdirect/phpcodesniffer-composer-installer": true
        },
        "platform": {
            "php": "$PHP_VERSION"
        }
    }
}
EOF
    fi

}

configphpunit() {

    if [[ ! -f phpunit.xml ]]; then
        cat << 'EOF' > phpunit.xml
<?xml version="1.0" encoding="UTF-8"?>
<phpunit xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
         xsi:noNamespaceSchemaLocation="vendor/phpunit/phpunit/phpunit.xsd"
         bootstrap="vendor/autoload.php"
         cacheDirectory=".phpunit.cache"
         colors="true">
    <testsuites>
        <testsuite name="default">
            <directory>tests/php</directory>
        </testsuite>
    </testsuites>
    <source>
        <include>
            <directory>src</directory>
        </include>
    </source>
</phpunit>
EOF
    fi

}

configphpunitwatcher() {

    if [[ ! -f phpunit-watcher.yml ]]; then
        cat << EOF > phpunit-watcher.yml
watch:
    directories:
        - src
        - tests
    fileMask: '*.php'
    notifications:
        passingTests: false
    phpunit:
        binaryPath: vendor/bin/phpunit
        arguments: '--stop-on-failure'
        timeout: 180
EOF
    fi

}

gitignore() {

    if [[ ! -f .gitignore ]]; then
        cat << EOF > .gitignore
## Kubernetes related

/k8s.yml

## Node/JavaScript related

/.cache
/.config
/.eslintrc.mjs
/.npm
/.pnp.cjs
/.yarn
/.yarnrc
/.yarnrc.yml
/jest.config.js
/node_modules
/package.json
/tsconfig.json
/yarn.lock

## PHP related

/.phpdoc
/.phpunit.cache
/composer.json
/composer.lock
/phpcs.xml
/phpunit-watcher.yml
/phpunit.xml
/vendor

## WordPress related

.htaccess
index.php
license.txt
readme.html
wp-activate.php
wp-admin/
wp-blog-header.php
wp-comments-post.php
wp-config-docker.php
wp-config-sample.php
wp-config.php
wp-content/
wp-cron.php
wp-includes/
wp-links-opml.php
wp-load.php
wp-login.php
wp-mail.php
wp-settings.php
wp-signup.php
wp-trackback.php
xmlrpc.php
EOF
    fi

}

yarninit() {

    ## yarn init also creates these files, remove the ones that did not exist before
    local extras=(.editorconfig .gitattributes .git README.md) created=() file

    for file in "${extras[@]}"; do
        [[ -e $file ]] || created+=("$file")
    done

    run tools/node corepack yarn@$YARN_VERSION init

    for file in "${created[@]}"; do
        rm -rf "./$file"
    done

}

composer() {

    run tools/composer composer "$@"

}

phpunit() {

    run tools/wpcli vendor/bin/phpunit "$@"

}

watch() {

    ## runs the tests again whenever a file changes
    run tools/wpcli vendor/bin/phpunit-watcher watch "$@"

}

wp() {

    ## WP-CLI: ./project.sh wp plugin list
    run tools/wpcli wp "$@"

}

yarn() {

    run tools/node yarn "$@"

}

autoload() {

    composer dump-autoload -o

}

install() {

    if [[ ! -d src ]]; then

        ## Creating directory structure
        mkdir -p {src/{assets/{ts,scss,fonts,img},parts,patterns,styles,templates},tests/{ts,php}}

        ## Setting up node related stuff
        yarninit

        ## Setting up php related stuff
        composerjson
        configphpunit

        composer require --dev \
            dealerdirect/phpcodesniffer-composer-installer:1.2.1 \
            squizlabs/php_codesniffer:3.13.6 \
            wp-coding-standards/wpcs:3.4.1 \
            sirbrillig/phpcs-variable-analysis:3.0.0 \
            phpcompatibility/phpcompatibility-wp:2.1.8 \
            phpunit/phpunit:13.5.2 \
            spatie/phpunit-watcher:1.25.0
        cp vendor/wp-coding-standards/wpcs/phpcs.xml.dist.sample phpcs.xml

    else

        composer install
        yarn install

    fi

    ## waits until the database is ready and WordPress is copied
    rollout database wordpress

    wp core is-installed 2> /dev/null || wp core install \
        --url="$SITE_URL" \
        --title="$PROJECT_NAME" \
        --admin_user="$PROJECT_NAME" \
        --admin_password="$PROJECT_NAME" \
        --admin_email=foo@bar.com \
        --skip-email

}

start() {

    cluster
    manifest
    apply
    configphpunitwatcher
    gitignore
    await tools/composer
    await tools/node
    await tools/wpcli
    install
    rollout phpmyadmin

    echo "Site: $SITE_URL  Administration: $SITE_URL/wp-admin  phpMyAdmin: http://phpmyadmin.$PROJECT_NAME.$DOMAIN"

}

if ! declare -F "${1:-}" > /dev/null; then
    echo "Usage: $0 {start|clean|autoload|composer|phpunit|watch|wp|yarn|kubectl}" >&2
    exit 1
fi

"$1" "${@:2}"
