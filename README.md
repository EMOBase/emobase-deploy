# EMOBase deploy scripts and configurations

Requirements:
- docker
- docker compose
- a public domain with SSL

## Start the services

```bash
bash init.sh
docker compose run --rm setup-directus
docker compose run --rm setup-blast
docker compose run --rm setup-jbrowse2
docker compose up -d --wait
```

For Tcas, replace `docker compose` with `docker compose -f compose.yml -f compose.tcas.yml`

## Remove all docker containers and their data

This is DANGEROUS!

```bash
docker compose --profile '*' down -v
```



## Snapshot and restore elasticsearch

Snapshot

```
mkdir es_bk
chmod o+w es_bk
curl -X PUT "http://localhost:9200/_snapshot/ibb" -d '{
    "type": "fs",
    "settings": {
      "location": "/es-bk",
      "compress": true
    }
  }'
curl -X PUT "http://localhost:9200/_snapshot/ibb/full_backup_20260425?wait_for_completion=true"  -d '{
    "indices": "*",
    "include_global_state": true
  }'
```

Copy `es_bk`

```
rsync -avz /source/path/es_bk/ /dest/path/es_bk
```

Restore

```
curl -X PUT "http://localhost:9202/_snapshot/ibb" \
  -H "Content-Type: application/json" \
  -d '{
    "type": "fs",
    "settings": {
      "location": "/es-bk"
    }
  }'
curl -X POST "http://localhost:9202/_snapshot/ibb/full_backup_20260425/_restore?wait_for_completion=true" \
  -H "Content-Type: application/json" \
  -d '{
    "indices": "*",
    "include_global_state": true
  }'
```

## Back up and restore Directus and Keycloak

Directus keeps its database in MySQL and its uploads in the `directus-data`
volume. Keycloak keeps its realm data in the same MySQL container. Stop the
affected container before restoring it, and restore Keycloak only into the same
Keycloak version.

### Directus

```
# Replace ibbv2-mysql-1, ibbv2-directus-1 and ibbv2_directus-data with the actual running names.
# 1. Backup
docker exec ibbv2-mysql-1 sh -c \
  'exec mysqldump -uroot -p"$MYSQL_ROOT_PASSWORD" --single-transaction --quick --routines --triggers directus' \
  > directus.sql

docker run --rm \
  -v ibbv2_directus-data:/from:ro \
  -v "$PWD":/to \
  alpine sh -c 'tar czf /to/directus-uploads.tgz -C /from .'

# 2. Copy
rsync -avz directus.sql directus-uploads.tgz /dest/path/

# 3. Restore
docker stop ibbv2-directus-1 2>/dev/null || true

docker exec -i ibbv2-mysql-1 sh -c \
  'exec mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e "DROP DATABASE IF EXISTS directus; CREATE DATABASE directus;"'

docker exec -i ibbv2-mysql-1 sh -c \
  'exec mysql -uroot -p"$MYSQL_ROOT_PASSWORD" directus' \
  < directus.sql

docker run --rm \
  -v ibbv2_directus-data:/to \
  -v "$PWD":/from \
  alpine sh -c 'rm -rf /to/* /to/.[!.]* /to/..?* 2>/dev/null || true; tar xzf /from/directus-uploads.tgz -C /to'

docker start ibbv2-directus-1
```

### Keycloak

```
# Replace ibbv2-mysql-1 and ibbv2-keycloak-1 with the actual running names.
# 1. Backup
docker exec ibbv2-mysql-1 sh -c \
  'exec mysqldump -uroot -p"$MYSQL_ROOT_PASSWORD" --single-transaction --quick --routines --triggers keycloak' \
  > keycloak.sql

# 2. Copy
rsync -avz keycloak.sql /dest/path/

# 3. Restore (same Keycloak version only)
docker stop ibbv2-keycloak-1 2>/dev/null || true

docker exec -i ibbv2-mysql-1 sh -c \
  'exec mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e "DROP DATABASE IF EXISTS keycloak; CREATE DATABASE keycloak;"'

docker exec -i ibbv2-mysql-1 sh -c \
  'exec mysql -uroot -p"$MYSQL_ROOT_PASSWORD" keycloak' \
  < keycloak.sql

docker start ibbv2-keycloak-1
```
