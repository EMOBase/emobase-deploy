# Repository guidance

## `init.sh` modes

`init.sh` runs standalone and through `emobase`, which sets `EMOBASE_CLI=1`.

- Gate standalone-only hints, especially the closing `Next:` block, on
  `[[ "${EMOBASE_CLI:-}" != "1" ]]`. The CLI prints its own next step.
- Keep the generated `.env` summary lines in both modes; only the follow-up
  instructions are hidden.
- The same convention applies to `emobase-infra` and `emobase-portal-deploy`.
  When you change it here, check both siblings in the same pass.
- A missing `KEYCLOAK_CLIENT_SECRET` or `COCO_PASSWORD` prompts without echo;
  keep the flags for `--yes` and automation, where prompting is impossible.

## Keycloak

A species stack consumes an existing realm. `init.sh` takes the realm, client,
secret and `coco` credentials; it must never create a realm or call the
Keycloak admin API. A same-host deployment generates those values in
`emobase-cli` and creates the realm during `emobase bootstrap`.

Keycloak discovery must work from inside the species containers. Directus exits
when OIDC discovery fails. A same-host species therefore sets
`KEYCLOAK_INTERNAL_URL` to `http://host.docker.internal:<portal-port>/keycloak`;
do not copy the portal's own `http://keycloak:8080/keycloak`, which only
resolves inside the portal network.

## Auth origin and hostname security

The species `fe` image runs with `allowedDomains: [{}]`, so it trusts the
origin supplied by the proxy. The species nginx is therefore the hostname
boundary: `server_name ${PUBLIC_HOST}` plus a default server that returns `444`.

The `fe` service also sets `AUTH_URL=${PUBLIC_SERVER}`, but the auth handler
builds its callback from the request URL, so the proxy header still matters.

- Forward `X-Forwarded-Host` as `$http_host`. It is the `Host` header already
  validated by `server_name`, it keeps the port, and it overwrites any
  client-supplied value.
- Do not use `$host`: it drops the port, so Auth.js generates a redirect URI
  that Keycloak rejects on a non-standard port.
- Do not use `$forwarded_host` / `$http_x_forwarded_host`: that trusts an
  upstream or client-supplied header and can bypass the hostname guard. The
  portal uses that approach, but do not copy it here unless the upstream proxy
  is guaranteed to overwrite or strip `X-Forwarded-Host`.

## Verification

In a scratch copy of the checkout:

```bash
EMOBASE_CLI=1 ./init.sh --yes   # summary only
./init.sh --yes                 # summary plus Next
```
