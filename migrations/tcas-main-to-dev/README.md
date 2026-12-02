# Migrating Tcas from `main` to `dev`

> **One-time production migration.** It is not a fresh deployment: it copies
> live data into a new stack and later stops the old site. Keycloak is not
> copied: it lives in the portal and the realm/client must be ready before the
> preflight check. Delete this folder once the migration is verified.

This runbook migrates the running Tcas deployment to the `dev` layout with
`emobase-infra`, while keeping the old stack available for rollback.

The old stack stays live while the new one is prepared:

|                 | Old stack                                              | New stack                                        |
| --------------- | ------------------------------------------------------ | ------------------------------------------------ |
| Compose project | `COMPOSE_PROJECT_NAME` from old `.env` (default `ibb`) | `tcas`                                           |
| Species site    | `HTTP_PORT` from old `.env` (default `9090`)           | `9092`                                           |
| Keycloak        | legacy, not copied                                     | portal Keycloak, public on 443                   |
| Elasticsearch   | old stack, `9202`                                      | infra, host port `9204`                          |
| Public URL      | `<TCAS_URL>`, served by the old stack                  | `<TCAS_URL>`, served by the new stack            |

The old checkout, project name, volumes and container names are not changed.
The new stack uses separate volumes and a separate Directus database.

The script reads the old project name, old HTTP port and data paths from
`OLD_SPECIES_DIR/.env`, then uses those values to locate the old stack and
configure the new one.

## 1. Preconditions

Stop before changing anything if any of these is false.

- The portal's default version has the Tcas assembly. Without it, the new site
  has no genomics, JBrowse2 or BLAST data.

- There is enough local disk for the two checkouts (`emobase-deploy` on `dev`
  and `emobase-infra`) and the local copies (`data/private`, `oba/`, the
  Directus uploads volume, MySQL dumps and the Elasticsearch snapshot).

- At least 3 GiB of RAM is available for the new setup (`emobase-infra` plus
  the Tcas stack). Check the `available` column of `free -h` before starting.

- The old data paths in `.env` exist and are readable.

- Docker/Compose access is available.

- Ports `9092` (new species) and `9204` (new infra ES) are free.

- The old `mysql` and `es` services are running, and the old Directus volume
  exists.

## 2. Get the new checkout and configure

Clone the target `dev` checkout:

```bash
mkdir -p <NEW_WORKSPACE>
cd <NEW_WORKSPACE>
git clone --branch dev https://github.com/EMOBase/emobase-deploy.git Tcas
cd Tcas/migrations/tcas-main-to-dev
```

The script runs from this checkout. It reads the old checkout from
`OLD_SPECIES_DIR` and clones `emobase-infra` itself.

Create the config interactively:

```bash
./migrate.sh init
```

It asks for the old checkout, workspace, backup directory, Tcas URL, Keycloak
URL and portal URL, then writes `migration.env`. Press Enter to accept a
default. All other values use defaults or the existing config; edit
`migration.env` to change them, or rerun `./migrate.sh init --force`.

Continue with Step 3 to configure the realm and copy its values into
`migration.env`.

`SPECIES_CODE` is taken from the old `.env` (otherwise `Tcas`), and
`KEYCLOAK_REALM`/`KEYCLOAK_CLIENT_ID` come from its Keycloak values (otherwise
`ibb`/`ibb-client`). Step 3 replaces the realm values if the portal realm uses
different ones.

`migration.env` is ignored by git. The values are:

| Variable | Default | Meaning |
| --- | --- | --- |
| `OLD_SPECIES_DIR` | required | Existing running Tcas checkout; read-only |
| `NEW_WORKSPACE` | parent of this checkout | New parent directory for `Tcas/` and `infra/` |
| `BACKUP_DIR` | `<NEW_WORKSPACE>/backup` | Dumps and snapshots; outside both checkouts |
| `TCAS_URL` | old `PUBLIC_SERVER` | Final public species URL |
| `KEYCLOAK_PUBLIC_URL` | `<PORTAL_URL>/keycloak` | Portal Keycloak base URL |
| `PORTAL_URL` | required | Multi-species portal origin |
| `NEW_HTTP_PORT` | `9092` | New species host port |
| `NEW_ES_PORT` | `9204` | New infra Elasticsearch host port |
| `NEW_PROJECT` | `tcas` | Compose project; must differ from the old one |
| `SPECIES_CODE`, `KEYCLOAK_REALM`, `KEYCLOAK_CLIENT_ID`, `KEYCLOAK_CLIENT_SECRET` | from old `.env` | Species code and the portal realm/client credentials |
| `COCO_USERNAME`, `COCO_PASSWORD` | old `.env` / `coco` | Seed user created on the portal |
| `ES_MODE` | `snapshot` | How indices move; see `migration.env.example` |
| `IMAGE_MODE` | `auto` | How images are shared or copied; see `migration.env.example` |
| `EMOBASE_WEB_IMAGE` | `ghcr.io/emobase/emobase-web:dev` | Web image; pin a release or SHA for a long-lived deployment |
| `OBA_IMAGE` | `jboss/base-jdk:7` | Java 7 image for the OBA jar |

The old Compose project name, HTTP port and data paths are read from
`OLD_SPECIES_DIR/.env`; they are not set in `migration.env`. The new stack
reuses the old absolute `IMAGE_DIR` for the direct-NFS layout.

### Image paths

`IMAGE_MODE=auto` is the default. For the production direct-NFS layout it
reuses the old absolute `IMAGE_DIR` unchanged, so no image files are copied.

`imageservice` requires `/images/community-data` to be writable, so the NFS
export must be mounted read-write for the new stack.

`IMAGE_MODE=copy` is the fallback when the image source is read-only; it
materializes the images into the new `./images`.

## 3. Configure the realm and client

The realm and client may already exist. Run on the portal host; the command
creates whatever is missing. The origin is required and is never read from a
local species checkout:

```bash
emobase keycloak config-species Tcas \
  --realm <KEYCLOAK_REALM> \
  --client-id <KEYCLOAK_CLIENT_ID> \
  --origin <TCAS_URL>
```

`KEYCLOAK_REALM`, `KEYCLOAK_CLIENT_ID` and `TCAS_URL` are in `migration.env`
from Step 2. Omit `--realm` and `--client-id` when they are `emobase-tcas` and
`emobase-tcas-client`. If `migration.env` shows `ibb`/`ibb-client` only because
the old `.env` had no Keycloak values, omit both flags so the species defaults
are used. Use the URL the Tcas site actually serves, for example
`https://tdom.emobase.uni-goettingen.de`.

It asks for the seed user, with `coco` as the default:

```text
Coco username [coco]:
```

Before changing anything it prints what it found for the realm, client and
user. If the user exists, it then asks whether to reset the password. It makes
the missing pieces:

- Realm missing: create it.
- Client missing: create it with a generated secret.
- Client exists: keep its secret and add the species origin when it is missing.
- Seed user missing: create it with a generated password.
- Seed user exists: ask whether to reset the password.
  - **Yes**: reset it and print the actual `COCO_PASSWORD`.
  - **No**: keep it and print `COCO_PASSWORD=********`.

It then prints the `KEYCLOAK_*` / `COCO_*` block. `migration.env` uses the same
keys, so replace the matching lines in `migration.env` with the printed values
before `check`:

```dotenv
KEYCLOAK_PUBLIC_URL=...
KEYCLOAK_REALM=...
KEYCLOAK_CLIENT_ID=...
KEYCLOAK_CLIENT_SECRET=...
COCO_USERNAME=...
COCO_PASSWORD=...
```

If you declined the password reset, `COCO_PASSWORD=********`; keep the value
already in `migration.env`. The client allows `https://<TCAS_URL>/*` as a
redirect URI and web origin.

For unattended use, add `--realm`, `--client-id`, `--coco-username` and one of
`--coco-password '<value>'` or `--reset-coco-password`. `--rotate-secret`
replaces an existing client secret.

Resetting the seed password changes that login. Do not reset a realm shared
with a running old stack; use `--coco-password '<value>'` to choose a known
value instead.

Without the CLI, the client secret is under `Clients` → `<CLIENT_ID>` →
`Credentials` → `Client secret` in the portal Keycloak admin console. The
`coco` password cannot be read back; use the value recorded when the realm was
created, or reset it in `Users` → `coco` → `Credentials`.

The migration uses only the portal Keycloak. It does not read, copy or restart
the old Tcas Keycloak. If the old stack still needs logins while data is
copied, keep the old Keycloak running until the switch; otherwise it can stay
stopped. If the old Keycloak is a separate database, its users are not copied;
create or link them in the portal realm.

Step 2 filled `KEYCLOAK_CLIENT_SECRET` and `COCO_PASSWORD` from the old `.env`;
replace them here when this step created, rotated or reset them.

## 4. Preflight check

```bash
./migrate.sh check
```

This step is read-only. It:

- checks required commands (`docker`, `git`, `rsync`, `curl`, `tar`, `python3`)
- verifies the old checkout and `.env`
- prints the old project, old `HTTP_PORT` and data paths
- checks that the old `PUBLIC_DATA_DIR`, `PRIVATE_DATA_DIR` and `IMAGE_DIR` exist and are readable
- detects the image layout and action, and checks that `community-data` is writable
- checks that old and new project names differ and paths do not overlap
- checks that the old `mysql` and `es` services are running
- checks the old Directus volume and the new ports
- checks that the portal realm is reachable at `KEYCLOAK_PUBLIC_URL`
- calls the portal READY endpoint
- in `snapshot` mode, checks the old Elasticsearch and `es_bk`

Then print the planned commands:

```bash
./migrate.sh --dry-run prepare
```

Do not run `prepare` if `check` fails. Fix the config and rerun.

### Dry-run safety

`--dry-run` is safe for every phase, including `transfer` and `rollback`: it
prints the Compose, `rsync`, `curl` and SQL operations instead of executing
them. It never stops a container or writes to the old checkout.

## 5. Prepare the new stack

```bash
./migrate.sh prepare
```

This phase neither copies data nor starts a container. It only prepares the
checkouts and configuration:

1. Clones `emobase-deploy` (if needed) and `emobase-infra`.
2. Writes `infra/.env` with the old MySQL root password, the network and the ES
   port. It does not run the infra `init.sh` and does not start the stack; an
   existing `infra/.env` keeps its password.
3. Gives the old `es_bk` directory to UID `1000` (the Elasticsearch container)
   when `ES_MODE=snapshot`, so it can write the snapshot during `transfer`.
4. Writes the new species `.env` with the final `TCAS_URL`, the portal
   `KEYCLOAK_PUBLIC_URL` and the realm/client/secret.
5. Writes the image media override if needed.

After `prepare`:

- The old site is still serving on 443.
- Nothing new is running; no data has been copied.

## 6. Install the CLI and check the new configuration

`emobase` is the cross-repository control point for EMOBase. It checks the
configuration shared between `infra/` and `Tcas/`, and later records what
belongs to the new stack. Install it once:

```bash
curl -fsSL https://raw.githubusercontent.com/EMOBase/emobase-cli/main/install.sh | sh
```

See the [`emobase-cli` repository](https://github.com/EMOBase/emobase-cli) for
pinned releases, per-user installs and source builds.

Then validate the prepared workspace:

```bash
emobase --workspace <NEW_WORKSPACE> doctor
```

`emobase doctor` checks the new `infra/.env` and `Tcas/.env` against the shared
contract. Expect no errors and one warning, `workspace ownership ledger not
found`: do not run `emobase sync` or `emobase bootstrap` as it suggests, the
migration is in progress and the ledger is written after verification, in the
adoption step. Fix any other finding before `transfer`.

Then run `transfer` in the announced window; it starts the new infra and copies
the data.

## 7. Copy all data

```bash
./migrate.sh transfer
```

This is the only data copy. It runs while the old stack is still serving, so
the old application keeps serving reads. Writes made during this window may not
be carried over; announce that users should resubmit anything important.

It:

1. Ensures the old MySQL/ES are running.
2. Starts the new infra: MySQL first, verifies the root login, then
   Elasticsearch. Keycloak is in the portal and is not started here.
3. Dumps the final Directus database.
4. Mirrors local files and the Directus uploads volume.
5. Takes/restores the Elasticsearch snapshot.
6. Runs `setup-directus` and starts the new stack on `9092`.

The old application is not stopped.

## 8. Verify the new stack on 9092

The old stack is still running.

```bash
./migrate.sh verify
```

It checks `127.0.0.1:9092` with `Host: <tcas host>`, the Directus health
endpoint, the Keycloak realm, the Directus database, uploads and the new
Elasticsearch indices.

For a manual check:

```bash
curl -H "Host: <tcas host>" http://127.0.0.1:9092/
curl -H "Host: <tcas host>" http://127.0.0.1:9092/ibb/directus/server/health
```

Inspect the new Directus database and uploads for the expected content.
Do not stop the old stack yet.

## 9. Switch ports and stop the old stack

```bash
./migrate.sh finish
```

This stops the new stack, changes its `HTTP_PORT` to the old stack's port,
stops the old stack, and starts the new stack on that port.

The new stack now uses the old port. Verify the public site and login:

- a real user signs in with the old password
- Directus content and uploads are present
- search, phenotypes, images, publications, GO annotations and ontology work
- JBrowse2 and BLAST open the portal release
- `/download/` files work

If something fails after the switch:

```bash
./migrate.sh rollback
```

This stops the new stack, moves it back to 9092, and starts the old stack.
The old volumes are the rollback window; do not run `cleanup` until the
retention period ends.

## 10. Adopt the workspace in `emobase-cli`

Run this only after the final verification passes. Do not run it after a
rollback; it applies to the new `tcas` stack.

Run the commands from `<NEW_WORKSPACE>`, the directory containing `infra/` and
`Tcas/`:

```bash
cd <NEW_WORKSPACE>

emobase status
emobase doctor --live
emobase sync --dry-run
emobase sync
```

- `emobase status` shows the running containers, shared URLs, MySQL databases
  and Keycloak realms.
- `emobase doctor --live` checks the cross-repo configuration and runtime
  probes; it exits non-zero on errors.
- `emobase sync --dry-run` prints the databases and realm origins that would be
  recorded, without changing anything.
- `emobase sync` records the existing database, realm and configured index
  prefix in `<NEW_WORKSPACE>/.emobase/state.json`, and registers any missing
  database or origin. It does not restart containers or rewrite `.env`.

`emobase sync` creates the ledger that the CLI check reported as missing;
rerun `emobase doctor --live` to confirm no state warning remains. After this,
the workspace can be managed with `emobase status`, `emobase up`, `emobase down`
and `emobase update`.

## 11. Retention and cleanup

Keep the old stack stopped, its volumes and `<BACKUP_DIR>` until the agreed
retention period. This is the rollback window.

After that, from the migration folder
(`<NEW_WORKSPACE>/Tcas/migrations/tcas-main-to-dev`), review the teardown plan:

```bash
./migrate.sh cleanup
```

This prints the commands and deletes nothing. To run them:

```bash
./migrate.sh cleanup --apply
```

`--apply` prints the plan again and requires the old project name to be typed;
it refuses `--yes`. It then stops the old Compose project and removes the old
MySQL, ES, BLAST, JBrowse2 and Directus volumes. It stops at the first failure,
skips volumes that no longer exist, and keeps `tcas_directus-data`, which the
new stack uses. It refuses to run while the new species stack is stopped.

The old checkout's `data/`, `images/` and `oba/` directories are not removed by
the script; `IMAGE_DIR` may be an external mount. Remove local directories
manually after the retention period if no longer needed.

Then delete this migration folder.

## Troubleshooting

- **`check` fails on a port**: the old stack owns `HTTP_PORT` from its `.env`
  (default `9090`) and `9202`; the new stack uses `9092`/`9204`. Stop the
  conflicting process or change `NEW_HTTP_PORT` / `NEW_ES_PORT`.
- **Snapshot fails with `AccessDeniedException: /es-bk/...`**: the old
  Elasticsearch container runs as UID `1000` and cannot write the `es_bk` tree.
  `prepare` corrects the ownership; to do it by hand:
  `sudo chown -R 1000:0 <OLD_SPECIES_DIR>/es_bk`. Changing only the top
  directory (`chmod o+w es_bk`) is not enough, because the index subdirectories
  keep their owners.
- **`check` fails on `9092` or `9204`**: an earlier attempt left the new
  species or infra stack running. Stop it while keeping volumes, then rerun the
  phase:
  ```bash
  cd <NEW_WORKSPACE>/Tcas && docker compose down
  cd <NEW_WORKSPACE>/infra && docker compose down
  ```
- **Final URL login fails**: the public site still serves the old stack until
  `finish` runs, the portal client does not allow this species origin, or
  `KEYCLOAK_REALM`/`KEYCLOAK_CLIENT_ID` do not match the portal realm.
- **400 Bad Request, "Size of a request header field exceeds server limit"**:
  the browser is sending too many or too large cookies, often because old
  and new site cookies share the same host. Raise the proxy's header limit
  (for example nginx `large_client_header_buffers 4 16k`) and clear site data
  for the host or use a fresh browser profile. There is no application-level
  guard: the proxy rejects the request before it reaches the app.
- **Login ends at `/api/auth/error?error=Configuration`, `fe` log says
  `UNABLE_TO_VERIFY_LEAF_SIGNATURE` or `ENOTFOUND`**: the app container cannot
  reach `KEYCLOAK_PUBLIC_URL`. Leave `KEYCLOAK_INTERNAL_URL` empty so it uses
  the public portal URL, then recreate `fe`.
- **Realm does not exist**: create the realm and client on the portal host
  before running the migration. The script no longer copies a Keycloak database.
- **Directus shows no uploads**: the `directus-data` mirror did not run, or the
  new project name is not `tcas`.
- **Search or ontology data is empty after transfer**: check the snapshot restore
  output. The snapshot path is the default; `rebuild` requires every service to
  have its source data.
- **Images fail or `imageservice` restarts with `community-data: Read-only file
  system`**: the image mount is read-only, or `community-data` is not writable
  by the `UID`/`GID` from the old `.env`. Fix the mount or permissions, or use
  `IMAGE_MODE=copy` so `community-data` stays local.
- **OBA keeps restarting**: set `OBA_IMAGE=jboss/base-jdk:7` (or another Java 7
  image known to run the OBA jar); Docker Hub removed the official `openjdk:7`
  image.
- **The host runs out of memory while both stacks are up**: stop the old stack
  and accept downtime, or lower the new infra ES heap/limit for the migration
  run. As a short-term workaround, stop the old optional services
  (`ontologyservice`, `phenotypeservice`, `imageservice`, `publicationservice`,
  `goannotationservice`).
- **JBrowse/BLAST missing**: the portal release is not READY, or
  `PORTAL_SERVER` is wrong.
- **Final URL still shows the old site**: `finish` has not run, so the old stack
  still owns the public port. Run `./migrate.sh finish`.
