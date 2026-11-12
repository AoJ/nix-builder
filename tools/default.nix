{ pkgs }:

# The one privileged place: it assembles the tool set that every block is handed, and it is
# the only spot that reaches outside the blocks/tools tree (lib/bash-tool.nix + the bash helper lib it
# prepends). Only tools go in here. A block placed here would let a block reach a block,
# and the rule that keeps the dependency graph acyclic falls.
let
  inherit (pkgs) lib;
  bashTool = args: (import ../lib/bash-tool.nix) ({ inherit pkgs; } // args);
  # A tool that runs inside a built system (the installer) is built from THAT system's pkgs:
  # the runner's would be the wrong architecture whenever the two differ.
  bashToolFor = target: args: (import ../lib/bash-tool.nix) ({ pkgs = target; } // args);
  ids = import ./ids.nix;
  constants = import ./constants.nix;
  inherit (constants) registrationPath storeFileName;
  spaceCheck = bashTool {
    name = "space-check";
    runtimeInputs = [ pkgs.coreutils ];
    text = builtins.readFile ./space-check.sh;
  };
  # zfs (userland here, the kernel module in the installer profile) rides only where the
  # target storage is zfs — an ext4 installer carries neither.
  actionWipe = { storage, pkgs }: bashToolFor pkgs {
    name = "action-wipe";
    runtimeInputs = (with pkgs; [ util-linux gptfdisk parted mdadm lvm2 coreutils systemd ])
      ++ lib.optional (storage == "zfs") pkgs.zfs;
    text = builtins.readFile ./action-wipe.sh;
  };
in
{
  inherit bashTool ids actionWipe spaceCheck;
  # The secret manifest's ONE shape: the nix side that writes it, and the bash side every
  # runner prepends to read it.
  secretManifest = import ./secret-manifest.nix { inherit pkgs; };
  secretResolve = ./secret-resolve.sh;
  fatImage = (import ./fat-image.nix { inherit pkgs bashTool; }).build;
  fatImageApp = (import ./fat-image.nix { inherit pkgs bashTool; }).app;
  gptDisk = import ./gpt-disk.nix { inherit pkgs bashTool ids; };
  store = import ./store.nix { inherit pkgs bashTool registrationPath; };
  formatVm = import ./format-vm.nix { inherit pkgs bashTool spaceCheck; };
  actionInstall = { storage, pkgs }: bashToolFor pkgs {
    name = "action-install";
    runtimeInputs = (with pkgs; [
      nix util-linux e2fsprogs dosfstools nixos-install-tools coreutils gawk gptfdisk zstd systemd
    ]) ++ [ (actionWipe { inherit storage pkgs; }) ]
      ++ lib.optional (storage == "zfs") pkgs.zfs;
    # Where the slot is laid out is the ONE published constant, baked in so the action, the
    # installer and a host's keylocation all name the same path — never a bash literal that
    # could drift from paths.installSlot.
    text = "install_slot=${lib.escapeShellArg constants.installSlot}\n"
      + "install_touched=${lib.escapeShellArg constants.installTouched}\n"
      + builtins.readFile ./action-install.sh;
  };
  # The read-only store mechanism (overlay + register-nix-paths) and the two runtime faces
  # built on it. A face is a nixos module, and the mechanism belongs to whoever declares the
  # read-only store — so it lives here once and every consumer imports it.
  roStore = import ./ro-store.nix { inherit registrationPath; };
  netbootFace = import ./netboot-face.nix { inherit storeFileName registrationPath; };
  isoFace = import ./iso-face.nix { inherit storeFileName registrationPath; };
  # Where a slot lives per format — the ONE source the image builds from and the installer
  # reads from. (The marker restates it on purpose, to gate drift; see marker.nix.)
  slotFace = import ./slot-face.nix;

  # The shared constants (see constants.nix): each a value a producer and a consumer must
  # agree on, kept in ONE place so the two cannot drift. diskLabels are the assembly disk's
  # partition labels; storeFileName / installSlot are re-exported for the blocks that stamp
  # or read them.
  inherit (constants) diskLabels storeFileName installSlot installTouched runtimeSegment
    runtimeDir;
}
