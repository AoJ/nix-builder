#!/bin/sh
# runtime-segment.sh — what kexec.sh runs on the machine it kexecs FROM, which may be any Linux
# with a POSIX sh and coreutils: no cpio, no bash, nothing from this tree's store.
#
#   runtime-segment.sh stage-return DIR SYSTEM   copy SYSTEM's kernel, initrd and command line
#                                                into DIR/return, the initrd with SYSTEM's
#                                                initrd secrets appended as its boot loader does
#   runtime-segment.sh append DIR INITRD         append DIR as a newc segment at /runtime to
#                                                INITRD, 4-byte aligned
set -eu

die() {
  echo "runtime-segment: $*" >&2
  exit 1
}

pad() {
  n=$(((4 - $1 % 4) % 4))
  if [ "$n" -ne 0 ]; then
    head -c "$n" /dev/zero
  fi
}

ino=0
# One newc entry: header, NUL-terminated name padded to 4, data padded to 4.
entry() {
  name="$1"
  mode="$2"
  file="$3"
  size=0
  nlink=2
  if [ -n "$file" ]; then
    size=$(($(wc -c < "$file")))
    nlink=1
  fi
  ino=$((ino + 1))
  namesize=$((${#name} + 1))
  printf '070701%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X' \
    "$ino" "$mode" 0 0 "$nlink" 0 "$size" 0 0 0 0 "$namesize" 0
  printf '%s' "$name"
  head -c 1 /dev/zero
  pad $((110 + namesize))
  if [ -n "$file" ]; then
    cat "$file"
    pad "$size"
  fi
}

# 040700 and 0100600: the segment is root's alone in the initramfs as well.
pack() {
  dir="$1"
  entry runtime 16832 ""
  (cd "$dir" && find . -mindepth 1 | sort) > "$dir.list"
  while IFS= read -r rel; do
    rel="${rel#./}"
    if [ -d "$dir/$rel" ]; then
      entry "runtime/$rel" 16832 ""
    else
      entry "runtime/$rel" 33152 "$dir/$rel"
    fi
  done < "$dir.list"
  rm -f "$dir.list"
  ino=0
  namesize=11
  printf '070701%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X%08X' \
    0 0 0 0 1 0 0 0 0 0 0 "$namesize" 0
  printf 'TRAILER!!!'
  head -c 1 /dev/zero
  pad $((110 + namesize))
}

case "${1:-}" in
  stage-return)
    [ "$#" -eq 3 ] || die "usage: $0 stage-return DIR SYSTEM"
    sys="$(readlink -f "$3")"
    for f in kernel initrd init kernel-params; do
      [ -e "$sys/$f" ] || die "$sys has no $f: not a NixOS system to return to"
    done
    params="$(cat "$sys/kernel-params")"
    mkdir -p "$2/return"
    chmod 0700 "$2" "$2/return"
    cp "$sys/kernel" "$2/return/kernel"
    cp "$sys/initrd" "$2/return/initrd"
    chmod 0600 "$2/return/kernel" "$2/return/initrd"
    if [ -x "$sys/append-initrd-secrets" ]; then
      "$sys/append-initrd-secrets" "$2/return/initrd" || die "cannot append $sys's initrd secrets"
    fi
    printf 'init=%s/init %s\n' "$sys" "$params" > "$2/return/cmdline"
    ;;
  append)
    [ "$#" -eq 3 ] || die "usage: $0 append DIR INITRD"
    [ -d "$2" ] || die "$2 is not a directory"
    size=$(($(wc -c < "$3")))
    pad "$size" >> "$3"
    pack "$2" >> "$3"
    ;;
  *)
    die "usage: $0 stage-return DIR SYSTEM | append DIR INITRD"
    ;;
esac
