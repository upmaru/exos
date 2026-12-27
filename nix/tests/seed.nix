{ pkgs, ... }:

# Provisions a VM's disposable signing key and seed outside the shared Nix store.
{
  services.exos.seedFile = "/var/lib/exos-seed/seed.json";

  systemd.services.exos-test-seed = {
    before = [ "exos.service" ];
    requiredBy = [ "exos.service" ];
    path = [ pkgs.openssl pkgs.jq ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      StateDirectory = "exos-seed";
      StateDirectoryMode = "0700";
      UMask = "0077";
    };
    script = ''
      set -euo pipefail
      cd /var/lib/exos-seed
      if [[ ! -e key.pem && ! -e seed.json ]]; then
        openssl genpkey -algorithm ML-DSA-65 -out key.pem
        public=$(openssl pkey -in key.pem -pubout -outform DER | tail -c 1952 | base64 -w0 | tr '+/' '-_' | tr -d '=')
        # X-Wing public key: raw ML-KEM-768, then raw X25519.
        for part in ML-KEM-768:1184 X25519:32; do
          openssl genpkey -algorithm "''${part%:*}" | openssl pkey -pubout -outform DER | tail -c "''${part#*:}"
        done > reader.pub
        reader=$(base64 -w0 reader.pub | tr '+/' '-_' | tr -d '=')
        jq -n --arg key "$public" --arg reader "$reader" '{
          version: 1, host_id: "exos-test", domain: "macus.internal",
          reader: {alg: "X-Wing", public_key: $reader},
          gateways: [{id: "macus", keys: [{key_id: "k1", public_key: $key}]}]
        }' > seed.json
      fi
      test -s key.pem
      test -s seed.json
    '';
  };
}
