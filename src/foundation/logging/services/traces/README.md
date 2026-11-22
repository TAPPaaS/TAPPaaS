# logging:traces service

A module's spans in the site's trace store (Tempo on the logging VM), seen in Grafana's
*Tempo* data source. The store runs only while some CI is raised to trace level, so a site
pays for traces only when someone is looking.

## What a consumer gets

- **A push credential and an identity.** The consumer pushes spans as OTLP over HTTPS to
  `logging.mgmt.internal:3120` (`/v1/traces`) with its own push credential, the same one its
  logs and metrics use. The logging VM sets each span's `host`, `tappaas_ci_id` and service
  identity from that credential and the CMDB, never from the sender.
- **What sends the spans is the consumer's own.** Its declaration's `traces.otlp` says how its
  service exports OTLP; this service only makes sure the credential, the identity and the
  pinhole exist.
- **The store on demand.** Tempo stays idle until a CI is raised to trace:

  ```bash
  health-manager perf <ci> --level trace --until <time>
  ```

  When the last raised CI's time runs out, the store stops again.
- **Network access**: `pinhole.json` opens TCP 3120 from the consumer's VM to logging, push
  only, the same receiver `logging:metrics` uses.
- **Delete** reconciles the consumer's rules (the pinhole goes); the credential stays while
  the consumer's logs or metrics still use it.

## How to use it

```json
"integratesWith": ["logging:traces"]
```

`integratesWith`, not `dependsOn`: a site without logging installs the module anyway. A
consumer outside mgmt also needs `network:rules` in `dependsOn` to carry the pinhole.

<!-- BEGIN GENERATED FIELDS -- edit the manifest, not this block -->

## Fields

`logging:traces` declares no fields.

<!-- END GENERATED FIELDS -->
