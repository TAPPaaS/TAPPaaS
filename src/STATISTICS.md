# TAPPaaS Source Statistics

Generated: 2026-11-22 by `src/generate-statistics.py` — **2.5** (`4b544f95`, 2026-11-22) against the last release **2.4** (`1d3b8ed1`, 2026-11-09). The Δ column is what changed between them.

The snapshot of 2026-04-02 is kept in [STATISTICS-v1.md](STATISTICS-v1.md).

Counts are physical lines over `src/`, from git, by the same rules on both sides. Counted: `.sh` (and extensionless files with a bash shebang), `.ts`/`.tsx`, `.py`, `.nix`, `.md`, `.php`. Data and config files are reported apart and are **not** in the totals. Excluded: `foundation/Deprecated/`, any `00-Template/`, `__pycache__/`, `node_modules/`, the console's built `web/dist/`, these `STATISTICS*.md` files, lock files. Stack modules are `src/<stack>/<module>/`; before the stacks they were `src/apps/<module>/`, so a module is compared by its name.

## Summary

| Area | Files 2.4 | Files 2.5 | Lines 2.4 | Lines 2.5 | Δ lines |
|---|---:|---:|---:|---:|---:|
| Foundation (`src/foundation/`) | 1486 | 1615 | 328,206 | 361,542 | +33,336 |
| Stack modules | 230 | 256 | 26,403 | 29,543 | +3,140 |
| `src/` top level | 4 | 5 | 568 | 818 | +250 |
| **Total** | **1720** | **1876** | **355,177** | **391,903** | **+36,726** |

## By file type

| File type | Files 2.4 | Files 2.5 | Lines 2.4 | Lines 2.5 | Δ lines |
|---|---:|---:|---:|---:|---:|
| Bash (.sh) | 792 | 843 | 135,012 | 144,375 | +9,363 |
| TypeScript (.ts/.tsx) | 511 | 586 | 126,148 | 143,615 | +17,467 |
| Python (.py) | 119 | 134 | 44,919 | 49,939 | +5,020 |
| Documentation (.md) | 235 | 245 | 36,954 | 39,386 | +2,432 |
| NixOS (.nix) | 61 | 66 | 11,837 | 14,275 | +2,438 |
| PHP (.php) | 2 | 2 | 307 | 313 | +6 |
| **Total** | **1720** | **1876** | **355,177** | **391,903** | **+36,726** |

### Foundation

| File type | Files 2.4 | Files 2.5 | Lines 2.4 | Lines 2.5 | Δ lines |
|---|---:|---:|---:|---:|---:|
| Bash (.sh) | 671 | 708 | 122,204 | 130,476 | +8,272 |
| TypeScript (.ts/.tsx) | 511 | 586 | 126,148 | 143,615 | +17,467 |
| Python (.py) | 119 | 132 | 44,919 | 49,513 | +4,594 |
| Documentation (.md) | 140 | 143 | 29,633 | 31,506 | +1,873 |
| NixOS (.nix) | 43 | 44 | 4,995 | 6,119 | +1,124 |
| PHP (.php) | 2 | 2 | 307 | 313 | +6 |
| **Total** | **1486** | **1615** | **328,206** | **361,542** | **+33,336** |

### Stack modules

| File type | Files 2.4 | Files 2.5 | Lines 2.4 | Lines 2.5 | Δ lines |
|---|---:|---:|---:|---:|---:|
| Bash (.sh) | 120 | 134 | 12,586 | 13,677 | +1,091 |
| Python (.py) | 0 | 1 | 0 | 189 | +189 |
| Documentation (.md) | 92 | 99 | 6,975 | 7,521 | +546 |
| NixOS (.nix) | 18 | 22 | 6,842 | 8,156 | +1,314 |
| **Total** | **230** | **256** | **26,403** | **29,543** | **+3,140** |

## Foundation by subsystem

| Subsystem | Files 2.4 | Files 2.5 | Lines 2.4 | Lines 2.5 | Δ lines |
|---|---:|---:|---:|---:|---:|
| `tappaas-cicd` | 1106 | 1213 | 263,136 | 291,470 | +28,334 |
| `cluster` | 86 | 88 | 20,947 | 21,459 | +512 |
| `network` | 72 | 74 | 12,920 | 13,734 | +814 |
| `backup` | 74 | 74 | 12,600 | 12,668 | +68 |
| `logging` | 17 | 33 | 2,806 | 4,694 | +1,888 |
| `identity` | 28 | 29 | 3,883 | 4,110 | +227 |
| `satellite` | 23 | 23 | 2,946 | 4,029 | +1,083 |
| `templates` | 29 | 29 | 2,762 | 2,772 | +10 |
| (top-level docs & installers) | 7 | 8 | 2,263 | 2,644 | +381 |
| `storage` | 18 | 18 | 2,166 | 2,175 | +9 |
| `pvehost` | 10 | 10 | 640 | 644 | +4 |
| `console` | 6 | 6 | 452 | 455 | +3 |
| `debianhost` | 8 | 8 | 444 | 447 | +3 |
| `schemas` | 2 | 2 | 241 | 241 | — |
| **Total** | **1486** | **1615** | **328,206** | **361,542** | **+33,336** |

### Inside `tappaas-cicd`

| Layer | Files 2.4 | Files 2.5 | Lines 2.4 | Lines 2.5 | Δ lines |
|---|---:|---:|---:|---:|---:|
| `manager` | 385 | 432 | 102,662 | 114,734 | +12,072 |
| `controller` | 165 | 173 | 52,081 | 55,421 | +3,340 |
| `ui` | 228 | 254 | 44,269 | 49,407 | +5,138 |
| `scripts` | 178 | 192 | 29,876 | 33,254 | +3,378 |
| `lib` | 76 | 88 | 18,350 | 22,358 | +4,008 |
| (top-level) | 17 | 17 | 5,812 | 6,203 | +391 |
| `migrations` | 28 | 28 | 3,396 | 3,396 | — |
| `update-tappaas` | 7 | 7 | 3,212 | 3,217 | +5 |
| `test-vm-creation` | 15 | 15 | 2,216 | 2,218 | +2 |
| `test-variants` | 6 | 6 | 914 | 914 | — |
| `test-repository` | 1 | 1 | 348 | 348 | — |
| **Total** | **1106** | **1213** | **263,136** | **291,470** | **+28,334** |

## TypeScript by component

| Component | Files 2.4 | Files 2.5 | Lines 2.4 | Lines 2.5 | Δ lines |
|---|---:|---:|---:|---:|---:|
| `tappaas-cicd/ui` | 217 | 242 | 42,652 | 47,569 | +4,917 |
| `tappaas-cicd/manager/health-manager` | 68 | 107 | 14,330 | 23,547 | +9,217 |
| `tappaas-cicd/manager/module-manager` | 36 | 37 | 12,303 | 12,499 | +196 |
| `tappaas-cicd/manager/network-manager` | 26 | 26 | 11,739 | 11,758 | +19 |
| `tappaas-cicd/manager/site-manager` | 41 | 45 | 9,459 | 10,456 | +997 |
| `tappaas-cicd/lib/ts` | 32 | 38 | 7,534 | 9,064 | +1,530 |
| `tappaas-cicd/manager/backup-manager` | 17 | 17 | 5,754 | 5,922 | +168 |
| `tappaas-cicd/manager/environment-manager` | 14 | 14 | 5,015 | 5,111 | +96 |
| `tappaas-cicd/manager/identity-manager` | 22 | 22 | 4,509 | 4,509 | — |
| `tappaas-cicd/manager/asset-manager` | 12 | 12 | 4,360 | 4,360 | — |
| `tappaas-cicd/controller/cmdb-controller` | 9 | 9 | 3,832 | 4,159 | +327 |
| `tappaas-cicd/manager/storage-manager` | 8 | 8 | 2,203 | 2,203 | — |
| `tappaas-cicd/manager/ca-manager` | 7 | 7 | 1,467 | 1,467 | — |
| `network/scripts/switch-controller/src` | 2 | 2 | 991 | 991 | — |
| **Total** | **511** | **586** | **126,148** | **143,615** | **+17,467** |

## Stack modules by module

| Module | Stack | Files 2.4 | Files 2.5 | Lines 2.4 | Lines 2.5 | Δ lines |
|---|---|---:|---:|---:|---:|---:|
| `litellm` | ai | 21 | 21 | 3,759 | 3,768 | +9 |
| `nextcloud` | collaboration | 21 | 21 | 3,478 | 3,484 | +6 |
| `openwebui` | ai | 12 | 12 | 2,477 | 2,477 | — |
| `forgejo` | devops | 17 | 23 | 1,484 | 2,134 | +650 |
| `vllm-amd` | ai | 18 | 18 | 1,952 | 1,955 | +3 |
| `coturn` | collaboration | 17 | 17 | 1,636 | 1,642 | +6 |
| `deconz` | home | 19 | 19 | 1,471 | 1,481 | +10 |
| `vikunja` | devops | 0 | 8 | 0 | 1,418 | +1,418 |
| `jellyfin` | home | 7 | 7 | 1,370 | 1,376 | +6 |
| `nextcloud-hpb` | collaboration | 10 | 10 | 1,299 | 1,302 | +3 |
| `euro-office` | collaboration | 11 | 11 | 1,234 | 1,237 | +3 |
| `immich` | home | 6 | 6 | 1,201 | 1,206 | +5 |
| `hass` | home | 10 | 10 | 1,116 | 1,121 | +5 |
| `vaultwarden` | security | 8 | 8 | 669 | 671 | +2 |
| `lazysite` | web-hosting | 6 | 6 | 614 | 642 | +28 |
| `artifact-keeper` | devops | 0 | 6 | 0 | 607 | +607 |
| `nomad` | home | 6 | 6 | 598 | 603 | +5 |
| `karakeep` | home | 6 | 6 | 515 | 535 | +20 |
| `woodpecker` | devops | 6 | 6 | 497 | 515 | +18 |
| `windows-server` | misc | 6 | 6 | 346 | 346 | — |
| `nix-cache` | devops | 0 | 6 | 0 | 327 | +327 |
| `netbird-client` | security | 6 | 6 | 195 | 198 | +3 |
| `n8n` | ai | 2 | 2 | 77 | 77 | — |
| (stack READMEs) | | 15 | 15 | 415 | 421 | +6 |
| **Total** | | **230** | **256** | **26,403** | **29,543** | **+3,140** |

23 modules in 2.5, 20 in 2.4.

## Test vs production code (.sh, .ts/.tsx, .py)

| Language | Production 2.4 | Production 2.5 | Test 2.4 | Test 2.5 | Test share 2.4 | Test share 2.5 |
|---|---:|---:|---:|---:|---:|---:|
| Bash (.sh) | 82,105 | 87,709 | 52,907 | 56,666 | 39% | 39% |
| TypeScript (.ts/.tsx) | 93,639 | 105,992 | 32,509 | 37,623 | 26% | 26% |
| Python (.py) | 32,229 | 35,535 | 12,690 | 14,404 | 28% | 29% |
| **Total** | **207,973** | **229,236** | **98,106** | **108,693** | **32%** | **32%** |

Test code by path and name: `test/`, `tests/`, `test-*`, `test_*.py`, `test*.sh`, `*.test.ts(x)`, `*.spec.ts(x)`.

## Data and config files (not in the totals)

| Type | Files 2.4 | Files 2.5 | Lines 2.4 | Lines 2.5 | Δ lines |
|---|---:|---:|---:|---:|---:|
| .template (foundation) | 1 | 1 | 899 | 899 | — |
| CSV (foundation) | 2 | 2 | 655 | 1,374 | +719 |
| JSON, VEX statements (foundation) | 6 | 6 | 4,851 | 5,303 | +452 |
| JSON, VEX statements (stacks) | 12 | 13 | 12,340 | 21,154 | +8,814 |
| JSON, config and data (foundation) | 128 | 150 | 10,987 | 16,262 | +5,275 |
| JSON, config and data (stacks) | 32 | 52 | 1,755 | 16,964 | +15,209 |
| JSON, test fixtures (foundation) | 495 | 507 | 357,843 | 360,146 | +2,303 |
| LICENSE (stacks) | 9 | 9 | 76 | 76 | — |
| TOML (foundation) | 4 | 4 | 94 | 94 | — |
| TXT (foundation) | 13 | 15 | 3,948 | 3,954 | +6 |
| XML (foundation) | 3 | 3 | 468 | 468 | — |
| YAML/YML (foundation) | 2 | 2 | 37 | 37 | — |
| YAML/YML (stacks) | 2 | 2 | 118 | 118 | — |

## Excluded from every count

| Path | Files 2.4 | Files 2.5 | Lines 2.4 | Lines 2.5 | Δ lines |
|---|---:|---:|---:|---:|---:|
| `STATISTICS*.md`, lock files | 5 | 5 | 2,512 | 2,491 | −21 |
| `web/dist/` (built console) | 4 | 4 | 108 | 109 | +1 |
| `misc/00-Template/` | 20 | 21 | 1,380 | 1,441 | +61 |
