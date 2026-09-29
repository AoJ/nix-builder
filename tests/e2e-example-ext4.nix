# Booting the EXAMPLE a user copies — not a parallel test host, the very examples/ext4 host,
# with only the witness modules threaded through its extraModules seam. It proves what the
# examples/ gate (eval-only) never could: the example's produced image BOOTS, its userspace
# comes up, and the embedded slot its config mounts is really there and mountable. The example
# is a thing to USE; this is where "it boots" stops being a claim it makes about itself.
{ pkgs }:

let
  boot = import ./lib-boot.nix { inherit pkgs; };
  record = import ./e2e-record.nix { inherit pkgs; };
  builder = { lib = import ../lib/api.nix; };
  diskoModule = (import ../disko-pin.nix) + "/module.nix";

  endpoints = import ../examples/ext4/host.nix {
    inherit pkgs builder diskoModule;
    extraModules = [
      (import ./hosts/modules/e2e-result.nix { inherit record; })
      (import ./hosts/modules/marker.nix { inherit record; })
      (import ./hosts/modules/verify-slot.nix { inherit record; })
      (import ./hosts/modules/store-owner.nix { inherit record; })
    ];
  };
in
{
  witnesses = [ ];
  check = boot {
    name = "e2e-example-ext4";
    image = endpoints.image-raw.file;
    expect = ''
      grep -q "E2E-BOOT-OK example-ext4" result
      grep -q "E2E-EXAMPLE-SLOT-MOUNTED" result
      grep -q "E2E-STORE-ROOT-OWNED" result
      grep -q "E2E-KEY-EMPTY" result
    '';
  };
}
