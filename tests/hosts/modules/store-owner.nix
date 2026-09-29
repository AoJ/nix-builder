# Witness that the image's store is owned as a nix daemon leaves it: every path root:root. A
# path owned by anyone else is refused by whatever checks its owner (logrotate does).
{ record }:
{ pkgs, ... }:
{
  systemd.services.e2e-store-owner = {
    wantedBy = [ "multi-user.target" ];
    before = [ "e2e-marker.service" ];
    serviceConfig.Type = "oneshot";
    path = [ record pkgs.findutils pkgs.coreutils ];
    script = ''
      set -euo pipefail
      foreign="$(find /nix/store -mindepth 1 \( ! -user 0 -o ! -group 0 \) -print -quit)"
      if [ -z "$foreign" ]; then
        e2e-record "E2E-STORE-ROOT-OWNED"
      else
        e2e-record "E2E-STORE-FOREIGN-OWNER $(stat -c %u:%g "$foreign") $foreign"
      fi
    '';
  };
}
