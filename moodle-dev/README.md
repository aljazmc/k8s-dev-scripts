# moodle-dev

Development environment for the [Moodle](https://moodle.org) learning management system, in [Kubernetes](https://kubernetes.io).

It is the counterpart of [docker-dev-scripts/moodle-dev](https://github.com/aljazmc/docker-dev-scripts/tree/main/moodle-dev), with the same software.

## Usage

```sh
./project.sh start      # generate the project, install Moodle and start the services
./project.sh composer   # run Composer
./project.sh autoload   # regenerate the optimized Composer autoloader
./project.sh phpunit    # run Moodle's PHPUnit tests
./project.sh kubectl    # run kubectl in the namespace of this environment
./project.sh clean      # remove everything from the cluster, and all files here
```

`<name>` is the name of the directory that contains `project.sh`, e.g. `moodle-dev` (`PROJECT_NAME` in `project.sh`). It is also the namespace in the cluster and the host name.

| Service    | URL                                    | Credentials         |
| ---------- | -------------------------------------- | ------------------- |
| Moodle     | http://moodle-dev.localhost            | `<name>` / `<name>` |
| phpMyAdmin | http://phpmyadmin.moodle-dev.localhost | `root` / `<name>`   |

If port 80 is taken, choose another one for the cluster with `HTTP_PORT=8000 ./project.sh start`, and add it to the addresses, as in http://moodle-dev.localhost:8000. The cluster keeps it, see [Ports](../README.md#ports).

On the first run (no `composer.json` yet) `./project.sh start`:

1. starts the cluster, if it does not run yet, and the pods
2. generates the Composer-managed Moodle 5.3 project from `moodle/moodle`, with [moodle-cs](https://github.com/moodlehq/moodle-cs) (PHP_CodeSniffer rules for Moodle) and Moodle's own PHPUnit tooling
3. writes `config.php`, with development settings and those of PHPUnit
4. installs Moodle into the database once it is ready, which takes a few minutes

On subsequent runs it runs `composer install` instead, and installs Moodle only into an empty database. Existing files are never overwritten, so the project can be replaced with your own.

Moodle serves the site from `public/`, so its code, `config.php` and the data folder `moodledata/` are out of the web server's reach. Plugins go into their type's folder under `public/`, such as `public/local/<plugin>` or `public/theme/<theme>`.

## Commands

The first `phpunit` run installs Moodle's test site, with its own tables and `phpunitdata/`, which takes a few minutes.

```sh
./project.sh phpunit public/lib/tests/text_test.php
./project.sh composer exec phpcs -- public/local/<plugin>
./project.sh kubectl exec deploy/tools -c moodle -- php admin/cli/purge_caches.php
./project.sh kubectl exec deploy/tools -c moodle -- npx grunt amd --root=public/local/<plugin>
```

## In the cluster

`k8s.yml` describes everything in the namespace `<name>`. `start` generates it on the first run and applies it on every run, so you can edit it and run `start` again.

- `moodle`: Apache with PHP and Moodle, in MoodleHQ's image [`moodlehq/moodle-php-apache`](https://github.com/moodlehq/moodle-php-apache), with this directory mounted at `/var/www/html`
- `database`: MariaDB, with its data in the persistent volume `database`
- `phpmyadmin`: a web page for the database
- `tools`: a container with PHP, Composer and Node.js, which waits for your commands, and `cron`, which runs Moodle's scheduled and ad hoc tasks every minute

The `tools` pod runs with your user and group id, and Apache serves the site with them, so the files they create are owned by you.

## License

Moodle is free and open-source software licensed under the [GNU General Public License, version 3 or later](https://docs.moodle.org/dev/License).
