// fake-bin-env.ts — imported FIRST by tests that drive CliPrimitiveClient: it
// points AUTHENTIK_MANAGER_BIN at a fake controller before primitives.ts reads
// it (at module load). The fake echoes its argv into a log and answers per verb.

import { chmodSync, mkdtempSync, writeFileSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";

export const fakeDir = mkdtempSync(join(tmpdir(), "id-fake-ak-"));
export const fakeLog = join(fakeDir, "argv.log");
export const fakeBin = join(fakeDir, "authentik-controller");
writeFileSync(
  fakeBin,
  `#!/usr/bin/env bash
printf '%s\\n' "$*" >> '${fakeLog}'
case "$2" in
  noflow) echo "no recovery flow configured" >&2; exit 2 ;;
  bad) echo "user-recovery-link: link validity 'soon': give e.g. 3d" >&2; exit 1 ;;
esac
echo '{"link": "http://identity.mgmt.internal:9000/if/flow/tappaas-recovery/?flow_token=T", "expires": "2026-12-05T09:00:00Z"}'
`,
);
chmodSync(fakeBin, 0o755);
process.env.AUTHENTIK_MANAGER_BIN = fakeBin;
