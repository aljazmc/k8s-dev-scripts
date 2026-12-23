# k8s-dev-scripts

[![license: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)
[![Kubernetes: 1.37 via kubeadm](https://img.shields.io/badge/Kubernetes-1.37%20via%20kubeadm-326ce5?logo=kubernetes&logoColor=white)](#how-it-works)
[![cluster: one Docker container, containerd inside](https://img.shields.io/badge/cluster-one%20Docker%20container%2C%20containerd%20inside-2496ed?logo=docker&logoColor=white)](#how-it-works)
[![ingress: Traefik → *.localhost](https://img.shields.io/badge/ingress-Traefik%20%E2%86%92%20%2A.localhost-24a1c1?logo=traefikproxy&logoColor=white)](#environments)
[![web: Django · Drupal 11 · Joomla · LAMP · Laravel · Moodle · WordPress](https://img.shields.io/badge/web-Django%20%C2%B7%20Drupal%2011%20%C2%B7%20Joomla%20%C2%B7%20LAMP%20%C2%B7%20Laravel%20%C2%B7%20Moodle%20%C2%B7%20WordPress-0a7bbb)](#environments)
[![databases: MariaDB 13.1 · PostgreSQL 19](https://img.shields.io/badge/databases-MariaDB%2013.1%20%C2%B7%20PostgreSQL%2019-003545?logo=mariadb&logoColor=white)](#environments)
[![monitoring: VictoriaMetrics 1.158 · Grafana 13.4](https://img.shields.io/badge/monitoring-VictoriaMetrics%201.158%20%C2%B7%20Grafana%2013.4-f46800?logo=grafana&logoColor=white)](#environments)
[![host needs: only Bash + Docker, no kubectl](https://img.shields.io/badge/host%20needs-only%20Bash%20%2B%20Docker%2C%20no%20kubectl-555555)](#requirements)
[![resources: 4 GB RAM · 5–15 GB disk](https://img.shields.io/badge/resources-4%20GB%20RAM%20%C2%B7%205%E2%80%9315%20GB%20disk-d97706)](#requirements)
[![security: local experiments only](https://img.shields.io/badge/security-local%20experiments%20only-b60205)](#environments)
[![run: ./project.sh start](https://img.shields.io/badge/run-.%2Fproject.sh%20start-333333?logo=gnubash&logoColor=white)](#usage)
[![platform: GNU/Linux](https://img.shields.io/badge/platform-GNU%2FLinux-fcc624?logo=linux&logoColor=white)](#requirements)
[![lint: ShellCheck](https://img.shields.io/badge/lint-ShellCheck-4b5563)](CONTRIBUTING.md)
[![Conventional Commits: 1.0.0](https://img.shields.io/badge/Conventional%20Commits-1.0.0-fe5196?logo=conventionalcommits&logoColor=white)](CONTRIBUTING.md#commits)
[![Last commit](https://img.shields.io/github/last-commit/aljazmc/k8s-dev-scripts?logo=github&logoColor=white)](https://github.com/aljazmc/k8s-dev-scripts/commits/main)

**Web development environments in Kubernetes, each started with a single command.**
Choose Django, Drupal, Joomla, LAMP, Laravel, Moodle or WordPress. `./project.sh start` runs it in
[Kubernetes](https://kubernetes.io/), and can monitor it with VictoriaMetrics and
Grafana. Kubernetes itself runs in a Docker container, so Docker is the only
requirement on the host.

These are the web environments of
[docker-dev-scripts](https://github.com/aljazmc/docker-dev-scripts), adapted for
learning and experimenting with Kubernetes using familiar software. For everyday
work, the Docker Compose versions are lighter. [k3s-dev-scripts](https://github.com/aljazmc/k3s-dev-scripts) provides the
same environments in k3s, a lightweight Kubernetes distribution. This repository
uses upstream Kubernetes, set up with its own tool `kubeadm`, with nearly every
component running in a pod that can be inspected.

## Quick start

```sh
git clone https://github.com/aljazmc/k8s-dev-scripts.git
cd k8s-dev-scripts/lamp-dev       # or any other environment
./project.sh start
cd ../victoriametrics-lab         # optional monitoring
./project.sh start
./project.sh traffic              # generate a few minutes of visits to populate the graphs
```

The first start takes a few minutes, mostly for downloads; subsequent starts take
seconds. Open http://lamp-dev.localhost for the site and
http://victoriametrics-lab.localhost for Grafana, where `victoriametrics-lab` is both
the user name and the password.

The site is served from the files in `lamp-dev/`: edit one and reload the page.
Replace the example with your own project and run `./project.sh start` again;
existing files are kept. All files are owned by your user, not by root.

## Requirements

- GNU/Linux with Bash and a running [Docker](https://docs.docker.com/engine/install/)
- 4 GB of free memory for a few environments; Kubernetes alone takes about 1 GB
- about 15 GB of disk space for all environments, or 5 GB for one

There is no need to install Kubernetes or `kubectl`, or to edit `/etc/hosts`: browsers
resolve every name ending in `.localhost` to the local machine.

## Environments

Each environment's `README.md` lists its passwords and additional commands.

| Environment | Contents | Address |
| --- | --- | --- |
| [django-dev](django-dev/) | Django, PostgreSQL, Adminer | http://django-dev.localhost |
| [drupal-dev](drupal-dev/) | Drupal 11, MariaDB, phpMyAdmin | http://drupal-dev.localhost/user/login |
| [joomla-dev](joomla-dev/) | Joomla, MariaDB, phpMyAdmin | http://joomla-dev.localhost |
| [lamp-dev](lamp-dev/) | Apache, PHP 8.6, MariaDB, phpMyAdmin | http://lamp-dev.localhost |
| [laravel-dev](laravel-dev/) | Laravel, MariaDB, phpMyAdmin, Node.js | http://laravel-dev.localhost |
| [moodle-dev](moodle-dev/) | Moodle 5.3, MariaDB, phpMyAdmin | http://moodle-dev.localhost |
| [wordpress-dev](wordpress-dev/) | WordPress, MariaDB, phpMyAdmin, Node.js | http://wordpress-dev.localhost |
| **Monitoring** | | |
| [victoriametrics-lab](victoriametrics-lab/) | VictoriaMetrics, Grafana | http://victoriametrics-lab.localhost |

phpMyAdmin and Adminer are served at the host name prefixed with `phpmyadmin.` or
`adminer.`, for example http://phpmyadmin.lamp-dev.localhost.

> [!WARNING]
> The passwords are easy to guess, and the Kubernetes container is privileged, which means
> it has full access to the host. The environments are intended for local
> experiments only, and the sites are reachable only from the local machine. Never
> use them on a server.

## Usage

Run the commands in the environment's directory.

| Command | Description |
| --- | --- |
| `./project.sh start` | Sets up the environment and runs it. |
| `./project.sh clean` | Removes the environment without asking for confirmation. |
| `./project.sh kubectl …` | Runs `kubectl` in the environment's namespace. |
| `./project.sh composer …`, `phpunit`, `wp`, `manage` and others | Run a tool in the pods; see the environment's `README.md`. |

> [!CAUTION]
> `./project.sh clean` also removes **your own files and databases**: everything in
> the environment's directory except `project.sh`, `Dockerfile` and `README.md`, as
> well as its namespace in the cluster. It does not ask for confirmation. When the
> last environment is cleaned, the cluster is removed as well.

### Several at once

All environments share one cluster and one port, so as many can run at once as
memory allows. Each has its own namespace and host name.

### Ports

The cluster uses port 80 on the host for all environments. If that port is in use,
for example by the k3s-dev-scripts cluster, choose another one when starting the
first environment:

```sh
HTTP_PORT=8000 ./project.sh start   # the site on http://lamp-dev.localhost:8000
```

The cluster records the port, so `HTTP_PORT` is needed only on the first start. To
change it later, run `clean` in every environment first.

### Stopping and starting

```sh
docker stop k8s-dev     # stop everything, keeping your files and databases
./project.sh start      # start the cluster again, with all its environments
```

Kubernetes then needs just under a minute before the sites respond; `start` waits
for it.

The cluster does not start automatically with the host, so run `start` after a reboot as well.

## Looking around in Kubernetes

`./project.sh kubectl` accepts any `kubectl` command:

```sh
./project.sh kubectl get all                          # what runs in this environment
./project.sh kubectl get pods --all-namespaces        # what runs in all environments
./project.sh kubectl logs deploy/web --follow         # follow Apache's log in lamp-dev
./project.sh kubectl exec -it deploy/web -- bash      # open a shell in its pod
./project.sh kubectl describe pod -l app=database     # find out why a pod does not start
./project.sh kubectl scale deploy/phpmyadmin --replicas 0   # stop phpMyAdmin
./project.sh kubectl delete pod -l app=web            # delete a pod and watch Kubernetes replace it
```

Kubernetes itself also runs in pods, in the namespace `kube-system`:

```sh
./project.sh kubectl --namespace kube-system get pods            # the control plane, the DNS, Traefik
./project.sh kubectl --namespace kube-system logs deploy/traefik # the log of the ingress
docker exec k8s-dev cat /kind/kubeadm.conf                       # what kubeadm made the cluster from
docker exec k8s-dev ls /etc/kubernetes/manifests                 # the pods of the control plane
```

Then edit `k8s.yml` and run `./project.sh start` to apply it. Suggested experiments:
two replicas of the web server, a memory limit, or an additional environment variable.

## How it works

An environment is a directory containing up to three files; git ignores everything else.

| File | Purpose |
| --- | --- |
| `project.sh` | Writes `k8s.yml` and the example, installs their dependencies and runs them. |
| `Dockerfile` | Builds the image; `joomla-dev`, `moodle-dev` and `wordpress-dev` use prebuilt images instead. |
| `README.md` | Documents the environment. |

`start`:

1. creates the Docker container `k8s-dev`, if there is none, from
   [kindest/node](https://hub.docker.com/r/kindest/node), the image of
   [kind](https://kind.sigs.k8s.io/), and in it a cluster of one node with `kubeadm`,
   a network for the pods, storage for their volumes, and
   [Traefik](https://traefik.io/traefik/), which passes the requests on
2. writes `k8s.yml` and applies it
3. builds the image with Docker, if there is a `Dockerfile`, and imports it into the
   cluster
4. installs the project with the tools in the pods

```mermaid
flowchart LR
    browser([Browser]) -->|"port 80"| traefik
    subgraph k8s-dev [Docker container k8s-dev]
        traefik[Traefik]
        subgraph env [Namespace lamp-dev]
            web[web] --> database[(database)]
            phpmyadmin[phpmyadmin] --> database
            tools[tools]
        end
        subgraph lab [Namespace victoriametrics-lab]
            grafana[Grafana] --> vm[VictoriaMetrics]
        end
        traefik -->|lamp-dev.localhost| web
        traefik -->|phpmyadmin.lamp-dev.localhost| phpmyadmin
        traefik -->|victoriametrics-lab.localhost| grafana
        vm -.->|monitors| env
    end
    files[/"Your files in lamp-dev/"/] --- web
    files --- tools
```

For readers familiar with Docker Compose, the Kubernetes equivalents are:

| Docker Compose | Kubernetes, in `k8s.yml` |
| --- | --- |
| project | `Namespace` |
| service | `Deployment`, which keeps a pod running, and `Service`, which gives it a stable name |
| `ports` | `Ingress`, which routes requests to a service by host name |
| `volumes` with a name | `PersistentVolumeClaim` |
| `volumes` with a directory | `hostPath` |
| `environment` with passwords | `Secret` |
| `healthcheck` | `readinessProbe` |
| `docker compose run --rm composer` | `kubectl exec` in the pod `tools` |

Your files reach the pods in two steps: the container `k8s-dev` mounts this
repository at the same path as on the host, and the pods mount their directory from
there. For this reason, all environments must reside in the same repository. The
databases and the cluster's images are stored in the Docker volume `k8s-dev`.

Image versions are pinned in `project.sh`, so an environment is set up identically
over time. `k8s.yml` keeps the versions it was written with: after updating
`project.sh`, delete it and run `start` again.

## Troubleshooting

`start` stops at the first error, so the last message printed is the one to
address. Then run `./project.sh start` again. These commands provide more detail:

```sh
./project.sh kubectl get pods
./project.sh kubectl get events --sort-by .lastTimestamp
docker logs k8s-dev
```

| Symptom | Solution |
| --- | --- |
| `permission denied while trying to connect to the docker API` | Add your user to the `docker` group and log in again; see [Docker's post-installation guide](https://docs.docker.com/engine/install/linux-postinstall/). |
| `failed to connect to the docker API` | Start Docker, for example with `sudo systemctl start docker`. |
| `port is already allocated` or `address already in use` | Stop the process using port 80, or choose another port with `HTTP_PORT`; see [Ports](#ports). |
| `The cluster k8s-dev uses port …, not HTTP_PORT=…` | The port is fixed when the cluster is created. Omit `HTTP_PORT` to keep it. |
| `The cluster k8s-dev was created for the environments in another directory` | The repository was moved, or there are two copies of it. Follow the instructions in the message. |
| `The cluster is not ready after 5 minutes` | Run `start` again; on the first start, Traefik has to be downloaded. Then check `docker logs k8s-dev` and `./project.sh kubectl --namespace kube-system get pods`. |
| A pod is in `ImagePullBackOff` | The image cannot be downloaded. Check the network connection; Docker Hub also rate-limits downloads. Kubernetes retries automatically. |
| A pod is `Evicted` or `Pending` | Less than 1 GB of disk space is left. Free some space and wait a few minutes. |
| `… does not answer yet` at the end of `start` | The pods are running, but the site does not respond. Check its log, for example with `./project.sh kubectl logs deploy/web`. |
| `404 page not found` | No site matches that host name. Check it with `./project.sh kubectl get ingress`. |
| The name `….localhost` cannot be resolved | Some programs do not resolve such names, although browsers and curl do. Add the name to `/etc/hosts` after `127.0.0.1`. |

To remove everything, even when the scripts cannot: `docker rm -fv k8s-dev && docker
volume rm k8s-dev`. This deletes the databases of all environments, but not the files
in their directories.

## License

The scripts are released under the [MIT License](LICENSE). The software they
download is subject to its own licenses, listed in each environment's `README.md`. Kubernetes and kind are under the
[Apache License 2.0](https://github.com/kubernetes/kubernetes/blob/master/LICENSE), Traefik
is under the [MIT License](https://github.com/traefik/traefik/blob/master/LICENSE.md).
