# Run on spike-nix-test: ncps with its upstream cut (the VM's egress to the internet blocked).
set -u
N=http://localhost:8501
narinfo() { curl -s -o /dev/null -w "%{http_code} %{time_total}s" $N/$1.narinfo; }
CACHED=$(nix eval --raw nixpkgs#hello.outPath | sed 's|/nix/store/||;s|-.*||')
FRESH=$(nix eval --raw nixpkgs#cowsay.outPath | sed 's|/nix/store/||;s|-.*||')
K=cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=
rm -rf /tmp/warm; nix copy --store /tmp/warm --from $N --option trusted-public-keys $K $(nix eval --raw nixpkgs#hello.outPath) 2>/dev/null; echo "warmed ncps with hello's closure: rc=$?"; chmod -R u+w /tmp/warm; rm -rf /tmp/warm
echo "before cut: hello $(narinfo $CACHED)"
sudo iptables -I OUTPUT 1 -o $(ip -4 route show default | awk '{print $5; exit}') ! -d 10.0.0.0/8 -j REJECT
sudo ip6tables -I OUTPUT 1 -d 2000::/3 -j REJECT
echo "upstream cut: curl cache.nixos.org -> $(curl -s -o /dev/null -w %{http_code} --max-time 5 https://cache.nixos.org/nix-cache-info)"
echo "W1 cached path (hello):     $(narinfo $CACHED)"
echo "W2 uncached path (cowsay):  $(narinfo $FRESH)"
echo "W3 nix-cache-info:          $(curl -s -o /dev/null -w '%{http_code} %{time_total}s' $N/nix-cache-info)"
# a client that uses ncps as its only substituter, fallback off (the mothership's setting)
sleep 1
echo "W4 nix client, cached closure: $(rm -rf /tmp/wc; nix copy --store /tmp/wc --from $N --option trusted-public-keys cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY= /nix/store/$(nix eval --raw nixpkgs#hello.outPath | sed 's|/nix/store/||') 2>&1 | tail -1; echo rc=$?)"
sudo iptables -D OUTPUT 1; sudo ip6tables -D OUTPUT 1
echo "restored: curl cache.nixos.org -> $(curl -s -o /dev/null -w %{http_code} --max-time 5 https://cache.nixos.org/nix-cache-info)"
echo "W5 uncached path after restore: $(narinfo $FRESH)"
chmod -R u+w /tmp/wc 2>/dev/null; rm -rf /tmp/wc
