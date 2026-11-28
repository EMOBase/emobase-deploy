# Repository guidance

## `init.sh` modes

`init.sh` runs standalone and through `emobase`, which sets `EMOBASE_CLI=1`.

- Gate standalone-only hints, especially the closing `Next:` block, on
  `[[ "${EMOBASE_CLI:-}" != "1" ]]`. The CLI prints its own next step.
- Keep the generated `.env` summary lines in both modes; only the follow-up
  instructions are hidden.
- The same convention applies to `emobase-infra` and `emobase-portal-deploy`.
  When you change it here, check both siblings in the same pass.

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

## Auth origin

The `fe` service sets `AUTH_URL=${PUBLIC_SERVER}`. The species nginx also
forwards `X-Forwarded-Host` as the configured authority, including a
non-standard port, because Astro prefers that header over `Host`. Sending
`$host` alone drops the port and makes Auth.js generate a redirect URI that
Keycloak rejects with `Invalid parameter: redirect_uri`.

## Verification

In a scratch copy of the checkout:

```bash
EMOBASE_CLI=1 ./init.sh --yes   # summary only
./init.sh --yes                 # summary plus Next
```
