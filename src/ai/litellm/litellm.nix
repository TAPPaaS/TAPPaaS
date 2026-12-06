# Copyright (c) 2025 TAPPaaS org
#
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.
#
# This file incorporates work covered by the following copyright and permission notice:
# Copyright (c) 2021-2025 community-scripts ORG
# License: MIT | https://github.com/community-scripts/ProxmoxVE/raw/main/LICENSE

# ============================================================================
# TAPPaaS - LiteLLM AI proxy
# ============================================================================
# Version: 1.85.0
# Date: 2026-05-20
# Author: @ErikDaniel007 (TAPPaaS)
# Product: LiteLLM proxy with PostgreSQL + Redis backend
#
# Architecture:
# - PostgreSQL 17 (model configs + usage tracking)
# - Redis (response caching + AOF persistence; version follows the nixpkgs pin)
# - LiteLLM container (unified API gateway)
#
# Network: Self-managed DHCP, firewall ports 22 (SSH) + 4000 (LiteLLM API)
# Secrets: Auto-generated master key on first boot
# Backups: Daily PostgreSQL/Redis/config backups, 30-day retention
#
# Changelog v0.9.1 (2026-02-13):
# - Fixed Redis backup (was using --rdb replication tool instead of SAVE)
# - Added filesystem dependency to secrets generation (boot safety)
# - Removed broken WAL archiving (daily pg_dump already provides recovery)
#
# Changelog v1.85.0 (2026-05-20):
# - Upgraded LiteLLM 1.81.14 → 1.85.0; switched registry GHCR → Docker Hub
# - Upgraded PostgreSQL 15 → 17 (fresh DB, no migration needed)
# - Added Redis AOF persistence (appendonly + appendfsync everysec)
#
# Changelog v1.103.3 (2026-10-07):
# - Upgraded LiteLLM 1.85.0 → 1.103.3 (PostgreSQL stays 17; see UPGRADE.md)
#
# Changelog module v0.7.1:
# - Redis self-heals a small corrupt AOF tail instead of refusing to start
# - Redis gets a restart policy (previously none)
# - podman-litellm no longer gets stuck once redis recovers on its own
# ============================================================================

{ config, lib, pkgs, modulesPath, system, ... }:

let
  # Version pinning - change versions here only
  versions = {
    # v1.112.2 (2026-12-06: a 1.112 patch; its one action, GEMINI_API_BASE
    # for /v1beta/agents, does not apply here). v1.112.1 brought security fixes
    # in 1.109–1.111; none of their upgrade actions apply here: no disk cache,
    # string fallbacks or JSON providers. v1.106.7 cleared pypdf, pyasn1 and python CVEs. From 1.104
    # it refuses to start on an unset or default master key — this module
    # generates one; 1.103.3 was the first to stop the boot on a failed migration
    # instead of serving on a stale schema (#765).
    litellm     = "v1.112.2";
    postgresPkg = pkgs.postgresql_17;
    redisPkg    = pkgs.redis;
  };
in
{
  # ============================================================================
  # IMPORTS
  # ============================================================================
  
  imports = [ 
    /etc/nixos/hardware-configuration.nix
    # The TAPPaaS NixOS baseline every VM shares (#324): ssh, cloud-init, the
    # tappaas user, nix settings, zram/oomd, the NIC and hostname fixes, and the
    # site's own time and locale (it imports tappaas-site.nix). update-os.sh ships
    # it before every rebuild; this file states only what the module adds.
    /etc/nixos/tappaas-common.nix
    # When this guest captures its declared paths, if it captures at all (#691).
    # Always present: update-os.sh ships an empty one, and backup:filesystem
    # overwrites it with the real trigger.
    /etc/nixos/tappaas-backup.nix
  ];

  # ============================================================================
  # NETWORKING
  # ============================================================================
  
  networking.hostName = let
    cfg = if builtins.pathExists ./litellm.json
          then builtins.fromJSON (builtins.readFile ./litellm.json)
          else {};
  in lib.mkDefault (cfg.vmname or "litellm");
  

  networking.firewall = {
    enable = true;
    allowedTCPPorts = [ 
      22    # SSH
      4000  # LiteLLM API
    ];
    # Stateful firewall: outbound connections auto-allowed (e.g. to external Langfuse)
  };

  # ============================================================================
  # TIME ZONE
  # ============================================================================
  
  # No time zone here: it is the site's fact, not the module's (#472). It
  # arrives through /etc/nixos/tappaas-site.nix, which the baseline imports.

  # ============================================================================
  # SYSTEM PACKAGES
  # ============================================================================
  
  # vim, wget, curl, htop and git come from the baseline.
  environment.systemPackages = with pkgs; [ lsof jq openssl postgresql ];

  # ============================================================================
  # NIX SETTINGS
  # ============================================================================
  

  
  nix.optimise = {
    automatic = true;
    dates = [ "weekly" ];
  };

  # ============================================================================
  # ESSENTIAL SERVICES
  # ============================================================================
  
  
  # The baseline allows root and password login for the bare template only;
  # every module turns both off.
  services.openssh.settings = { PasswordAuthentication = false; PermitRootLogin = "no"; };
  

  # ============================================================================
  # DATABASE - PostgreSQL 17
  # ============================================================================
  
  services.postgresql = {
    enable = true;
    package = versions.postgresPkg;
    ensureDatabases = [ "litellm" ];
    ensureUsers = [
      { name = "litellm"; ensureDBOwnership = true; }
    ];
    
    # Passwordless local access (LiteLLM container via host network)
    authentication = pkgs.lib.mkOverride 10 ''
      local all all trust
      host all all 127.0.0.1/32 trust
      host all all ::1/128 trust
    '';
    
    # Tuning for 2-4GB RAM VM
    settings = {
      max_connections = 100;
      shared_buffers = "1GB";
      effective_cache_size = "2GB";
      maintenance_work_mem = "256MB";
      work_mem = "16MB";

      # Performance tuning
      checkpoint_completion_target = 0.9;
      wal_buffers = "16MB";
      default_statistics_target = 100;
      random_page_cost = 1.1;  # SSD
      effective_io_concurrency = 200;

      # WAL archiving disabled - daily pg_dump backups provide sufficient recovery
      # (Previous WAL archive command was broken due to missing full paths)
      wal_level = "replica";
      archive_mode = "off";
    };
  };

  # ============================================================================
  # CACHING - Redis 7
  # ============================================================================
  
  services.redis.servers."litellm" = {
    enable = true;
    port = 6379;
    bind = "127.0.0.1";  # Localhost only
    settings = {
      maxmemory = "512mb";
      maxmemory-policy = "allkeys-lru";
      maxclients = 10000;
      timeout = 300;
      tcp-keepalive = 60;
      appendonly = "yes";
      appendfsync = "everysec";
      # An ungraceful VM stop (host fence/reset, power loss) can interrupt the
      # last AOF write mid-record. Without this, redis refuses to start at all
      # on a corrupt tail, however small, and needs a manual redis-check-aof
      # --fix. Below this size it self-repairs by truncating the incomplete
      # record instead; above it, it still refuses so real corruption isn't
      # silently swallowed.
      aof-load-corrupt-tail-max-size = 65536;
    };
    save = [
      [900 1]      # Save after 900s if ≥1 key changed
      [300 10]     # Save after 300s if ≥10 keys changed
      [60 10000]   # Save after 60s if ≥10000 keys changed
    ];
  };

  # Redis has no restart policy by default. Give it one so a transient failure
  # (including the corrupt-tail case above, once past the threshold) recovers
  # on its own instead of sitting failed until someone notices.
  systemd.services.redis-litellm.serviceConfig = {
    Restart = "on-failure";
    RestartSec = "5s";
  };

  # ============================================================================
  # CONTAINER RUNTIME
  # ============================================================================
  
  virtualisation.podman.enable = true;
  virtualisation.oci-containers.backend = "podman";

  # ============================================================================
  # LITELLM CONFIGURATION
  # ============================================================================
  
  # LiteLLM config: this base, plus what differs per instance (litellm-integrations
  # renders /var/lib/litellm/config.yaml from it), mounted read-only into the container.
  # It must start with `general_settings:`: the per-instance keys go right under it.
  environment.etc."litellm/config.base.yaml" = {
    text = ''
      general_settings:
        master_key: os.environ/LITELLM_MASTER_KEY
        database_url: "postgresql://litellm@localhost:5432/litellm"
        database_connection_pool_limit: 25
        database_connection_timeout: 60
        proxy_batch_write_at: 60
        disable_spend_logs: false
        
        # Public endpoints - no authentication
        public_routes:
          - "/health"
          - "/health/liveliness"
          - "/health/readiness"

      router_settings:
        redis_host: "localhost"
        redis_port: 6379
        routing_strategy: "simple-shuffle"

      litellm_settings:
        cache: true
        cache_type: "redis"
        cache_params:
          type: "redis"
          host: "localhost"
          port: 6379
          max_connections: 100
        load_models_from_db: true
        set_verbose: true
        json_logs: true
        request_timeout: 300
        max_retries: 3
        log_raw_request_response: false
    '';
    mode = "0644";
  };

  # Secrets template - bootstrap secret only; provider keys go via UI/API → DB
  environment.etc."secrets/litellm-template.env" = {
    text = ''
      LITELLM_MASTER_KEY=sk-your_master_key_here
    '';
    mode = "0600";
  };

  # ============================================================================
  # SECRETS AUTO-GENERATION
  # ============================================================================
  
  systemd.services.generate-litellm-secrets = {
    description = "Generate LiteLLM secrets if missing";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" ];  # Ensure /etc is mounted before writing secrets
    before = [ "podman-litellm.service" ];

    # Only run if secrets file doesn't exist
    unitConfig.ConditionPathExists = "!/etc/secrets/litellm.env";
    
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "generate-litellm-secrets" ''
        # Generate secure random master key
        MASTER_KEY="sk-$(${pkgs.openssl}/bin/openssl rand -hex 32)"
        
        # Create secrets directory
        mkdir -p /etc/secrets
        
        # Write secrets file — bootstrap secret only; provider keys go via UI/API
        cat > /etc/secrets/litellm.env <<EOF
LITELLM_MASTER_KEY=$MASTER_KEY
EOF
        chmod 600 /etc/secrets/litellm.env
        
        # Display master key for admin to save
        echo "================================================"
        echo "LITELLM MASTER KEY (save this!):"
        echo "$MASTER_KEY"
        echo "================================================"
        echo "Saved to: /etc/secrets/litellm.env"
        echo "View anytime: sudo cat /etc/secrets/litellm.env"
      '';
    };
  };

  # ============================================================================
  # LITELLM CONTAINER
  # ============================================================================
  
  virtualisation.oci-containers.containers.litellm = {
    image = "docker.io/litellm/litellm:${versions.litellm}";
    volumes = [ "/var/lib/litellm/config.yaml:/app/config.yaml:ro" ];
    environment = {
      STORE_MODEL_IN_DB = "True";
    };
    environmentFiles = [ "/etc/secrets/litellm.env" "/etc/secrets/litellm-integrations.env" ];
    extraOptions = [ 
      "--network=host"           # Access localhost PostgreSQL/Redis
      "--log-driver=journald"    # Logs to systemd journal
      # catatonit as PID 1 (#786). LiteLLM's python is PID 1 otherwise, and PID 1
      # ignores SIGTERM until uvicorn installs its handler — so a container
      # stopped while still starting (prisma migrations; an update restarts it
      # three times in a row) sat out podman's 10 s and was SIGKILLed.
      "--init"
    ];
    cmd = [ 
      "--config" "/app/config.yaml" 
      "--port" "4000" 
      "--host" "::"      # every address, both families (ADR-030 D9)
      # worker count: NUM_WORKERS in litellm-integrations.env, sized to the VM
    ];
  };

  # Ensure LiteLLM starts after dependencies are ready
  #
  # redis-litellm is `wants`, not `requires`: a hard Requires= that fails once
  # fails this unit's own start job immediately, and systemd does not retry
  # that job just because the required unit later recovers on its own restart
  # policy — the container was observed sitting inactive with Restart=always
  # already set, for exactly that reason. The ExecStartPre wait below makes
  # redis-readiness this unit's OWN startup condition instead, so its restart
  # policy actually engages if redis isn't ready yet.
  systemd.services.podman-litellm = {
    after = [ "postgresql.service" "redis-litellm.service" "litellm-integrations.service" ];
    wants = [ "redis-litellm.service" ];
    requires = [ "postgresql.service" "litellm-integrations.service" ];
    # Stopped while still starting, LiteLLM dies of the SIGTERM itself (143):
    # an ordinary stop, not a failure (#786).
    serviceConfig.SuccessExitStatus = [ 143 ];
    serviceConfig.ExecStartPre = [
      "${pkgs.writeShellScript "litellm-wait-for-redis" ''
        for _ in $(seq 1 30); do
          ${versions.redisPkg}/bin/redis-cli -h 127.0.0.1 -p 6379 ping >/dev/null 2>&1 && exit 0
          sleep 2
        done
        echo "redis-litellm not reachable after 60s" >&2
        exit 1
      ''}"
    ];
  };

  # ============================================================================
  # PROVIDER INTEGRATIONS — Authentik SSO (#503)
  # ============================================================================
  #
  # identity:identity writes OIDC_CLIENT_ID/SECRET/DISCOVERY_URI to
  # /etc/secrets/litellm-oidc.env. LiteLLM does not read those names, and does
  # not consume a discovery document — it wants the three endpoints separately as
  # GENERIC_*. This translates one into the other and writes the env-file the
  # container loads.
  #
  # The endpoints are READ FROM the discovery document rather than assembled by
  # string surgery on the issuer URL, so a change in Authentik's URL layout does
  # not silently produce endpoints that 404.
  #
  # Runs before the container (podman fails on a missing --env-file, so the file
  # is created unconditionally, even empty) and is the identity.configureService
  # that identity:identity restarts after writing new OIDC secrets.
  systemd.services.litellm-integrations = {
    description = "Translate provider secrets into LiteLLM settings";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "litellm-integrations" ''
        set -uo pipefail
        PATH="${pkgs.coreutils}/bin:${pkgs.gnugrep}/bin:${pkgs.gawk}/bin:${pkgs.iproute2}/bin:${pkgs.curl}/bin:${pkgs.jq}/bin:${pkgs.systemd}/bin:$PATH"
        OUT=/etc/secrets/litellm-integrations.env
        OIDC=/etc/secrets/litellm-oidc.env
        # update.sh owns this file (owner identity + public URL); keeping the
        # public URL out of the OIDC file avoids depending on identity:identity
        # preserving foreign keys when it rewrites its own.
        OWNER=/etc/secrets/litellm-owner.env

        mkdir -p /etc/secrets
        readvar() { [ -f "$1" ] && grep -m1 "^$2=" "$1" 2>/dev/null | cut -d= -f2- || true; }

        NEW=""
        add() { NEW="$NEW$1"$'\n'; }

        CID="$(readvar "$OIDC" OIDC_CLIENT_ID)"
        CSE="$(readvar "$OIDC" OIDC_CLIENT_SECRET)"
        DIS="$(readvar "$OIDC" OIDC_DISCOVERY_URI)"
        PUB="$(readvar "$OWNER" LITELLM_PUBLIC_URL)"

        if [ -n "$CID" ] && [ -n "$CSE" ] && [ -n "$DIS" ]; then
          DOC="$(curl -fsS --max-time 20 "$DIS" 2>/dev/null || true)"
          AUTH_EP="$(printf '%s' "$DOC" | jq -r '.authorization_endpoint // empty' 2>/dev/null)"
          TOK_EP="$(printf '%s' "$DOC" | jq -r '.token_endpoint // empty' 2>/dev/null)"
          INFO_EP="$(printf '%s' "$DOC" | jq -r '.userinfo_endpoint // empty' 2>/dev/null)"
          if [ -n "$AUTH_EP" ] && [ -n "$TOK_EP" ] && [ -n "$INFO_EP" ]; then
            add "GENERIC_CLIENT_ID=$CID"
            add "GENERIC_CLIENT_SECRET=$CSE"
            add "GENERIC_AUTHORIZATION_ENDPOINT=$AUTH_EP"
            add "GENERIC_TOKEN_ENDPOINT=$TOK_EP"
            add "GENERIC_USERINFO_ENDPOINT=$INFO_EP"
            add "GENERIC_SCOPE=openid email profile"
            # LiteLLM builds its SSO redirect_uri from PROXY_BASE_URL; without it
            # the callback points at localhost and Authentik rejects the redirect.
            [ -n "$PUB" ] && add "PROXY_BASE_URL=$PUB"
          else
            echo "litellm-integrations: discovery document unreadable at $DIS — SSO left unconfigured" >&2
          fi
        fi

        # Workers fit the VM: about 1 GB each plus 2 GB for the rest, at most
        # one per core, at least one. A fixed count ran a small VM out of memory.
        MEM_MB=$(( $(awk '/^MemTotal:/ {print $2}' /proc/meminfo) / 1024 ))
        WORKERS=$(( (MEM_MB - 2048) / 1024 ))
        CORES=$(nproc)
        [ "$WORKERS" -gt "$CORES" ] && WORKERS=$CORES
        [ "$WORKERS" -lt 1 ] && WORKERS=1
        add "NUM_WORKERS=$WORKERS"

        # See openwebui: empty content and a missing file compare equal, so
        # existence must be its own condition or podman fails to start.
        OLD="$(cat "$OUT" 2>/dev/null || true)"
        CHANGED=0
        if [ ! -f "$OUT" ] || [ "$OLD" != "$NEW" ]; then
          T="$(mktemp /etc/secrets/.litellm-int.XXXXXX)"
          printf '%s' "$NEW" > "$T"
          chmod 600 "$T"
          mv -f "$T" "$OUT"
          echo "litellm-integrations: settings updated"
          CHANGED=1
        fi

        # ── The config, per instance (#800, #828) ─────────────────────────
        # trusted_proxy_ranges: the firewall's own addresses on this zone, where
        # Caddy connects from (<net>.1 and <prefix>::1), so a failed admin sign-in
        # through the proxy is limited per client and not for everyone at once.
        # Routed traffic keeps its own source, so trusting them is harmless on an
        # instance that is not proxied. Waits briefly for the routes at boot.
        GW4=""; P6=""
        for _ in $(seq 1 15); do
          GW4="$(ip -4 route show default 2>/dev/null | awk '{print $3; exit}')"
          P6="$(ip -6 route show 2>/dev/null | awk '$1 ~ /^[23][0-9a-f]*:.*::\/64$/ {print $1; exit}')"
          [ -n "$GW4" ] && break
          sleep 2
        done
        RANGES=""
        [ -n "$GW4" ] && RANGES="\"$GW4/32\""
        [ -n "$P6" ] && RANGES="$RANGES''${RANGES:+, }\"''${P6%/64}1/128\""
        # disable_env_credential_login: with SSO wired the UI signs in through it, and
        # the environment owner is proxy_admin (litellm-seed-admin); the master key
        # stays the API's admin credential but no longer opens the UI. Without SSO
        # it is the only way into the UI, so it stays.
        EXTRA="  trusted_proxy_ranges: [$RANGES]"
        if grep -q '^GENERIC_CLIENT_ID=' "$OUT" 2>/dev/null; then
          EXTRA="$EXTRA"$'\n'"  disable_env_credential_login: true"
        fi
        BASE=/etc/litellm/config.base.yaml
        CONF=/var/lib/litellm/config.yaml
        mkdir -p /var/lib/litellm
        if [ "$(head -1 "$BASE")" = "general_settings:" ]; then
          NEWC="$(head -1 "$BASE"; printf '%s\n' "$EXTRA"; tail -n +2 "$BASE")"
        else
          echo "litellm-integrations: $BASE does not start with general_settings: — using it as it is" >&2
          NEWC="$(cat "$BASE")"
        fi
        if [ "$(cat "$CONF" 2>/dev/null)" != "$NEWC" ]; then
          printf '%s\n' "$NEWC" > "$CONF.tmp" && chmod 644 "$CONF.tmp" && mv -f "$CONF.tmp" "$CONF"
          echo "litellm-integrations: config updated (trusted proxies: ''${RANGES:-none})"
          CHANGED=1
        fi

        if [ "$CHANGED" = 1 ]; then
          if systemctl is-active --quiet podman-litellm.service; then
            systemctl restart podman-litellm.service || true
          fi
        else
          echo "litellm-integrations: no change"
        fi
      '';
    };
  };

  # ============================================================================
  # vLLM MODEL REGISTRATION (#503)
  # ============================================================================
  #
  # config.yaml carries NO model_list — LiteLLM is configured with
  # load_models_from_db, so models live in the database and were previously added
  # by hand through the UI. A fresh deploy therefore served ZERO models: the
  # vllm-amd:inference dependency was declared and the firewall pinhole opened,
  # but nothing ever registered the backend, and every consumer (OpenWebUI) got
  # an empty model list while all checks reported converged.
  #
  # vllm-amd:inference now writes /etc/secrets/vllm-inference.env (endpoint,
  # served model id, key). This registers that backend through LiteLLM's own API
  # if it is not already present — never a direct DB insert, so it stays correct
  # across LiteLLM schema changes.
  #
  # Idempotent: it checks /model/info first and does nothing when the model is
  # already registered, so a reconcile does not create duplicates.
  systemd.services.litellm-register-vllm = {
    description = "Register the vLLM backend as a LiteLLM model";
    wantedBy = [ "multi-user.target" ];
    after = [ "podman-litellm.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "litellm-register-vllm" ''
        set -uo pipefail
        PATH="${pkgs.coreutils}/bin:${pkgs.gnugrep}/bin:${pkgs.curl}/bin:${pkgs.jq}/bin:$PATH"
        SRC=/etc/secrets/vllm-inference.env

        readvar() { [ -f "$1" ] && grep -m1 "^$2=" "$1" 2>/dev/null | cut -d= -f2- || true; }

        BASE="$(readvar "$SRC" VLLM_BASE_URL)"
        MODEL="$(readvar "$SRC" VLLM_MODEL_ID)"
        KEY="$(readvar "$SRC" VLLM_API_KEY)"
        if [ -z "$BASE" ] || [ -z "$MODEL" ]; then
          echo "register-vllm: no vLLM endpoint recorded yet — skipping"
          exit 0
        fi
        # LiteLLM requires an explicit api_key on every DB model (a check
        # test-service.sh enforces). Before vllm-amd has generated its key
        # (#812) there is none, so send the literal placeholder then.
        [ -n "$KEY" ] || KEY="none"

        MK="$(grep -m1 '^LITELLM_MASTER_KEY=' /etc/secrets/litellm.env | cut -d= -f2-)"
        [ -n "$MK" ] || { echo "register-vllm: no master key yet — skipping"; exit 0; }

        # Wait for the proxy to answer before asking it anything.
        i=0
        while [ "$i" -lt 60 ]; do
          curl -fsS -o /dev/null --max-time 5 http://127.0.0.1:4000/health/readiness && break
          i=$((i + 1)); sleep 5
        done

        # Register the key as a NAMED CREDENTIAL and have the model reference it,
        # rather than embedding api_key in litellm_params. Two reasons:
        #   * it is this module's documented pattern (scripts/litellm-credentials.sh),
        #     so rotation is a one-touch operation that every referencing model picks up
        #   * /model/info does NOT return api_key (it is stored encrypted and reported
        #     as null), so an embedded key is invisible to verification —
        #     services/models/test-service.sh reads it as "no explicit api_key" and
        #     fails, even though the key is present in the database.
        CRED="vllm-amd"
        # LiteLLM reports a stored key masked, so the key last written is kept as
        # a hash here, and the credential is rewritten when vLLM's key changes
        # (#812: vLLM moved from no key to a generated one).
        SEEN=/etc/secrets/.litellm-vllm-cred.sha256
        HASH="$(printf '%s' "$KEY" | sha256sum | cut -d' ' -f1)"
        BODY="$(jq -nc --arg n "$CRED" --arg k "$KEY" \
                '{credential_name:$n, credential_values:{api_key:$k}, credential_info:{custom_llm_provider:"openai"}}')"
        if ! curl -fsS -o /dev/null --max-time 20 -H "Authorization: Bearer $MK" \
               "http://127.0.0.1:4000/credentials/by_name/$CRED" 2>/dev/null; then
          curl -fsS --max-time 20 -X POST http://127.0.0.1:4000/credentials \
            -H "Authorization: Bearer $MK" -H 'Content-Type: application/json' \
            -d "$BODY" >/dev/null 2>&1 \
            && { echo "register-vllm: created credential '$CRED'"; printf '%s\n' "$HASH" > "$SEEN"; } \
            || echo "register-vllm: could not create credential '$CRED'" >&2
        elif [ "$(cat "$SEEN" 2>/dev/null)" != "$HASH" ]; then
          curl -fsS --max-time 20 -X PATCH "http://127.0.0.1:4000/credentials/$CRED" \
            -H "Authorization: Bearer $MK" -H 'Content-Type: application/json' \
            -d "$BODY" >/dev/null 2>&1 \
            && { echo "register-vllm: updated credential '$CRED' to vLLM's current key"; printf '%s\n' "$HASH" > "$SEEN"; } \
            || echo "register-vllm: could not update credential '$CRED'" >&2
        fi

        EXISTING="$(curl -fsS --max-time 20 -H "Authorization: Bearer $MK" \
                      http://127.0.0.1:4000/model/info 2>/dev/null \
                    | jq -r --arg m "$MODEL" '[.data[]? | select(.model_name == $m)] | length' 2>/dev/null)"
        if [ "''${EXISTING:-0}" != "0" ]; then
          echo "register-vllm: model '$MODEL' already registered — nothing to do"
          exit 0
        fi

        if curl -fsS --max-time 30 -X POST http://127.0.0.1:4000/model/new \
             -H "Authorization: Bearer $MK" -H 'Content-Type: application/json' \
             -d "$(jq -nc --arg m "$MODEL" --arg b "$BASE" --arg c "$CRED" \
                   '{model_name: $m, litellm_params: {model: ("openai/" + $m), api_base: $b, litellm_credential_name: $c}}')" \
             >/dev/null
        then
          echo "register-vllm: registered '$MODEL' -> $BASE (credential '$CRED')"
        else
          echo "register-vllm: failed to register '$MODEL' — will retry on next converge" >&2
        fi
      '';
    };
  };

  # ============================================================================
  # ADMIN = ENVIRONMENT OWNER (#503)
  # ============================================================================
  #
  # LiteLLM's admin UI authenticates via SSO once GENERIC_* is configured, but any
  # SSO user lands as a plain internal user. This promotes the environment owner
  # to proxy_admin so the person who owns the environment owns the LiteLLM admin
  # UI, rather than whoever signs in first.
  #
  # The email is pushed by update.sh, which resolves it on the TAPPaaS side:
  #   environment.ownerOrg -> org.owner -> user.primaryEmail
  #
  # Idempotent: existing users are updated in place rather than duplicated.
  systemd.services.litellm-seed-admin = {
    description = "Make the environment owner a LiteLLM proxy admin";
    wantedBy = [ "multi-user.target" ];
    after = [ "podman-litellm.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "litellm-seed-admin" ''
        set -uo pipefail
        PATH="${pkgs.coreutils}/bin:${pkgs.gnugrep}/bin:${pkgs.curl}/bin:${pkgs.jq}/bin:$PATH"
        OWNER=/etc/secrets/litellm-owner.env

        EMAIL="$(grep -m1 '^LITELLM_OWNER_EMAIL=' "$OWNER" 2>/dev/null | cut -d= -f2-)"
        if [ -z "$EMAIL" ]; then
          echo "seed-admin: no owner email recorded yet — skipping"
          exit 0
        fi

        MK="$(grep -m1 '^LITELLM_MASTER_KEY=' /etc/secrets/litellm.env | cut -d= -f2-)"
        [ -n "$MK" ] || { echo "seed-admin: no master key yet — skipping"; exit 0; }

        i=0
        while [ "$i" -lt 60 ]; do
          curl -fsS -o /dev/null --max-time 5 http://127.0.0.1:4000/health/readiness && break
          i=$((i + 1)); sleep 5
        done

        FOUND="$(curl -fsS --max-time 20 -H "Authorization: Bearer $MK" \
                   "http://127.0.0.1:4000/user/info?user_id=$EMAIL" 2>/dev/null \
                 | jq -r '.user_id // empty' 2>/dev/null)"

        if [ -n "$FOUND" ]; then
          curl -fsS --max-time 20 -X POST http://127.0.0.1:4000/user/update \
            -H "Authorization: Bearer $MK" -H 'Content-Type: application/json' \
            -d "$(jq -nc --arg e "$EMAIL" '{user_id: $e, user_role: "proxy_admin"}')" >/dev/null \
            && echo "seed-admin: $EMAIL confirmed as proxy_admin" \
            || echo "seed-admin: could not update $EMAIL" >&2
        else
          curl -fsS --max-time 20 -X POST http://127.0.0.1:4000/user/new \
            -H "Authorization: Bearer $MK" -H 'Content-Type: application/json' \
            -d "$(jq -nc --arg e "$EMAIL" '{user_id: $e, user_email: $e, user_role: "proxy_admin", auto_create_key: false}')" >/dev/null \
            && echo "seed-admin: created $EMAIL as proxy_admin" \
            || echo "seed-admin: could not create $EMAIL — will retry on next converge" >&2
        fi
      '';
    };
  };

  # ============================================================================
  # BACKUP STRATEGY - 3 layers
  # ============================================================================
  
  # Layer 1: PostgreSQL dumps (daily 02:00)
  services.postgresqlBackup = {
    enable = true;
    databases = [ "litellm" ];
    startAt = "*-*-* 02:00:00";
    location = "/var/backup/postgresql";
    compression = "gzip";
  };

  # Layer 2: Redis RDB snapshots (daily 02:30)
  systemd.services.redis-backup = {
    description = "Redis backup service";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "redis-backup" ''
        # Trigger synchronous save to disk
        ${versions.redisPkg}/bin/redis-cli SAVE

        # Copy snapshot with timestamp
        ${pkgs.coreutils}/bin/cp /var/lib/redis-litellm/dump.rdb \
          /var/backup/redis/dump-$(${pkgs.coreutils}/bin/date +%Y%m%d_%H%M%S).rdb
      '';
      User = "redis-litellm";
      Group = "redis-litellm";
    };
  };

  systemd.timers.redis-backup = {
    description = "Daily Redis backup timer";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 02:30:00";
      Persistent = true;  # Run missed backups on boot
    };
  };

  # Layer 3: Config + secrets backup (daily 02:45)
  systemd.services.litellm-env-backup = {
    description = "Backup LiteLLM environment files";
    serviceConfig = {
      Type = "oneshot";
      ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p /var/backup/litellm-env";
      ExecStart = pkgs.writeShellScript "litellm-env-backup" ''
        ${pkgs.gnutar}/bin/tar -czf /var/backup/litellm-env/litellm-env-$(date +%F).tar.gz \
          -C / etc/secrets etc/litellm 2>/dev/null || true
      '';
      User = "root";
      Group = "root";
    };
  };

  systemd.timers.litellm-env-backup = {
    description = "Daily LiteLLM environment file backup";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 02:45:00";
      Persistent = true;
    };
  };

  # Cleanup old backups (monthly) - prevent disk fill
  systemd.services.cleanup-backups = {
    description = "Cleanup old backups";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "cleanup-backups" ''
        ${pkgs.findutils}/bin/find /var/backup -type f -mtime +30 -delete
      '';
      User = "root";
    };
  };

  systemd.timers.cleanup-backups = {
    description = "Monthly cleanup of old backups";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "monthly";
      Persistent = true;
    };
  };

  # ============================================================================
  # FILESYSTEM STRUCTURE
  # ============================================================================
  
  systemd.tmpfiles.rules = [
    "d /var/backup/postgresql 0700 postgres postgres -"
    "d /var/backup/redis 0755 redis-litellm redis-litellm -"
    "d /var/backup/litellm-env 0755 root root -"
  ];

  # ============================================================================
  # SYSTEM STATE VERSION - DO NOT CHANGE after initial install
  # See: https://nixos.org/manual/nixos/stable/options#opt-system.stateVersion
  # ============================================================================
  
  system.stateVersion = "25.05";
}