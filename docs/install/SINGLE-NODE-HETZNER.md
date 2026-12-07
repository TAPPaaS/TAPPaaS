# Install a single node TAPPaaS system in Hetzner

*In development, not ready: this is how it will work. Until then, use a
[single node at home](SINGLE-NODE-LOCAL.md).*

One rented Hetzner dedicated server, installed from your Mac or Linux PC through Hetzner's rescue
system. No USB stick and no local network are involved. The server keeps its own address; the
firewall gets a second public address of its own, which is where you and the internet reach the
site. What to order and where in Hetzner's Robot: [Appendix G](HETZNER.md).

## What you need

- A **Hetzner dedicated server** (Robot or Server Auction): 32 GB of memory, NVMe disks of 0.5 TB
  or more (two equal disks become a mirror). Hetzner's cloud servers cannot run TAPPaaS.
- An **additional IPv4 address** for the server, with a **virtual MAC** generated for it in
  Robot.
- **Rescue mode activated** on the server with your SSH key, and the server reset into it.
- A Mac or Linux PC with `curl` and `wg` (on a Mac: `brew install wireguard-tools`; on Debian or
  Ubuntu: `sudo apt install curl wireguard-tools`), the SSH key you gave the rescue system, and
  the [WireGuard app](https://www.wireguard.com/install/).

## 1. Run the install

In an empty directory:

```bash
curl -fsSL "https://codeberg.org/TAPPaaS/TAPPaaS/raw/branch/stable/src/foundation/cluster/bootstrap-tappaas.sh" -o bootstrap-tappaas.sh && chmod +x bootstrap-tappaas.sh
```

```bash
./bootstrap-tappaas.sh
```

Choose **6**, *install TAPPaaS on a rented server (Hetzner)*, and answer:

- your **admin email** and a **root password**;
- the server's **address**, the **additional address** and its **virtual MAC**;
- the **branch**: keep **stable**, the released version (another branch or repository: see
  the install overview);
- the **site's name**, the **organisation** that controls it (keep the site's name) and its
  **domain** (blank gives `<site>.home.arpa`, which needs nothing public; a domain of your own
  can be made public later);
- its **size**: **small** for a test system, **medium** for a site people
  use (a server with 64 GB of memory carries it).

If the script says it cannot reach the rescue system, wait: it gives a server that is still
booting rescue a few minutes before it stops.

The script then works on its own, in 30 to 45 minutes:

1. It makes your computer's WireGuard key (the private half stays on your computer).
2. On the rescue system it builds the Proxmox installer and runs it on the server's disks, with
   the server's own address, then reboots the server into Proxmox.
3. It runs the TAPPaaS install, with the firewall on its own address and MAC. The server's own
   address then takes ssh with a key only (yours, and the script's).
4. It enrols your WireGuard key in the site's admin VPN and writes your WireGuard file,
   `<site>.conf`, next to the script.

It ends with the console's address and how to show its access token.

**If it stops** part way, it says why. Once the cause is fixed, run `./bootstrap-tappaas.sh`
again with the same answers: it sees that Proxmox is installed and goes on from where it stopped.

## 2. Connect

Import `<site>.conf` into the WireGuard app and turn the tunnel on. The console, the firewall and
the server's management are reached through it; the server's own address answers ssh only.

The site's management network is 10.0.0.0/24. If the network your computer is on uses 10.0.0.x
too (many home routers do), the tunnel cannot win over it: reach the console through the server
instead, with the key the script made, and open `http://localhost:9097/setup/day1`:

```bash
ssh -N -L 9097:<console address>:9097 -i tappaas-hetzner.key root@<server address>
```

## 3. Day 1 in the console

Open the console's address and enter the access token. Then, as at home:

1. **Finish the first node's setup:** **This machine alone**; **Boot pool only** (or a pool on
   the second disk if the boot disks are not mirrored).
2. **Add more nodes:** **No more machines**.
3. **The admin VPN** is already done: your computer was enrolled by the install.
4. **Rest of foundation**, then **Status and health checks**.
5. **Make it public**, if you gave a domain of your own. First, at your DNS provider, point
   the domain's names at the firewall's public address (the second address, which the install
   summary names): one record, `*.<domain>` of type A. At Cloudflare, set it to **DNS only**
   (grey cloud). Then, in the console, save the provider's API key: for Cloudflare, provider
   `cloudflare`, key name `dns_cf_token`, and as its value a custom token from
   <https://dash.cloudflare.com/profile/api-tokens> with **Zone → Zone → Read** and
   **Zone → DNS → Edit** for that one zone. Then **Go public with the wildcard**: the site gets
   one Let's Encrypt certificate for every name of the domain, in a few minutes.

While the tunnel is on, your computer looks the site's names up inside the site. To see what
the internet sees (an application's public page, its certificate), turn the tunnel off.

Backup needs a place off the server: a backup buddy, or a second server later. Growing into a
cluster: [Two server TAPPaaS cluster in Hetzner](CLUSTER-HETZNER.md).
