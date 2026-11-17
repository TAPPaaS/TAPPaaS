# Spike #930 (throwaway): Artifact Keeper, its compose trimmed to PostgreSQL,
# the backend, the web UI and Caddy. No OpenSearch (PostgreSQL full-text
# search instead), no Trivy, no OpenSCAP, no Dependency-Track.
{ config, lib, pkgs, modulesPath, ... }:

let
  backendImage = "ghcr.io/artifact-keeper/artifact-keeper-backend:1.11.14";
  webImage = "ghcr.io/artifact-keeper/artifact-keeper-web:1.11.2";
  pgImage = "docker.io/library/postgres:18-alpine";
  caddyImage = "docker.io/library/caddy:2-alpine";
  state = "/var/lib/ak";

  # Upstream docker/Caddyfile (main, 2026-11-17) without its SITE_ADDRESS block.
  caddyfile = pkgs.writeText "Caddyfile" ''
    {
    	auto_https disable_redirects
    }

    (backend_routes) {
    	# API and health endpoints
    	reverse_proxy /api/* backend:8080
    	reverse_proxy /health backend:8080
    	reverse_proxy /livez backend:8080
    	reverse_proxy /readyz backend:8080
    	reverse_proxy /metrics backend:8080
    	reverse_proxy /swagger-ui* backend:8080
    	# OCI / Docker registry
    	reverse_proxy /v2 backend:8080
    	reverse_proxy /v2/* backend:8080
    	# Native package format handlers — route directly to backend
    	# so requests avoid the Next.js middleware proxy hop. Keep this list in
    	# step with `format_routes` in backend/src/api/routes.rs: a prefix that is
    	# missing here falls through to the web UI and gets its HTML 404 (#4482,
    	# #1772). scripts/ci/check-caddy-format-routes.sh enforces it.
    	reverse_proxy /general/* backend:8080
    	reverse_proxy /maven/* backend:8080
    	reverse_proxy /npm/* backend:8080
    	reverse_proxy /pypi/* backend:8080
    	reverse_proxy /nuget/* backend:8080
    	reverse_proxy /cargo/* backend:8080
    	reverse_proxy /gems/* backend:8080
    	reverse_proxy /go/* backend:8080
    	reverse_proxy /helm/* backend:8080
    	reverse_proxy /debian/* backend:8080
    	reverse_proxy /rpm/* backend:8080
    	reverse_proxy /alpine/* backend:8080
    	reverse_proxy /pacman/* backend:8080
    	reverse_proxy /composer/* backend:8080
    	reverse_proxy /conan/* backend:8080
    	reverse_proxy /conda/* backend:8080
    	# rattler's token-in-URL layout for conda: /t/<token>/conda/<repo>/... (#4555)
    	reverse_proxy /t/* backend:8080
    	reverse_proxy /swift/* backend:8080
    	reverse_proxy /terraform/* backend:8080
    	reverse_proxy /cocoapods/* backend:8080
    	reverse_proxy /hex/* backend:8080
    	reverse_proxy /pub/* backend:8080
    	reverse_proxy /lfs/* backend:8080
    	reverse_proxy /ivy/* backend:8080
    	reverse_proxy /chef/* backend:8080
    	reverse_proxy /puppet/* backend:8080
    	reverse_proxy /ansible/* backend:8080
    	reverse_proxy /cran/* backend:8080
    	reverse_proxy /bazel/* backend:8080
    	reverse_proxy /huggingface/* backend:8080
    	reverse_proxy /mcp/* backend:8080
    	reverse_proxy /jetbrains/* backend:8080
    	reverse_proxy /agentplugins/* backend:8080
    	reverse_proxy /vscode/* backend:8080
    	reverse_proxy /proto/* backend:8080
    	reverse_proxy /incus/* backend:8080
    	reverse_proxy /lxc/* backend:8080
    	reverse_proxy /ext/* backend:8080
    }


    :80 {
    	import backend_routes
    	reverse_proxy web:3000
    }
  '';

  compose = pkgs.writeText "ak-compose.yml" ''
    name: ak
    services:
      postgres:
        image: ${pgImage}
        restart: unless-stopped
        env_file: [ /run/ak/pg.env ]
        environment:
          POSTGRES_USER: registry
          POSTGRES_DB: artifact_registry
        volumes:
          - ${state}/pg:/var/lib/postgresql
        healthcheck:
          test: ["CMD-SHELL", "pg_isready -U registry -d artifact_registry"]
          interval: 10s
          timeout: 5s
          retries: 10
      backend:
        image: ${backendImage}
        restart: unless-stopped
        depends_on:
          postgres:
            condition: service_healthy
        env_file: [ /run/ak/backend.env ]
        environment:
          STORAGE_PATH: /data/storage
          BACKUP_PATH: /data/backups
          PLUGINS_DIR: /data/plugins
          ENVIRONMENT: development
          RUST_LOG: info
          HOST: 0.0.0.0
          PORT: "8080"
          ALLOW_HTTP_INTEGRATIONS: "1"
          MAX_UPLOAD_SIZE: "10737418240"
        volumes:
          - ${state}/storage:/data/storage
          - ${state}/backups:/data/backups
          - ${state}/plugins:/data/plugins
      web:
        image: ${webImage}
        restart: unless-stopped
        depends_on: [ backend ]
        environment:
          BACKEND_URL: http://backend:8080
      caddy:
        image: ${caddyImage}
        restart: unless-stopped
        depends_on: [ backend, web ]
        ports:
          - "80:80"
        volumes:
          - ${caddyfile}:/etc/caddy/Caddyfile:ro
          - ${state}/caddy:/data
  '';

  akUp = pkgs.writeShellScript "ak-up" ''
    set -euo pipefail
    install -d -m 0755 ${state} ${state}/pg ${state}/storage ${state}/backups ${state}/plugins ${state}/caddy
    # The backend runs as uid 1001 (the upstream scan-workspace-init does the same).
    chown -R 1001:0 ${state}/storage ${state}/backups ${state}/plugins
    install -d -m 0700 ${state}/secrets /run/ak
    s=${state}/secrets
    for k in pg jwt admin; do
      [ -s "$s/$k" ] || (umask 077; ${pkgs.openssl}/bin/openssl rand -hex 24 > "$s/$k")
    done
    umask 077
    echo "POSTGRES_PASSWORD=$(cat $s/pg)" > /run/ak/pg.env
    {
      echo "DATABASE_URL=postgresql://registry:$(cat $s/pg)@postgres:5432/artifact_registry?sslmode=disable"
      echo "JWT_SECRET=$(cat $s/jwt)"
      echo "ADMIN_PASSWORD=$(cat $s/admin)"
      [ -s ${state}/local.env ] && cat ${state}/local.env || true
    } > /run/ak/backend.env
    for i in $(seq 1 30); do ${pkgs.getent}/bin/getent hosts ghcr.io >/dev/null && break; sleep 10; done
    for i in 1 2 3 4 5; do
      ${pkgs.docker-compose}/bin/docker-compose -p ak -f ${compose} up -d --remove-orphans && exit 0
      sleep 30
    done
    exit 1
  '';
in
{
  imports = [
    /etc/nixos/hardware-configuration.nix
    /etc/nixos/tappaas-common.nix
  ];

  networking.hostName = lib.mkDefault "spike-ak";
  networking.firewall = { enable = true; allowedTCPPorts = [ 22 80 ]; };
  services.openssh.settings = { PasswordAuthentication = false; PermitRootLogin = "no"; };

  virtualisation.docker = { enable = true; daemon.settings.insecure-registries = [ "spike-ak-test.test.internal" "spike-zot-test.test.internal:5000" ]; };
  environment.systemPackages = with pkgs; [ jq curl docker-compose oras skopeo python3 nodejs_22 ];
  environment.etc."ak/compose.yml".source = compose;

  systemd.services.ak = {
    description = "Artifact Keeper (spike #930)";
    after = [ "docker.service" "network-online.target" ];
    wants = [ "network-online.target" ];
    requires = [ "docker.service" ];
    wantedBy = [ "multi-user.target" ];
    path = [ pkgs.docker pkgs.coreutils ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = akUp;
      ExecStop = "${pkgs.docker-compose}/bin/docker-compose -p ak -f ${compose} down";
      TimeoutStartSec = "15min";
    };
    restartTriggers = [ compose ];
  };

  system.stateVersion = "25.05";
}
