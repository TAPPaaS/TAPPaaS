# ----------------------------------------
# Version: 1.0.0 – tappaas PVE VM Template (common baseline)
# State: Released
# Date: 2025-10-16
# Author: Erik, Lars (Tappaas)
# Purpose:
#     Declarative common baseline NixOS configuration shared by every TAPPaaS
#     pve-nixos VM. It is intentionally hardware-agnostic — it contains NO disk,
#     filesystem or bootloader-device declarations — so it can be consumed by:
#       * a manual install   (tappaas-nixos.nix, which adds hardware-configuration.nix)
#       * a prebuilt image    (flake.nix, where the image format supplies disk/boot)
#
#     Help is available in the configuration.nix(5) man page, on
#     https://search.nixos.org/options and in the NixOS manual (`nixos-help`).
#
# Modules:
#     openssh
#     QEMU
#
# ----------------------------------------

{ config, lib, pkgs, modulesPath, ... }:

{
  # The site's own time and locale (#408, #472). /etc/nixos/tappaas-site.nix is
  # generated from config/site.json and written by update-os.sh before every
  # rebuild; a VM that has not had one yet simply keeps the NixOS defaults, which
  # is honest — nothing on the VM knows where the site is.
  imports = lib.optional (builtins.pathExists /etc/nixos/tappaas-site.nix)
    /etc/nixos/tappaas-site.nix
    # The NFS shares this guest mounts (ADR-029 D10, #766): fileSystems entries
    # written by storage:nfs, present only on a guest that declares mounts. It
    # states mounts and nothing else, so it can never collide with a module's
    # own configuration.
    ++ lib.optional (builtins.pathExists /etc/nixos/tappaas-nfs.nix)
      /etc/nixos/tappaas-nfs.nix
    # The journal client (#770): an Alloy pipeline to logging's push-only
    # receiver, written by update-os.sh while the module declares logging:logs
    # and logging is deployed. Absent, the VM ships nothing and runs no Alloy.
    ++ lib.optional (builtins.pathExists /etc/nixos/tappaas-logging.nix)
      /etc/nixos/tappaas-logging.nix;

  services.cloud-init = {
        enable = true;
        network.enable = false; # We handle networking ourselves with DHCP
        # NixOS already generates SSH host keys (sshd-keygen.service). Stop
        # cloud-init's cc_ssh module from ALSO generating them: at first boot the
        # two race, cloud-init wins, and sshd-keygen.service then fails on the
        # pre-existing keys — leaving every fresh clone in systemd "degraded"
        # state. cloud-init still injects the per-clone authorized user key.
        settings = {
          ssh_deletekeys = false;
          ssh_genkeytypes = [ ];
          # cloud-init's network stage off (#448). `network.enable = false` above
          # only keeps systemd-networkd out; the stage itself still ran on every
          # boot, applied Proxmox's `ipconfig0 ip=dhcp` by renaming ens18 -> eth0
          # (down / rename / up), and when it won in the middle of NetworkManager's
          # DHCP the guest came up with no address (logging, 2026-08-10: Loki down
          # five days). NetworkManager is the one network owner: its profile
          # matches by type, DHCP reservations are by MAC, and the hostname and
          # SSH key still come from cloud-init's other modules. Reaches every
          # module once they import this baseline (#324).
          network.config = "disabled";
        };
  };

  # cloud-init runs at boot only. When a pin changes its units, a switch would
  # restart cloud-init-local and cloud-init together; both write
  # /run/cloud-init/status.json and the loser fails the switch (exit 4).
  systemd.services.cloud-init-local.restartIfChanged = false;
  systemd.services.cloud-init.restartIfChanged = false;
  systemd.services.cloud-config.restartIfChanged = false;
  systemd.services.cloud-final.restartIfChanged = false;

  # Use the systemd-boot EFI boot loader.
  boot.loader.systemd-boot.enable = lib.mkDefault true;
  boot.loader.efi.canTouchEfiVariables = lib.mkDefault true;

  # Root filesystem default. Both real consumers override the device:
  #   * the prebuilt image — the qemu-efi image format labels root "nixos";
  #   * the manual install — hardware-configuration.nix gives the real device.
  # Declaring a default here (low priority) lets the bare config evaluate (e.g.
  # `nix flake check`) without tripping the "no root filesystem" assertion.
  fileSystems."/" = {
    device = lib.mkDefault "/dev/disk/by-label/nixos";
    fsType = lib.mkDefault "ext4";
  };

  # Initrd disk/console drivers for the Proxmox/QEMU virtual hardware.
  # The MANUAL install path gets these from the installer-generated
  # hardware-configuration.nix; the PREBUILT IMAGE path has no such file, so the
  # initrd would otherwise lack virtio drivers and stage-1 cannot find the root
  # disk (/dev/disk/by-label/nixos times out). Declared here so BOTH paths work;
  # list options merge harmlessly with hardware-configuration.nix.
  boot.initrd.availableKernelModules = [
    "ahci" "xhci_pci" "virtio_pci" "virtio_scsi" "virtio_blk"
    "sd_mod" "sr_mod" "usbhid"
  ];

  # Network
  # Option 2 (issue #302/#309): leave the hostname UNSET in the template so the
  # per-clone hostname is owned by cloud-init's local-hostname (Proxmox injects
  # it via `qm set --name <vmname>`) instead of being baked to "tappaas-nixos".
  # On its own this is not enough — cloud-init applies the name in its network
  # stage, after NetworkManager's first DHCP, so the first lease is briefly "*";
  # the tappaas-dhcp-hostname service below re-acquires DHCP once the name is set.
  # The net effect (verified on the live cluster) is that the VM self-registers
  # in DNS under <vmname> within ~40s of first boot, with NO dependency on the
  # cicd pipeline or on the consumer's nixos-rebuild overlay applying. Consumer
  # overlays still set networking.hostName = "<vmname>" for the final state.
  # Option-default priority, below mkDefault: a module importing this baseline
  # may state its own name as `lib.mkDefault "<vmname>"`, and two mkDefaults
  # that disagree are a conflict (#324).
  networking.hostName = lib.mkOptionDefault ""; # was "tappaas-nixos" — see Option 2 investigation
  networking.networkmanager.enable = true;  # Easiest to use and most distros use this by default.
  # No Wi-Fi on a VM: NetworkManager's module switches on networking.wireless for
  # its Wi-Fi backend, which ran a root wpa_supplicant on every guest with no
  # wireless device to drive — attack surface for nothing (CVE review, #788).
  # Wired networking is NetworkManager's own and unaffected.
  networking.wireless.enable = lib.mkForce false;

  # Option 2 (issue #302/#309): make the DHCP lease carry the correct per-clone
  # name autonomously, independent of the cicd install pipeline AND of whether
  # the consumer's nixos-rebuild overlay ever applies.
  #
  # Why this is needed: the per-VM hostname is delivered by Proxmox via cloud-init
  # USER-DATA, which cloud-init only processes in its network stage — so it lands
  # AFTER NetworkManager has already sent its first DHCP request. With hostName
  # left unset (above), that first request carries no name → dnsmasq records a "*"
  # lease that does not resolve. cloud-init then sets the correct hostname, but a
  # NetworkManager renew/reapply does NOT update an existing lease's name (verified
  # on the live cluster) — only a full re-acquire does.
  #
  # This oneshot runs right AFTER cloud-init.service (by which point the hostname
  # is correct) and bounces the ethernet connection, forcing a fresh DHCP DISCOVER
  # that carries the right name. Result: the VM self-registers in DNS at first
  # boot under <vmname>, with no dependency on update-os.sh or nixos-rebuild.
  systemd.services.tappaas-dhcp-hostname = {
    description = "Re-acquire DHCP so the lease carries the cloud-init hostname (TAPPaaS Option 2)";
    after = [ "cloud-init.service" "NetworkManager.service" ];
    requires = [ "cloud-init.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    # Two things are required on this NetworkManager version (both verified on the
    # live cluster):
    #   1. Set ipv4.dhcp-hostname EXPLICITLY on the ethernet profile(s). With the
    #      template hostName unset the *static* hostname is empty, and NM sends the
    #      static (not the live) hostname — so without this the lease is "*".
    #   2. Re-acquire with a full device disconnect/connect. `device reapply` /
    #      connection renew do NOT refresh an existing lease's name.
    script = ''
      hn=$(cat /proc/sys/kernel/hostname 2>/dev/null || true)
      case "$hn" in ""|localhost|"(none)")
        echo "TAPPaaS: hostname not set ('$hn') — skipping DHCP re-acquire"; exit 0 ;;
      esac
      # Set the DHCP hostname on every ethernet profile so NM advertises it.
      ${pkgs.networkmanager}/bin/nmcli -t -f NAME,TYPE connection show 2>/dev/null \
        | ${pkgs.gnugrep}/bin/grep ethernet | ${pkgs.coreutils}/bin/cut -d: -f1 \
        | while IFS= read -r c; do
            ${pkgs.networkmanager}/bin/nmcli connection modify "$c" ipv4.dhcp-hostname "$hn" 2>/dev/null || true
          done
      # Full re-acquire on the ethernet device → fresh DHCP DISCOVER carrying $hn.
      dev=$(${pkgs.networkmanager}/bin/nmcli -t -f DEVICE,TYPE device status 2>/dev/null \
              | ${pkgs.gnugrep}/bin/grep ethernet | ${pkgs.coreutils}/bin/cut -d: -f1 \
              | ${pkgs.coreutils}/bin/head -1)
      [ -z "$dev" ] && dev=eth0
      echo "TAPPaaS: re-acquiring DHCP on '$dev' so the lease carries hostname '$hn'"
      ${pkgs.networkmanager}/bin/nmcli device disconnect "$dev" 2>/dev/null || true
      ${pkgs.coreutils}/bin/sleep 1
      ${pkgs.networkmanager}/bin/nmcli device connect "$dev" 2>/dev/null || true
    '';
  };

  # ADR-030 D6: the EUI-64 profile below takes effect when the connection next
  # comes up — at the next boot for a guest that was running before it. It is
  # not reactivated during a switch (see nscd below). Until then the guest has
  # no AAAA record (dnsmasq names only the EUI-64 address); IPv4 is unaffected.

  # resolvconf restarts nscd on every DNS change. A guest's first switch
  # restarts NetworkManager, its profiles and DHCP, and in a zone with IPv6 each
  # of those changes DNS twice (the IPv4 server, then the IPv6 one from the
  # router advertisement): more than the default 5 starts in 10 s, so nscd
  # failed and with it the switch. 30 absorbs that and still stops a crash loop.
  systemd.services.nscd.startLimitBurst = 30;

  # Ensure consistent interface naming across cloned VMs.
  # Proxmox virtio NICs may appear as ens18, eth0, or enp0s18 depending on
  # kernel/udev version. Using ensureProfiles with match-by-type guarantees
  # DHCP works regardless of the actual interface name.
  networking.networkmanager.ensureProfiles.profiles = {
    tappaas-ethernet = {
      connection = {
        id = "tappaas-ethernet";
        type = "ethernet";
        autoconnect = "true";
        autoconnect-priority = "100";
      };
      ipv4 = {
        method = "auto";
      };
      # IPv6 by SLAAC with the EUI-64 address (from the NIC's MAC, which Proxmox
      # fixes) and no temporary addresses: the address the firewall's dnsmasq
      # computes for this guest's DHCPv4 lease is then the one it has, so its
      # name gets an AAAA record (ADR-030 D6). Changes only on a site with IPv6.
      ipv6 = {
        method = "auto";
        addr-gen-mode = "eui64";
        ip6-privacy = "0";
      };
    };
  };

  # cloud-init writes /etc/systemd/network/10-cloud-init-eth0.network (DHCP=ipv4)
  # into every clone, but systemd-networkd is not installed on these images — the
  # file is inert and NetworkManager above is the real owner. Force the unit off
  # so the image never ships two half-owners of the same interface: when neither
  # side actually takes DHCP ownership the address simply expires with its lease
  # and the VM goes dark with nothing logged (#446). Baked in here so every clone
  # inherits it, rather than each consumer overlay having to remember.
  systemd.network.enable = lib.mkForce false;
  systemd.network.wait-online.enable = lib.mkForce false;

  # The time zone is NOT set here. It is the site's fact, not the baseline's:
  # hard-coding it here is what made a Danish site run on Amsterdam while its
  # own first node said Europe/Copenhagen (#472). It arrives through the
  # generated tappaas-site.nix imported above.

  # Users
  users.users.tappaas = {
        isNormalUser = true;
        extraGroups = [ "wheel" "networkmanager" ];
  };

  # Enable passwordless sudo for tappaas
  security.sudo.wheelNeedsPassword = false;

  # Essential Services
  # we allow root ssh access for the template. all derived NixOS installation will have this disabled
  # Reason: need access before tappaas-cicd is configured with public ssh keys
  # mkDefault (#324): every module importing this baseline turns both off with
  # its own plain setting, which wins; only the bare template keeps them on.
  services.openssh = {
        enable = true;
        settings = {
                PasswordAuthentication = lib.mkDefault true;
                PermitRootLogin = lib.mkDefault "yes";
                # Keyboard-interactive through PAM is a password login by
                # another name: off, as on the nodes and the mothership. The
                # template's own password login is PasswordAuthentication.
                KbdInteractiveAuthentication = lib.mkDefault false;
        };
  };
  programs.ssh.startAgent = true;

  nix.settings.trusted-users = [ "root" "@wheel" ]; # Allow remote updates
  nix.settings.experimental-features = [ "nix-command" "flakes" ]; # Enable flakes

  # Every store path this VM takes in must carry a signature by a key it trusts
  # (ADR-033 D8): cache.nixos.org's here, the mothership's site key from
  # tappaas-site.nix (the lists merge). The signed release covers the nixpkgs pin
  # (flake.lock narHash); these keys cover the binaries. Asserted, so no module
  # can switch the check off.
  nix.settings.require-sigs = true;
  nix.settings.trusted-public-keys = [ "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=" ];
  assertions = [
    { assertion = config.nix.settings.require-sigs == true
        && !(lib.hasInfix "require-sigs" config.nix.extraOptions);
      message = "TAPPaaS baseline: nix require-sigs must stay true."; }
    { assertion = builtins.elem "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
        config.nix.settings.trusted-public-keys;
      message = "TAPPaaS baseline: cache.nixos.org's key must stay trusted."; }
  ];
  nixpkgs.config.allowUnfree = true; # Allow unfree packages


  # start tty0 on serial console
  systemd.services."serial-getty@ttyS0" = {
    enable = true;
    wantedBy = [ "getty.target" ]; # to start at boot
    serviceConfig.Restart = "always"; # restart when session is closed
  };


  # QEMU Guest Agent
  services.qemuGuest.enable = true;

  # Auto-grow root partition
  boot.growPartition = lib.mkDefault true;

  # ── OOM resilience (issue #323) ────────────────────────────────────────
  # Without swap and oomd configuration, memory exhaustion causes host-wide
  # stalls. zram provides a compressed memory buffer (no disk I/O penalty),
  # and systemd-oomd kills runaway processes before the kernel OOM killer
  # intervenes unpredictably.

  # Compressed in-memory swap — gives oomd time to act before hard OOM
  zramSwap = {
    enable = true;
    memoryPercent = 25;
  };

  # systemd-oomd: pressure-based OOM handling
  systemd.oomd = {
    enable = true;
    enableRootSlice = true;
    enableUserSlices = true;
  };

  # Limit user.slice memory to create backpressure before system exhaustion
  systemd.slices."user-".sliceConfig = {
    ManagedOOMMemoryPressure = "kill";
    ManagedOOMMemoryPressureLimit = "80%";
    MemoryHigh = "90%";
    MemoryMax = "95%";
  };

  # ----------------------------------------
  # backup:filesystem trigger (ADR-012 §3.1 / #626)
  # ----------------------------------------
  # The TRIGGER for a file-level capture lives in the baseline; the runner and
  # its manifest are delivered per-module by backup:filesystem's
  # install-service.sh. They are separated because they have to be:
  # /etc/systemd/system on NixOS is a read-only symlink into the store, so a
  # service script cannot place a unit on a guest no matter how much it would
  # like to. The trigger must therefore be declarative.
  #
  # It belongs HERE, in the baseline every guest shares, and not in each
  # module's own .nix. Only tappaas-cicd ever hand-wrote one, so any other
  # module adopting backup:filesystem got a runner, a manifest, a PBS namespace
  # and a write-no-delete login — and nothing to fire them. The capability
  # looked wired and captured nothing (#626).
  #
  # ConditionPathExists is what makes it safe to give every guest: the unit is
  # inert on the overwhelming majority that never adopt the capability, and
  # arms itself the moment a runner lands. backup:filesystem's test-service.sh
  # checks both halves, so a guest that predates this baseline fails its drift
  # check instead of silently never capturing.
  systemd.services.tappaas-fs-backup = {
    description = "TAPPaaS file-level backup of this guest's declared paths";
    unitConfig.ConditionPathExists = "/home/tappaas/bin/tappaas-fs-backup.sh";
    serviceConfig = {
      Type = "oneshot";
      # Runs as ROOT (#626). A capture set routinely names paths its owner
      # cannot read — /etc/secrets on the mothership holds the root-only escrow
      # of every module's encryption key. Run unprivileged, the capture skipped
      # them and proxmox-backup-client still exited 0, so the run reported a
      # complete backup of a path it had not fully read.
      ExecStart = "/home/tappaas/bin/tappaas-fs-backup.sh";
      Environment = [
        ("PATH=/home/tappaas/bin:/run/wrappers/bin:/home/tappaas/.nix-profile/bin"
          + ":/etc/profiles/per-user/tappaas/bin:/nix/var/nix/profiles/default/bin"
          + ":/run/current-system/sw/bin")
      ];
      # It reads /etc/secrets (its own write-no-delete login + encryption key)
      # and the paths it captures; it writes nothing locally.
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
    };
  };

  systemd.timers.tappaas-fs-backup = {
    description = "Daily trigger for this guest's file-level backup";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # Ahead of the 21:00 VM job, so a night's capture and snapshot describe
      # the same state rather than straddling a change.
      # A fallback only: when this guest captures, its own generated
      # /etc/nixos/tappaas-backup.nix says so, from the schedule cascade (#691).
      OnCalendar = lib.mkDefault "20:30";
      RandomizedDelaySec = lib.mkDefault "5min";
      Persistent = true;          # catch up after downtime
    };
  };

  # System packages
  environment.systemPackages = with pkgs; [
        vim
        wget
        curl
        htop
        git
  ];

  # Enable automatic garbage collection
  # Cadence and retention are mkDefault (#324): a module with a small disk or a
  # fast-moving closure tunes them (openwebui: daily, 7d) and its value wins.
  nix.gc = {
        automatic = true;
        dates = lib.mkDefault "weekly";
        options = lib.mkDefault "--delete-older-than 30d";
  };

  # Container images: every update pulls the new image and nothing removed the
  # old one, so a container guest grew by an image per update (identity held
  # eleven Authentik versions, 12 GB). Daily, a guest running podman or docker drops
  # the images no container uses; the running one stays, and rollback is the
  # VM snapshot, not an old image. mkDefault: a module may tune it.
  virtualisation.podman.autoPrune = lib.mkIf config.virtualisation.podman.enable {
    enable = lib.mkDefault true;
    dates  = lib.mkDefault "daily";
    flags  = lib.mkDefault [ "--all" ];
  };
  virtualisation.docker.autoPrune = lib.mkIf config.virtualisation.docker.enable {
    enable = lib.mkDefault true;
    dates  = lib.mkDefault "daily";
    flags  = lib.mkDefault [ "--all" ];
  };

  # The journal: systemd's own cap is 10% of / (up to 4G), which on a guest
  # whose containers log to journald is a lot of disk for logs Loki already
  # holds. 1G keeps weeks of local history.
  services.journald.extraConfig = lib.mkDefault ''
    SystemMaxUse=1G
  '';

  # Firewall: explicit, as every TAPPaaS module declares it (canon C7, #390).
  # SSH is the one port every guest needs; the module importing this baseline
  # adds its own ports (the lists merge). mkDefault on enable: this file is a
  # baseline, so a config built on it can still decide otherwise.
  networking.firewall = {
    enable = lib.mkDefault true;
    allowedTCPPorts = [ 22 ];
  };

  # This option defines the first version of NixOS you have installed on this particular machine,
  # and is used to maintain compatibility with application data (e.g. databases) created on older NixOS versions.
  #
  # Most users should NEVER change this value after the initial install, for any reason,
  # even if you've upgraded your system to a new NixOS release.
  #
  # This value does NOT affect the Nixpkgs version your packages and OS are pulled from,
  # so changing it will NOT upgrade your system - see https://nixos.org/manual/nixos/stable/#sec-upgrading for how
  # to actually do that.
  #
  # This value being lower than the current NixOS release does NOT mean your system is
  # out of date, out of support, or vulnerable.
  #
  # Do NOT change this value unless you have manually inspected all the changes it would make to your configuration,
  # and migrated your data accordingly.
  #
  # For more information, see `man configuration.nix` or https://nixos.org/manual/nixos/stable/options#opt-system.stateVersion .
  #
  # mkDefault (#324): this is the template's own value. A VM's state was created
  # when it was, so a module importing this baseline keeps stating its own
  # (every existing module VM is 25.05) and that value wins. Never unify it.
  system.stateVersion = lib.mkDefault "25.11";

}
