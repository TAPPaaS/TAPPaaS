# Copyright (c) 2026 TAPPaaS org
#
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# ============================================================================
# TAPPaaS - Vikunja
# ============================================================================
# Self-contained NixOS configuration, applied by update-os.sh on install and
# every update (built on the mothership against the release's nixpkgs).
#
# Vikunja (AGPL-3.0+) is one Go binary with its web app built in, on port 3456.
# The service module is the pinned release's `services.vikunja`.
#
# What TAPPaaS adds:
#   - Postgres on the VM over its Unix socket, peer authentication, no password;
#     a daily pg_dump to /var/backup/vikunja, kept 14 days;
#   - the signing secret made once and kept (/var/lib/vikunja-secrets), so a
#     restart does not sign everyone out;
#   - sign-in with Authentik: identity:identity writes /etc/secrets/vikunja.env
#     and restarts vikunja-env.service, which rebuilds Vikunja's environment and
#     restarts Vikunja. With a client, local login is off; without one,
#     registration is closed and nobody can sign in. Registration through
#     Vikunja's own form is always off. Members of the Authentik group
#     `devops` arrive in the claim vikunja_groups (scope vikunja_scope) and form
#     the Vikunja team "devops";
#   - Caddy (on the firewall) as the only trusted proxy for X-Forwarded-For;
#   - the Forgejo link, when forgejo:issues has written
#     /etc/secrets/forgejo-issues.env: the relay forgejo-link (forgejo-link.nix)
#     on port 3457 mirrors the issues of the linked organisations into Vikunja and
#     turns "task 123" in commits and pull requests into comments. It acts in
#     Vikunja as the local user forgejo-link, with an API token this file's
#     forgejo-link-setup makes and writes into Vikunja's token table (Vikunja has
#     no CLI for tokens and keeps only their SHA-256);
#   - read-only consumers (vikunja:tasks): the local user tasks-reader, made
#     the same way, with a token that may only read projects, views, tasks,
#     labels, comments and users. vikunja:tasks hands it to the modules that
#     list the service in integratesWith and adds the reader to the team they
#     name (vikunja-reader-setup, vikunja-reader-team);
#   - the roadmap writer (ADR-053 D11): the local user roadmap-writer, made the
#     same way, with a token that may do what the roadmap scripts in release/
#     do (seed, cut, generate, edit, the public seed) and no more. It joins the
#     Forgejo link's team and owns the roadmap's labels (Vikunja lets only a
#     label's owner change it). update.sh copies the token to tappaas-cicd,
#     where the scripts run (vikunja-roadmap-setup).
# ============================================================================

{ config, lib, pkgs, ... }:

let
  # The release's package, like every NixOS module here: Vikunja moves when
  # the release's nixpkgs moves.
  vikunjaPkg = pkgs.vikunja;

  port = 3456;
  secretsDir = "/var/lib/vikunja-secrets";
  envDir = "/run/vikunja-env";

  # The address people reach Vikunja at -- its OIDC callback, its CalDAV URLs
  # and its links are built from it. update-os.sh ships the module's config
  # beside this file as /etc/nixos/vikunja.json, with the name the proxy
  # publishes it under and whether that name has a public record (the immich
  # idiom). Unpublished, it is the VM's own name.
  moduleCfg = if builtins.pathExists ./vikunja.json
              then builtins.fromJSON (builtins.readFile ./vikunja.json)
              else {};
  proxyCfg = (moduleCfg.config or {})."network:proxy" or {};
  proxyDomain = proxyCfg.proxyDomain or (moduleCfg.proxyDomain or "");
  published = proxyDomain != "" && (moduleCfg.proxyPublished or true);
  zone0 = let z = moduleCfg.zone0 or null; in if z == null then "srvWork" else z;  # `or` misses an explicit null
  internalHost = "${moduleCfg.vmname or "vikunja"}.${zone0}.internal";
  scheme = if published then "https" else "http";
  # The module builds service.publicurl from these two: ${scheme}://${hostname}/
  hostname = if published then proxyDomain else "${internalHost}:${toString port}";

  # Caddy runs on the OPNsense firewall, which holds the gateway address of
  # every zone (10.x.y.1); over IPv6 it comes from the firewall's address in
  # this zone (the immich idiom).
  proxySourceV6 = moduleCfg.proxySourceV6 or "";
  trustedProxies = lib.concatStringsSep ","
    # A CIDR each: Vikunja ignores a bare address ("invalid CIDR address").
    ([ "10.0.0.0/8" ] ++ lib.optional (proxySourceV6 != "")
      (if lib.hasInfix "/" proxySourceV6 then proxySourceV6 else "${proxySourceV6}/128"));

  # -- The Forgejo link -------------------------------------------------------
  forgejoLink = import ./forgejo-link.nix { inherit pkgs; };
  linkEnv = "/etc/secrets/forgejo-issues.env";
  linkSecrets = "/var/lib/forgejo-link-secrets";
  linkRun = "/run/forgejo-link";
  psql = "${config.services.postgresql.package}/bin/psql";
  # What the relay may do in Vikunja: make and share its projects, make and
  # change tasks, labels and comments, look up users.
  linkPermissions = pkgs.writeText "forgejo-link-permissions.json" (builtins.toJSON {
    projects = [ "create" "read_all" "read_one" "update" ];
    projects_teams = [ "create" "read_all" ];
    tasks = [ "create" "read_all" "read_one" "update" ];
    tasks_labels = [ "create" "read_all" "delete" ];
    tasks_comments = [ "create" "read_all" ];
    labels = [ "create" "read_all" "read_one" ];
    users = [ "read_all" ];
  });

  # The Vikunja team the linked organisations' projects are shared with: the
  # team made from the Authentik group forgejo:issues names (issueTeam), with
  # forgejo-link made a member of it. It exists only after a member has signed
  # in once, so it is looked up again every ten minutes (forgejo-link-team.timer).
  linkTeam = pkgs.writeShellScript "forgejo-link-team" ''
    set -euo pipefail
    [ -r ${linkEnv} ] || exit 0
    group="$(sed -n 's/^LINK_TEAM=//p' ${linkEnv} | tail -1)"
    case "$group" in *[!A-Za-z0-9_-]*|"") exit 0 ;; esac
    id="$(runuser -u postgres -- ${psql} -d vikunja -Atc "select id from teams where external_id = '$group' order by id limit 1")"
    # Vikunja shares a project only with a team the sharer can read: a member.
    # The team is synced from Authentik for each person at their sign-in;
    # forgejo-link never signs in, so its membership stays.
    if [ -n "$id" ]; then
      runuser -u postgres -- ${psql} -d vikunja -Atc "insert into team_members (team_id, user_id, admin, created)
        select $id, u.id, false, now() from users u where u.username in ('forgejo-link', '${writerUser}')
        and not exists (select 1 from team_members m where m.team_id = $id and m.user_id = u.id)" >/dev/null
    fi
    install -d -m 0755 ${linkRun}
    printf '%s\n' "$id" > ${linkRun}/team-id.new
    chmod 0644 ${linkRun}/team-id.new
    mv ${linkRun}/team-id.new ${linkRun}/team-id
  '';

  # The relay's account in Vikunja: the local user forgejo-link (made with
  # Vikunja's CLI) and its API token, written straight into api_tokens.
  linkSetup = pkgs.writeShellScript "forgejo-link-setup" ''
    set -euo pipefail
    umask 077
    install -d -m 0700 ${linkSecrets}
    install -d -m 0755 ${linkRun}
    q() { runuser -u postgres -- ${psql} -v ON_ERROR_STOP=1 -d vikunja -Atc "$1"; }
    for _ in $(seq 1 60); do
      curl -sf --max-time 5 http://127.0.0.1:${toString port}/api/v1/info >/dev/null && break
      sleep 2
    done

    uid="$(q "select id from users where username = 'forgejo-link'")"
    if [ -z "$uid" ]; then
      systemd-run --quiet --wait --pipe --collect \
        --property=DynamicUser=yes --property=User=vikunja --property=StateDirectory=vikunja \
        --property=EnvironmentFile=${envDir}/env --working-directory=/var/lib/vikunja \
        ${vikunjaPkg}/bin/vikunja user create --username forgejo-link \
          --email forgejo-link@tappaas.invalid --password "$(openssl rand -hex 24)" >/dev/null
      uid="$(q "select id from users where username = 'forgejo-link'")"
      [ -n "$uid" ] || { echo "forgejo-link-setup: could not make the Vikunja user forgejo-link" >&2; exit 1; }
      echo "forgejo-link-setup: Vikunja user forgejo-link made ($uid)"
    fi

    perms="$(cat ${linkPermissions})"
    token=""
    [ -s ${linkSecrets}/token ] && token="$(cat ${linkSecrets}/token)"
    case "$token" in tk_*) ;; *) token="tk_$(openssl rand -hex 20)"; printf '%s' "$token" > ${linkSecrets}/token ;; esac
    sha="$(printf '%s' "$token" | sha256sum | cut -d' ' -f1)"
    last8="$(printf '%s' "$token" | tail -c 8)"
    if [ -z "$(q "select id from api_tokens where token_sha256 = '$sha' and owner_id = $uid")" ]; then
      q "delete from api_tokens where owner_id = $uid and title = 'forgejo-link'" >/dev/null
      q "insert into api_tokens (title, token_last_eight, token_sha256, permissions, expires_at, created, owner_id)
         values ('forgejo-link', '$last8', '$sha', '$perms', '2099-12-31 00:00:00', now(), $uid)" >/dev/null
      echo "forgejo-link-setup: API token of forgejo-link written"
    else
      q "update api_tokens set permissions = '$perms' where token_sha256 = '$sha'" >/dev/null
    fi
    printf 'VIKUNJA_TOKEN=%s\n' "$token" > ${linkRun}/env
    ${linkTeam}
  '';

  # -- Read-only consumers (vikunja:tasks) ------------------------------------
  # A second module-made local user, tasks-reader, whose API token may only
  # read. The vikunja:tasks service hands the token to the modules that list
  # it in integratesWith (the Leantime trial's sync, the roadmap generator).
  # Route groups as Vikunja 2.7.1 names them (pkg/models/api_routes.go).
  readerUser = "tasks-reader";
  readerSecrets = "/var/lib/vikunja-reader-secrets";
  readerRun = "/run/vikunja-reader";
  # The Authentik groups whose Vikunja teams the reader joins: one file per
  # consumer, written by vikunja:tasks install-service (its tasksTeam).
  readerTeamsDir = "/etc/vikunja-tasks/teams";
  readerPermissions = pkgs.writeText "tasks-reader-permissions.json" (builtins.toJSON {
    projects = [ "read_all" "read_one" ];
    projects_views = [ "read_all" "read_one" ];
    projects_views_tasks = [ "read_all" ];
    tasks = [ "read_all" "read_one" ];
    tasks_labels = [ "read_all" ];
    tasks_comments = [ "read_all" "read_one" ];
    labels = [ "read_all" "read_one" ];
    users = [ "read_all" ];
  });

  # The reader joins each named team (a row in team_members, like linkTeam):
  # Vikunja lets a user read a shared project only as a member of the team it
  # is shared with. Teams exist once a member has signed in, so this runs again
  # every ten minutes (vikunja-reader-team.timer).
  readerTeam = pkgs.writeShellScript "vikunja-reader-team" ''
    set -euo pipefail
    [ -d ${readerTeamsDir} ] || exit 0
    for f in ${readerTeamsDir}/*; do
      [ -f "$f" ] || continue
      group="$(head -1 "$f")"
      case "$group" in *[!A-Za-z0-9_-]*|"") continue ;; esac
      id="$(runuser -u postgres -- ${psql} -d vikunja -Atc "select id from teams where external_id = '$group' order by id limit 1")"
      [ -n "$id" ] || continue
      runuser -u postgres -- ${psql} -d vikunja -Atc "insert into team_members (team_id, user_id, admin, created)
        select $id, u.id, false, now() from users u where u.username = '${readerUser}'
        and not exists (select 1 from team_members m where m.team_id = $id and m.user_id = u.id)" >/dev/null
    done
  '';

  # The reader's account and token, made the way forgejo-link-setup makes its
  # own: the CLI for the user, the token row written by SQL (Vikunja keeps only
  # a token's SHA-256). The token is kept in ${readerSecrets}/token, which
  # vikunja:tasks reads over ssh.
  readerSetup = pkgs.writeShellScript "vikunja-reader-setup" ''
    set -euo pipefail
    umask 077
    install -d -m 0700 ${readerSecrets}
    q() { runuser -u postgres -- ${psql} -v ON_ERROR_STOP=1 -d vikunja -Atc "$1"; }
    for _ in $(seq 1 60); do
      curl -sf --max-time 5 http://127.0.0.1:${toString port}/api/v1/info >/dev/null && break
      sleep 2
    done

    uid="$(q "select id from users where username = '${readerUser}'")"
    if [ -z "$uid" ]; then
      systemd-run --quiet --wait --pipe --collect \
        --property=DynamicUser=yes --property=User=vikunja --property=StateDirectory=vikunja \
        --property=EnvironmentFile=${envDir}/env --working-directory=/var/lib/vikunja \
        ${vikunjaPkg}/bin/vikunja user create --username ${readerUser} \
          --email ${readerUser}@tappaas.invalid --password "$(openssl rand -hex 24)" >/dev/null
      uid="$(q "select id from users where username = '${readerUser}'")"
      [ -n "$uid" ] || { echo "vikunja-reader-setup: could not make the Vikunja user ${readerUser}" >&2; exit 1; }
      echo "vikunja-reader-setup: Vikunja user ${readerUser} made ($uid)"
    fi

    perms="$(cat ${readerPermissions})"
    token=""
    [ -s ${readerSecrets}/token ] && token="$(cat ${readerSecrets}/token)"
    case "$token" in tk_*) ;; *) token="tk_$(openssl rand -hex 20)"; printf '%s' "$token" > ${readerSecrets}/token ;; esac
    sha="$(printf '%s' "$token" | sha256sum | cut -d' ' -f1)"
    last8="$(printf '%s' "$token" | tail -c 8)"
    if [ -z "$(q "select id from api_tokens where token_sha256 = '$sha' and owner_id = $uid")" ]; then
      q "delete from api_tokens where owner_id = $uid and title = '${readerUser}'" >/dev/null
      q "insert into api_tokens (title, token_last_eight, token_sha256, permissions, expires_at, created, owner_id)
         values ('${readerUser}', '$last8', '$sha', '$perms', '2099-12-31 00:00:00', now(), $uid)" >/dev/null
      echo "vikunja-reader-setup: API token of ${readerUser} written"
    else
      q "update api_tokens set permissions = '$perms' where token_sha256 = '$sha'" >/dev/null
    fi
    ${readerTeam}
  '';

  # -- The roadmap writer (ADR-053 D11) ---------------------------------------
  # A third module-made local user, roadmap-writer, for the roadmap scripts in
  # release/ (roadmap-seed, roadmap-generate --cut, roadmap-edit,
  # roadmap-public-seed), which run on tappaas-cicd. Its token may read what the
  # generator reads and write only what they write: labels made and changed,
  # tasks made, changed, placed and deleted (the seed's kept rows), labels put on
  # and taken off tasks, the Roadmap project made and shared with a team. It may
  # not delete a project or a label. Route groups as Vikunja 2.8.0 names them
  # (pkg/models/api_routes.go): POST /tasks/:task/position is tasks.position.
  writerUser = "roadmap-writer";
  writerSecrets = "/var/lib/vikunja-roadmap-secrets";
  writerPermissions = pkgs.writeText "roadmap-writer-permissions.json" (builtins.toJSON {
    projects = [ "read_all" "read_one" "create" ];
    projects_views = [ "read_all" "read_one" ];
    projects_views_tasks = [ "read_all" ];
    projects_teams = [ "read_all" "create" ];
    tasks = [ "read_all" "read_one" "create" "update" "delete" "position" ];
    tasks_labels = [ "read_all" "create" "delete" ];
    labels = [ "read_all" "read_one" "create" "update" ];
  });
  # The roadmap's labels, by the prefixes release/roadmap_vikunja.py manages.
  writerLabels = "title like 'ease: %' or title like 'risk: %' or title like 'group: %' or title like 'wave: %'"
    + " or title like 'release: %' or title like 'roadmap: %' or title = 'from: future work'";

  # The writer's account and token, made as tasks-reader's are. It joins the
  # Forgejo link's team (linkTeam adds it beside forgejo-link), so it may change
  # the mirrored tasks shared with that team. It then takes over the roadmap's
  # labels: Vikunja lets only a label's owner change it, and labels made before
  # (by the test seed's temporary token, or by hand) would otherwise stay
  # out of the scripts' reach and be made twice.
  writerSetup = pkgs.writeShellScript "vikunja-roadmap-setup" ''
    set -euo pipefail
    umask 077
    install -d -m 0700 ${writerSecrets}
    q() { runuser -u postgres -- ${psql} -v ON_ERROR_STOP=1 -d vikunja -Atc "$1"; }
    for _ in $(seq 1 60); do
      curl -sf --max-time 5 http://127.0.0.1:${toString port}/api/v1/info >/dev/null && break
      sleep 2
    done

    uid="$(q "select id from users where username = '${writerUser}'")"
    if [ -z "$uid" ]; then
      systemd-run --quiet --wait --pipe --collect \
        --property=DynamicUser=yes --property=User=vikunja --property=StateDirectory=vikunja \
        --property=EnvironmentFile=${envDir}/env --working-directory=/var/lib/vikunja \
        ${vikunjaPkg}/bin/vikunja user create --username ${writerUser} \
          --email ${writerUser}@tappaas.invalid --password "$(openssl rand -hex 24)" >/dev/null
      uid="$(q "select id from users where username = '${writerUser}'")"
      [ -n "$uid" ] || { echo "vikunja-roadmap-setup: could not make the Vikunja user ${writerUser}" >&2; exit 1; }
      echo "vikunja-roadmap-setup: Vikunja user ${writerUser} made ($uid)"
    fi

    perms="$(cat ${writerPermissions})"
    token=""
    [ -s ${writerSecrets}/token ] && token="$(cat ${writerSecrets}/token)"
    case "$token" in tk_*) ;; *) token="tk_$(openssl rand -hex 20)"; printf '%s' "$token" > ${writerSecrets}/token ;; esac
    sha="$(printf '%s' "$token" | sha256sum | cut -d' ' -f1)"
    last8="$(printf '%s' "$token" | tail -c 8)"
    if [ -z "$(q "select id from api_tokens where token_sha256 = '$sha' and owner_id = $uid")" ]; then
      q "delete from api_tokens where owner_id = $uid and title = '${writerUser}'" >/dev/null
      q "insert into api_tokens (title, token_last_eight, token_sha256, permissions, expires_at, created, owner_id)
         values ('${writerUser}', '$last8', '$sha', '$perms', '2099-12-31 00:00:00', now(), $uid)" >/dev/null
      echo "vikunja-roadmap-setup: API token of ${writerUser} written"
    else
      q "update api_tokens set permissions = '$perms' where token_sha256 = '$sha'" >/dev/null
    fi

    n="$(q "with u as (update labels set created_by_id = $uid where created_by_id <> $uid and (${writerLabels}) returning 1) select count(*) from u")"
    [ "$n" = "0" ] || echo "vikunja-roadmap-setup: ${writerUser} took over $n roadmap label(s)"
    ${linkTeam} || echo "vikunja-roadmap-setup: could not join the link team (forgejo-link-team retries)" >&2
  '';

  # Once, by hand, for a Roadmap project another user made (the P5 test's):
  # roadmap-writer becomes its owner, so the seed can share it and the scripts
  # can change its tasks. `sudo vikunja-roadmap-adopt Roadmap` on the VM.
  writerAdopt = pkgs.writeShellScriptBin "vikunja-roadmap-adopt" ''
    set -euo pipefail
    title="''${1:-Roadmap}"
    case "$title" in *"'"*) echo "a title without quotes, please" >&2; exit 2 ;; esac
    q() { ${pkgs.util-linux}/bin/runuser -u postgres -- ${psql} -v ON_ERROR_STOP=1 -d vikunja -Atc "$1"; }
    uid="$(q "select id from users where username = '${writerUser}'")"
    [ -n "$uid" ] || { echo "no user ${writerUser}: systemctl start vikunja-roadmap-setup" >&2; exit 1; }
    ids="$(q "select id from projects where title = '$title' and coalesce(parent_project_id, 0) = 0")"
    [ "$(printf '%s\n' "$ids" | grep -c .)" = "1" ] \
      || { echo "need exactly one top-level project '$title', found: ''${ids:-none}" >&2; exit 1; }
    q "update projects set owner_id = $uid where id = $ids" >/dev/null
    echo "project '$title' ($ids) now belongs to ${writerUser}"
  '';

  # Builds Vikunja's environment from the kept secret, the Authentik client
  # (when there is one) and the operator's own settings. Run before every start
  # of Vikunja (vikunja-env.service).
  vikunjaEnv = pkgs.writeShellScript "vikunja-env" ''
    set -euo pipefail
    umask 077
    install -d -m 0700 ${secretsDir} ${envDir}
    secrets=${secretsDir}/secret.env
    if [ ! -s "$secrets" ]; then
      echo "VIKUNJA_SERVICE_SECRET=$(${pkgs.openssl}/bin/openssl rand -hex 32)" > "$secrets"
    fi
    # A file not written yet (no sign-in) is empty, not an error.
    readvar() { [ -r "$1" ] || return 0; sed -n "s/^$2=//p" "$1" | tail -1; }

    out=${envDir}/env.new
    {
      cat "$secrets"
      oidc=/etc/secrets/vikunja.env
      cid="$(readvar "$oidc" OIDC_CLIENT_ID)"; cse="$(readvar "$oidc" OIDC_CLIENT_SECRET)"; dis="$(readvar "$oidc" OIDC_DISCOVERY_URI)"
      if [ -n "$cid" ] && [ -n "$cse" ] && [ -n "$dis" ]; then
        # Vikunja wants the issuer and finds the discovery document itself.
        echo "VIKUNJA_AUTH_OPENID_ENABLED=true"
        echo "VIKUNJA_AUTH_OPENID_PROVIDERS_AUTHENTIK_NAME=Authentik"
        echo "VIKUNJA_AUTH_OPENID_PROVIDERS_AUTHENTIK_AUTHURL=''${dis%.well-known/openid-configuration}"
        echo "VIKUNJA_AUTH_OPENID_PROVIDERS_AUTHENTIK_CLIENTID=$cid"
        echo "VIKUNJA_AUTH_OPENID_PROVIDERS_AUTHENTIK_CLIENTSECRET=$cse"
        # vikunja_scope: the team claim identity:identity adds (teamClaim in
        # vikunja.json) -- members of the Authentik group devops.
        echo "VIKUNJA_AUTH_OPENID_PROVIDERS_AUTHENTIK_SCOPE=openid email profile vikunja_scope"
        echo "VIKUNJA_AUTH_LOCAL_ENABLED=false"
      else
        echo "VIKUNJA_AUTH_OPENID_ENABLED=false"
      fi
      # The operator's own settings last, so they win (a VIKUNJA_LICENSE_KEY
      # for Pro, a mailer, ...). Never written by TAPPaaS.
      if [ -s ${secretsDir}/local.env ]; then cat ${secretsDir}/local.env; fi
    } > "$out"
    mv "$out" ${envDir}/env
  '';
in
{
  imports = [
    /etc/nixos/hardware-configuration.nix
    # The TAPPaaS NixOS baseline every VM shares (#324).
    /etc/nixos/tappaas-common.nix
    /etc/nixos/tappaas-backup.nix
  ];

  system.stateVersion = "26.05";

  # -- Networking ------------------------------------------------------------
  # The instance's own name (vikunja-<environment> in an environment): the VM
  # registers it with DHCP, which is how <vmname>.<zone>.internal resolves.
  networking.hostName = lib.mkDefault (moduleCfg.vmname or "vikunja");

  networking.firewall = {
    enable = true;
    # 3457: the Forgejo link's relay, which answers only signed events (and
    # runs only once forgejo:issues has wired it).
    allowedTCPPorts = [ 22 port 3457 ];
  };

  # -- SSH: keys only ----------------------------------------------------------
  services.openssh.settings = { PasswordAuthentication = false; PermitRootLogin = "no"; };

  # -- Postgres ----------------------------------------------------------------
  # Vikunja runs as the dynamic user `vikunja`; peer authentication over the
  # socket maps it to the database role of the same name.
  services.postgresql = {
    enable = true;
    ensureDatabases = [ "vikunja" ];
    ensureUsers = [ { name = "vikunja"; ensureDBOwnership = true; } ];
  };

  # -- Vikunja -----------------------------------------------------------------
  services.vikunja = {
    enable = true;
    package = vikunjaPkg;
    inherit port;
    frontendScheme = scheme;
    frontendHostname = hostname;
    environmentFiles = [ "${envDir}/env" ];
    database = {
      type = "postgres";
      host = "/run/postgresql";
      user = "vikunja";
      database = "vikunja";
    };
    settings = {
      service = {
        timezone = config.time.timeZone;
        enableregistration = false;
        # Users find each other by exact e-mail or within a shared team, not
        # by searching every account on the site.
        enableopenidteamusersearch = true;
        ipextractionmethod = "xff";
        trustedproxies = trustedProxies;
      };
      cors.enable = false;
      mailer.enabled = false;
      metrics.enabled = false;
      log = {
        standard = "stdout";
        http = "off";
      };
    };
  };

  systemd.services.vikunja = {
    # postgresql.target: the server is up and ensureUsers has run.
    after = [ "postgresql.target" "vikunja-env.service" ];
    requires = [ "postgresql.target" "vikunja-env.service" ];
    # Restarting vikunja-env (identity:identity does, on a new client)
    # restarts Vikunja with the new environment.
    partOf = [ "vikunja-env.service" ];
  };

  systemd.services.vikunja-env = {
    description = "Build Vikunja's environment (secret, Authentik sign-in, local settings)";
    wantedBy = [ "multi-user.target" ];
    before = [ "vikunja.service" ];
    path = [ pkgs.coreutils pkgs.gnused ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = vikunjaEnv;
    };
  };

  # A client written or removed without a restart (identity removed, a manual
  # edit): rebuild the environment too.
  systemd.paths.vikunja-secrets = {
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathChanged = [ "/etc/secrets/vikunja.env" "${secretsDir}/local.env" ];
      Unit = "vikunja-reconfigure.service";
    };
  };
  systemd.services.vikunja-reconfigure = {
    description = "Restart Vikunja for a new sign-in or local configuration";
    serviceConfig = { Type = "oneshot"; ExecStart = "${pkgs.systemd}/bin/systemctl restart vikunja-env.service"; };
  };

  # -- The Forgejo link (forgejo:issues) ---------------------------------------
  systemd.services.forgejo-link-setup = {
    description = "Vikunja account and token of the Forgejo link";
    wantedBy = [ "multi-user.target" ];
    after = [ "vikunja.service" ];
    wants = [ "vikunja.service" ];
    unitConfig.ConditionPathExists = linkEnv;
    path = [ pkgs.coreutils pkgs.gnused pkgs.curl pkgs.openssl pkgs.systemd pkgs.util-linux ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = linkSetup;
    };
  };

  # The relay always runs: unlinked it answers /health and refuses events, so
  # port 3457 answers the update's readiness check either way.
  systemd.services.forgejo-link = {
    description = "Forgejo link: issues into Vikunja, task references from commits";
    wantedBy = [ "multi-user.target" ];
    after = [ "forgejo-link-setup.service" ];
    wants = [ "forgejo-link-setup.service" ];
    # A new link (forgejo:issues rewrites its file) restarts setup and relay.
    partOf = [ "forgejo-link-setup.service" ];
    environment = {
      VIKUNJA_URL = "http://127.0.0.1:${toString port}";
      TEAM_ID_FILE = "${linkRun}/team-id";
      STATE_DIR = "/var/lib/forgejo-link";
      LISTEN = "0.0.0.0:3457";
    };
    serviceConfig = {
      ExecStart = "${forgejoLink}/bin/forgejo-link";
      EnvironmentFile = [ "-${linkEnv}" "-${linkRun}/env" ];
      DynamicUser = true;
      StateDirectory = "forgejo-link";
      Restart = "on-failure";
      RestartSec = 10;
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
    };
  };

  systemd.paths.forgejo-link-secrets = {
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathChanged = [ linkEnv ];
      Unit = "forgejo-link-reconfigure.service";
    };
  };
  systemd.services.forgejo-link-reconfigure = {
    description = "Restart the Forgejo link for a new or removed link";
    serviceConfig = { Type = "oneshot"; ExecStart = "${pkgs.systemd}/bin/systemctl restart forgejo-link-setup.service forgejo-link.service"; };
  };

  systemd.services.forgejo-link-team = {
    description = "Find the Vikunja team the Forgejo link shares its projects with";
    after = [ "postgresql.target" ];
    path = [ pkgs.coreutils pkgs.gnused pkgs.util-linux ];
    serviceConfig = { Type = "oneshot"; ExecStart = linkTeam; };
  };
  systemd.timers.forgejo-link-team = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnBootSec = "5min"; OnUnitActiveSec = "10min"; };
  };

  # -- Read-only consumers (vikunja:tasks) -------------------------------------
  # Always made, so the token is there before a consumer is wired.
  systemd.services.vikunja-reader-setup = {
    description = "Vikunja account and read-only token for vikunja:tasks consumers";
    wantedBy = [ "multi-user.target" ];
    after = [ "vikunja.service" ];
    wants = [ "vikunja.service" ];
    path = [ pkgs.coreutils pkgs.gnused pkgs.curl pkgs.openssl pkgs.systemd pkgs.util-linux ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = readerSetup;
    };
  };

  systemd.services.vikunja-reader-team = {
    description = "Add the read-only Vikunja user to the teams its consumers name";
    after = [ "postgresql.target" ];
    path = [ pkgs.coreutils pkgs.util-linux ];
    serviceConfig = { Type = "oneshot"; ExecStart = readerTeam; };
  };
  systemd.timers.vikunja-reader-team = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnBootSec = "5min"; OnUnitActiveSec = "10min"; };
  };

  # -- The roadmap writer -------------------------------------------------------
  # Always made, so update.sh can hand its token to tappaas-cicd.
  systemd.services.vikunja-roadmap-setup = {
    description = "Vikunja account and token of the roadmap writer";
    wantedBy = [ "multi-user.target" ];
    after = [ "vikunja.service" ];
    wants = [ "vikunja.service" ];
    path = [ pkgs.coreutils pkgs.gnused pkgs.curl pkgs.openssl pkgs.systemd pkgs.util-linux ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = writerSetup;
    };
  };

  # -- Backup: daily database dump, kept 14 days --------------------------------
  # The attachments (/var/lib/private/vikunja/files) and the dumps are on the
  # VM's disk, which backup:vm takes whole.
  systemd.tmpfiles.rules = [ "d /var/backup/vikunja 0700 postgres postgres -" ];

  systemd.services.vikunja-backup = {
    description = "Vikunja daily database dump";
    after = [ "postgresql.service" ];
    requires = [ "postgresql.service" ];
    serviceConfig = {
      Type = "oneshot";
      User = "postgres";
      ExecStart = pkgs.writeShellScript "vikunja-backup" ''
        set -euo pipefail
        dest=/var/backup/vikunja/vikunja-$(date +%F).sql.gz
        ${config.services.postgresql.package}/bin/pg_dump --no-owner vikunja | ${pkgs.gzip}/bin/gzip > "$dest.tmp"
        mv "$dest.tmp" "$dest"
        ${pkgs.findutils}/bin/find /var/backup/vikunja -name 'vikunja-*.sql.gz' -mtime +14 -delete
        echo "vikunja-backup: $dest"
      '';
    };
  };
  systemd.timers.vikunja-backup = {
    description = "Daily Vikunja database dump at 02:30";
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "*-*-* 02:30:00"; Persistent = true; };
  };

  # The CLI as the service runs it, for `vikunja user ...` (INSTALL.md).
  environment.systemPackages = [
    pkgs.jq
    pkgs.openssl   # test.sh signs a check event for the Forgejo link
    writerAdopt
    (pkgs.writeShellScriptBin "vikunja-admin" ''
      exec ${pkgs.systemd}/bin/systemd-run --quiet --pty --wait --collect \
        --property=DynamicUser=yes --property=User=vikunja \
        --property=StateDirectory=vikunja \
        --property=EnvironmentFile=${envDir}/env \
        --working-directory=/var/lib/vikunja \
        ${vikunjaPkg}/bin/vikunja "$@"
    '')
  ];
}
