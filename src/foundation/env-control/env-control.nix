# ----------------------------------------
# env-control — an Environment's control plane (ADR-054 D3).
#
# The VM the Environment's Stack managers run on. Each Stack manager is an
# application module installed onto it by module-manager; its executables and
# descriptor go under /var/lib/tappaas/stack/<name>/ (D7), its config and
# desired state under ~tappaas/config/<stack>/ (D12). Nothing here knows a
# Stack: the stackHost service makes a manager's directories when it is
# installed.
# ----------------------------------------

{ config, lib, pkgs, modulesPath, system, ... }:

{
  imports = [
    /etc/nixos/hardware-configuration.nix
    # The TAPPaaS NixOS baseline every VM shares (#324).
    /etc/nixos/tappaas-common.nix
    /etc/nixos/tappaas-backup.nix
  ];

  # The instance's own name (env-control-<env>), so its DNS name follows it.
  networking.hostName = let
    cfg = if builtins.pathExists ./env-control.json
          then builtins.fromJSON (builtins.readFile ./env-control.json)
          else {};
  in lib.mkDefault (cfg.vmname or "env-control");

  services.openssh.settings = { PasswordAuthentication = false; PermitRootLogin = "no"; };

  # SSH, and the Environment Console (D7) for the proxy; who may reach the
  # console is the site's decision, made by network:proxy and network:rules.
  networking.firewall = {
    enable = true;
    allowedTCPPorts = [ 22 9097 ];
  };

  # The Environment Console (ADR-054 D7). Its build is the mothership's
  # console, copied here by env-control's update (nix copy) and linked as
  # /var/lib/tappaas/env-console/current; its settings (environment, group,
  # the proxy's address) are in the env file the same update writes. It runs as
  # env-console, never tappaas, and may run only the Stack managers' own
  # binaries, each as its manager's user (sudo, below).
  # stack-managers is made by stackHost when it adds a manager's user, as the
  # stack-<stack> groups are, so a rebuild never resets its members.
  users.groups.env-console = { };
  users.users.env-console = {
    isSystemUser = true;
    group = "env-console";
    home = "/var/lib/tappaas/env-console";
  };
  security.sudo.extraRules = [
    {
      users = [ "env-console" ];
      runAs = "%stack-managers";
      commands = [ { command = "/var/lib/tappaas/stack/*/bin/*"; options = [ "NOPASSWD" ]; } ];
    }
  ];
  systemd.services.tappaas-env-console = {
    description = "TAPPaaS Environment Console";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    unitConfig.ConditionPathExists = [ "/var/lib/tappaas/env-console/current/bin/console" "/var/lib/tappaas/env-console/env" ];
    # A manager's verb runs with this PATH (sudo keeps it): what a manager
    # calls must be on it, as on the sweep's below.
    path = [ "/run/wrappers" pkgs.curl pkgs.jq ];
    serviceConfig = {
      User = "env-console";
      Group = "env-console";
      EnvironmentFile = "/var/lib/tappaas/env-console/env";
      ExecStart = "/var/lib/tappaas/env-console/current/bin/console environment";
      Restart = "always";
      RestartSec = 5;
    };
  };

  # The Environment CMDB (ADR-054 D13): cmdb-controller in its environment
  # mode, with a store of its own. Its build is the mothership's, copied here by
  # env-control's update and linked as /var/lib/env-cmdb/current. It runs as
  # env-cmdb and reaches its database over PostgreSQL's socket by peer
  # authentication; nothing else may. Its API listens on loopback only:
  #   - each Stack manager reports with a token of its own (tokens/<component>,
  #     made by stackHost, the manager's copy in its credentials/), and may
  #     report only objects of the classes its model declares;
  #   - the Environment Console reads with reader-token.
  # It has no model of its own: it reads each manager's cmdb-model.json from
  # /var/lib/tappaas/stack/ and starts again when a manager comes or goes.
  services.postgresql = {
    enable = true;
    package = pkgs.postgresql_16;
    ensureDatabases = [ "env-cmdb" ];
    ensureUsers = [ { name = "env-cmdb"; ensureDBOwnership = true; } ];
  };
  # btree_gist carries the history's exclusion constraints (cmdb-v1.sql).
  systemd.services.env-cmdb-db = {
    description = "Give the Environment CMDB's database btree_gist";
    wantedBy = [ "multi-user.target" ];
    after = [ "postgresql.service" "postgresql-setup.service" ];
    requires = [ "postgresql.service" ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; User = "postgres"; };
    script = ''
      ${config.services.postgresql.package}/bin/psql -d env-cmdb -v ON_ERROR_STOP=1 \
        -c 'CREATE EXTENSION IF NOT EXISTS btree_gist'
    '';
  };
  users.groups.env-cmdb = { };
  users.users.env-cmdb = {
    isSystemUser = true;
    group = "env-cmdb";
    home = "/var/lib/env-cmdb";
  };
  # The reader token: env-cmdb's, readable by the console's group.
  systemd.services.env-cmdb-token = {
    description = "Generate the token the Environment Console reads the CMDB with";
    wantedBy = [ "multi-user.target" ];
    before = [ "env-cmdb.service" ];
    unitConfig.ConditionPathExists = "!/var/lib/env-cmdb/reader-token";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "env-cmdb-token" ''
        ${pkgs.openssl}/bin/openssl rand -hex 32 \
          | ${pkgs.coreutils}/bin/install -m 0640 -o env-cmdb -g env-console /dev/stdin /var/lib/env-cmdb/reader-token
      '';
    };
  };
  # The health token (ADR-055 D8): env-health, the one writer of findings and
  # conditions, writes with it; the CMDB lets it write only those, on any class.
  # A copy in the tokens folder names the writer (env-health), one readable by
  # the console's group lets env-health (run as env-console) use it.
  systemd.services.env-cmdb-health-token = {
    description = "Generate the token env-health writes findings and conditions with";
    wantedBy = [ "multi-user.target" ];
    before = [ "env-cmdb.service" ];
    after = [ "systemd-tmpfiles-setup.service" ];
    unitConfig.ConditionPathExists = "!/var/lib/env-cmdb/health-token";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "env-cmdb-health-token" ''
        t=$(${pkgs.openssl}/bin/openssl rand -hex 32)
        printf '%s\n' "$t" | ${pkgs.coreutils}/bin/install -m 0600 -o env-cmdb -g env-cmdb /dev/stdin /var/lib/env-cmdb/tokens/env-health
        printf '%s\n' "$t" | ${pkgs.coreutils}/bin/install -m 0640 -o env-cmdb -g env-console /dev/stdin /var/lib/env-cmdb/health-token
      '';
    };
  };
  systemd.services.env-cmdb = {
    description = "The Environment CMDB (cmdb-controller, environment mode)";
    wantedBy = [ "multi-user.target" ];
    after = [ "postgresql.service" "env-cmdb-db.service" "env-cmdb-token.service" "env-cmdb-health-token.service" ];
    requires = [ "postgresql.service" "env-cmdb-db.service" ];
    wants = [ "env-cmdb-token.service" ];
    unitConfig.ConditionPathExists = "/var/lib/env-cmdb/current/bin/cmdb-controller";
    environment = {
      CMDB_MODE = "environment";
      CMDB_PGDATABASE = "env-cmdb";
      CMDB_PGUSER = "env-cmdb";
      CMDB_LISTEN = "127.0.0.1:9098";
      CMDB_TOKEN_FILE = "/var/lib/env-cmdb/reader-token";
      CMDB_TOKENS_DIR = "/var/lib/env-cmdb/tokens";
      CMDB_STACK_DIR = "/var/lib/tappaas/stack";
      CMDB_SHARE = "/var/lib/env-cmdb/current";
    };
    serviceConfig = {
      User = "env-cmdb";
      Group = "env-cmdb";
      ExecStart = "/var/lib/env-cmdb/current/bin/cmdb-controller serve";
      # It exits when the models or tokens change, and is started again.
      Restart = "always";
      RestartSec = 3;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
    };
  };

  # The Environment's sweep (ADR-054 D13): each Stack manager's
  # `report --discover` (what its modules hold, into the Environment CMDB) and
  # `drift --json` (its desired state against that), nightly before the update
  # window and right after a manager is delivered (stack-deploy.sh starts it).
  # Run as env-console, which may already run the managers' own binaries, each
  # as its manager's user (sudo, above): the sweep needs no right of its own.
  # Each manager's outcome goes to /var/lib/tappaas/env-console/sweep/, which
  # the console shows; sweep.json says when it ran and what failed. A manager
  # whose drift --json is version 2 (ADR-055 D13) also leaves its findings,
  # the rules it could not decide and what it could not reach.
  systemd.services.env-stack-sweep = {
    description = "Sweep the Stack managers: report --discover, then drift";
    after = [ "env-cmdb.service" ];
    path = [ "/run/wrappers" pkgs.jq pkgs.coreutils pkgs.findutils pkgs.curl ];
    serviceConfig = {
      Type = "oneshot";
      User = "env-console";
      Group = "env-console";
      TimeoutStartSec = "2h";
    };
    script = ''
      out=/var/lib/tappaas/env-console/sweep
      mkdir -p "$out"
      started=$(date -u +%Y-%m-%dT%H:%M:%SZ) failed=()
      # A manager just delivered restarts the CMDB for its model: wait (up to a
      # minute) until its health names every manager that ships a model, taken
      # or left out, and it started after the newest model was put here, so no
      # report lands on a CMDB that does not know its classes.
      want=$(for d in /var/lib/tappaas/stack/*/descriptor.json; do [ -f "$d" ] && jq -r 'select(.cmdbModel) | .component' "$d"; done | sort -u)
      newest=$(stat -c %Y /var/lib/tappaas/stack/*/descriptor.json /var/lib/tappaas/stack/*/cmdb-model.json 2>/dev/null | sort -n | tail -1) || newest=""
      for _ in $(seq 1 30); do
        h=$(printf 'Authorization: Bearer %s' "$(cat /var/lib/env-cmdb/reader-token 2>/dev/null)" \
              | curl -s -m 5 -H @- http://127.0.0.1:9098/v1/health) || h=""
        got=$(jq -r '[.data.models[]?, (.data.modelProblems[]? | .component)] | .[]' <<<"$h" 2>/dev/null | sort -u) || got=""
        since=$(jq -r '.data.started // empty' <<<"$h" 2>/dev/null) || since=""
        fresh=1
        if [ -n "$since" ] && [ -n "$newest" ]; then
          at=$(date -d "$since" +%s 2>/dev/null) || at=0
          [ "$at" -gt "$newest" ] || fresh=0
        fi
        [ -n "$h" ] && [ "$fresh" = 1 ] && [ -z "$(comm -23 <(echo "$want") <(echo "$got"))" ] && break
        sleep 2
      done
      for desc in /var/lib/tappaas/stack/*/descriptor.json; do
        [ -f "$desc" ] || continue
        c=$(jq -r '.component // ""' "$desc")
        bin="/var/lib/tappaas/stack/$c/bin/$c"
        [ -n "$c" ] && [ -x "$bin" ] || continue
        # A manager's verbs, as the console runs them: as its own user, never a shell.
        # (the unit's shell has set -e: a failing verb is recorded, not the end of the sweep)
        rep=$(timeout 30m sudo -n -u "$c" -- "$bin" report --discover 2>&1) && rrc=0 || rrc=$?
        dri=$(timeout 30m sudo -n -u "$c" -- "$bin" drift --json 2>/dev/null) && drc=0 || drc=$?
        jq -n --arg c "$c" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson rrc "$rrc" --arg rep "$rep" \
              --argjson drc "$drc" --arg dri "$dri" \
          '{component: $c, time: $t,
            report: {rc: $rrc, output: ($rep | .[-4000:])},
            drift: ({rc: $drc, items: (try ($dri | fromjson | .drift) catch null)}
                    + (try ($dri | fromjson | if .version == 2
                            then {version, findings, notDecided, unreached} else {} end) catch {}))}' \
          > "$out/$c.json.new" && mv "$out/$c.json.new" "$out/$c.json"
        [ "$rrc" -eq 0 ] && [ "$drc" -eq 0 ] || failed+=("$c")
      done
      # The outcome of a manager that is gone goes with it.
      for f in "$out"/*.json; do
        [ -f "$f" ] || continue
        b=$(basename "$f" .json)
        [ "$b" = sweep ] || [ -d "/var/lib/tappaas/stack/$b" ] || rm -f "$f"
      done
      jq -n --arg s "$started" --arg e "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --args '{started: $s, ended: $e, failed: $ARGS.positional}' "''${failed[@]}" \
        > "$out/sweep.json.new" && mv "$out/sweep.json.new" "$out/sweep.json"
      # The Stack rules (ADR-055 D7): env-health turns what the managers found
      # into findings and conditions in the Environment CMDB. Its failure is
      # said, and is not the sweep's.
      if [ -x /var/lib/tappaas/env-console/current/bin/console ]; then
        /var/lib/tappaas/env-console/current/bin/console env-health assess || echo "env-health assess failed" >&2
      fi
      [ ''${#failed[@]} -eq 0 ] || { echo "the sweep failed for: ''${failed[*]}" >&2; exit 1; }
    '';
  };

  # Every hour, the rules the Environment CMDB alone decides (ADR-055 D7): an
  # end date crossing a step is seen the same hour, not the next night.
  systemd.services.env-health = {
    description = "Stack rules: the hourly pass over the Environment CMDB";
    after = [ "env-cmdb.service" ];
    unitConfig.ConditionPathExists = [ "/var/lib/tappaas/env-console/current/bin/console" "/var/lib/env-cmdb/health-token" ];
    serviceConfig = {
      Type = "oneshot";
      User = "env-console";
      Group = "env-console";
      SyslogIdentifier = "tappaas-env-health";
      ExecStart = "/var/lib/tappaas/env-console/current/bin/console env-health assess --cmdb-only";
    };
  };
  systemd.timers.env-health = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "hourly"; RandomizedDelaySec = "5m"; Persistent = true; };
  };
  systemd.timers.env-stack-sweep = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "*-*-* 01:30:00"; RandomizedDelaySec = "20m"; Persistent = true; };
  };

  # Where Stack managers live (D7) and keep their state (D12). The tappaas user
  # is the baseline's, and its group is `users`: there is no group tappaas.
  # Each manager runs as a user of its own (stackHost makes it), so ~tappaas
  # and ~tappaas/config can be passed through but not listed;
  # ~tappaas/config/<stack>/ is open to its Stack's group only.
  users.users.tappaas.homeMode = "711";
  systemd.tmpfiles.rules = [
    "d /var/lib/tappaas 0755 root root -"
    "d /var/lib/tappaas/stack 0755 tappaas users -"
    "d /home/tappaas/config 0711 tappaas users -"
    "d /var/lib/tappaas/env-console 0750 env-console env-console -"
    # passed through to reader-token; tokens/ is env-cmdb's alone
    "d /var/lib/env-cmdb 0711 env-cmdb env-cmdb -"
    "d /var/lib/env-cmdb/tokens 0700 env-cmdb env-cmdb -"
  ];

  environment.systemPackages = with pkgs; [ jq curl ];

  # A paid Stack manager comes as one ready binary (ADR-054 D8): a generic
  # x86_64 Linux program that asks for the standard loader,
  # /lib64/ld-linux-x86-64.so.2, which NixOS does not have. nix-ld puts a shim
  # there that starts it with this system's own loader and libraries (glibc,
  # libstdc++), with no environment needed, so it starts the same under sudo,
  # as the console and the sweep run a manager. stack-deploy.sh starts each new
  # binary once before it switches to it, so one that still does not start
  # leaves the version there running.
  programs.nix-ld.enable = true;

  system.stateVersion = "25.05";
}
