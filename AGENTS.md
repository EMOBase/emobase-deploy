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

## Verification

In a scratch copy of the checkout:

```bash
EMOBASE_CLI=1 ./init.sh --yes   # summary only
./init.sh --yes                 # summary plus Next
```
