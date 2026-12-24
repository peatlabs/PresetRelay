# Security

## Reporting a problem

Please report security problems privately, not in a public issue.

Email [security@peatlabs.dev](mailto:security@peatlabs.dev).

Tell me what you found, how to make it happen, and which file or version it affects. Reports about any of these are welcome:

- The helpers (`plugin/sdk/`)
- The tools (`tools/`, `plugin/relaycheck/`, `host/tools/`)
- The spec

## What to expect

I aim to reply within 7 days.

There are no releases yet, so there's no list of supported versions. Fixes go to the main branch. Signed releases are planned (see [`docs/SECURITY-MODEL.md`](docs/SECURITY-MODEL.md)).

## Using the helpers safely

Keep your own copy of the helpers, run `tools/check-helpers.sh` on it, and read every update. See [`plugin/guide/IMPLEMENTING.md`](plugin/guide/IMPLEMENTING.md) section 9a and [`docs/SECURITY-MODEL.md`](docs/SECURITY-MODEL.md).
