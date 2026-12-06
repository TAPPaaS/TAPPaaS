# Install a two server TAPPaaS cluster in Hetzner

*Two servers in one site are installed and run. The tie-breaker and guests moving to the second
server when the first fails are still in testing.*

Two rented dedicated servers in one cluster, joined by Hetzner's **vSwitch**, the private network
between servers. The site's own networks cross the vSwitch, so a guest runs on either server
with the same address. The **firewall stays on the first server**: its public address is an
additional IP of that server. A small Hetzner cloud server gives the cluster its third vote.
What to order and where: [Appendix G](HETZNER.md).

What two servers give, and what not:

- Guests run on both servers, and move between them while running. When the second server
  fails, its guests start again on the first.
- When the **first** server fails, its guests start again on the second, but the firewall waits
  for the first server: until it is back, the site has no internet and no VPN. The second server
  keeps the site's data and the guests running.

## 1. Order

- Two **dedicated servers** in the same location; size by [Appendix B](HARDWARE.md). The first
  is the one with the firewall's additional IP.
- A **vSwitch** with both servers in it ([Appendix G §5](HETZNER.md#5-for-a-cluster-the-vswitch)).
- A small **cloud server** (Debian) as the cluster's tie-breaker, in a cloud network coupled to
  the vSwitch ([Appendix G §6](HETZNER.md#6-for-a-two-server-cluster-the-tie-breaker)).
- **Rescue mode** activated on the second server with your SSH key.

## 2. Install the first server

As in the [single node guide](SINGLE-NODE-HETZNER.md), with an additional IP for the firewall.
Size **medium** or **large**. Its networks are made ready for the vSwitch from the start.

## 3. Add the second server

From the same directory as the first install (its install key logs in to the first server):

```bash
./bootstrap-tappaas.sh --rescue <second server> --join <first server>
```

It installs Proxmox from the second server's rescue system, then:

1. puts both servers on the vSwitch (VLAN 4000, addresses 172.31.1.11 and 172.31.1.12) and
   carries the site's networks across it, at MTU 1346;
2. routes the second server through the firewall and closes its own address to all but ssh;
3. joins it to the cluster: the cluster talks over the vSwitch, and over the servers' own
   addresses when the vSwitch is down;
4. moves guests and their copies over the vSwitch.

Options: `--node-name` (default `tappaas2`), `--vswitch-vlan` and `--vswitch-net` when your
vSwitch differs, `--disk <d> --disk <d>` when the server has no SSD or NVMe pair (spinning disks
are not picked by themselves). A run that stops can be started again with the same options: it
goes on from the first step not yet done.

A site installed before its networks were ready for the vSwitch: the join names the guests
still at the old MTU. Stop and start each (`qm shutdown`, then `qm start`), or they lose large
packets to the second server.

## 4. Add the tie-breaker

Two servers need a third vote: without it, when one stops, the other stops too. Give the cloud
server to the join (`--qdevice <its address> --vswitch-route <the cloud subnet>`), or add it
afterwards on the management VM:

```bash
qdevice.sh add <the cloud server's address>
```

It must be reachable without the firewall, as the firewall itself may be the one down: that is
why it sits in a cloud network coupled to the vSwitch.

## 5. Day 1 and Day 2

As for a [local cluster](CLUSTER-LOCAL.md#4-day-1-in-the-console): a data pool on each server,
backup on the other server, then **Update** in the console, which gives the guests the second
server as their failover node (the firewall stays on the first). Take the backup keys off the
site.

The two servers' processors may differ. A guest with the `host` processor type then moves
between them only stopped; guests on the cluster's common level move running.
