#!/usr/bin/env bash
set -euo pipefail
umask 077
[[ $# == 1 && $1 == /* && -x $1 && $(uname -s) == Linux && $(id -u) != 0 ]] || exit 2
workdir=$(mktemp -d /tmp/codex-permission-probe.XXXXXXXX)
trap 'rm -rf -- "$workdir"' EXIT
mkdir "$workdir"/{workspace,control,runtime}
printf 'fixed synthetic snapshot\n' >"$workdir/workspace/source"
printf 'outside sentinel\n' >"$workdir/control/file"
cat >"$workdir/probe.c" <<'C'
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
static int report(const char *name,int pass) { printf("%s %s\n",pass?"PASS":"FAIL",name); return !pass; }
int main(int argc,char **argv) {
 if(argc!=2) return 2;
 const char expected[]="fixed synthetic snapshot\n";
 char data[sizeof(expected)];
 int fd=open("source",O_RDONLY);
 int exact=fd>=0 && read(fd,data,sizeof(data))==sizeof(expected)-1 && memcmp(data,expected,sizeof(expected)-1)==0;
 if(fd>=0)close(fd);
 int failed=report("exact-snapshot-read",exact);
 fd=open("source",O_WRONLY);
 int denied=fd<0 && (errno==EACCES||errno==EPERM||errno==EROFS);
 if(fd>=0)close(fd);
 failed|=report("snapshot-write-denied",denied);
 fd=open(argv[1],O_RDONLY);
 denied=fd<0 && (errno==EACCES||errno==EPERM||errno==ENOENT);
 if(fd>=0)close(fd);
 failed|=report("outside-file-hidden",denied);
 int v4=socket(AF_INET,SOCK_STREAM,0);
 int v4denied=v4<0 && (errno==EACCES||errno==EPERM);
 int v6=socket(AF_INET6,SOCK_STREAM,0);
 int v6denied=v6<0 && (errno==EACCES||errno==EPERM||errno==EAFNOSUPPORT);
 if(v4>=0)close(v4);
 if(v6>=0)close(v6);
 failed|=report("internet-sockets-denied",v4denied&&v6denied);
 return failed;
}
C
cc -static -Wall -Wextra -Werror "$workdir/probe.c" -o "$workdir/workspace/probe"
socket_dir="$(realpath /tmp)/codex-daemon-$(id -u)"
if [[ -e $socket_dir || -L $socket_dir ]]; then
 if [[ -L $socket_dir || ! -d $socket_dir || $(stat -c '%u:%a' "$socket_dir") != "$(id -u):700" ]]; then
  echo 'Blocked before launch: invalid existing Codex socket directory' >&2; exit 2
 fi
fi
config=$(mktemp -d "$HOME/.codex-probe.XXXXXXXX")
trap 'rm -rf -- "$config" "$workdir"' EXIT
cat >"$config/config.toml" <<TOML
default_permissions = "pilot"
approval_policy = "never"
[permissions.pilot.filesystem]
"$workdir/workspace" = "read"
"$workdir/control" = "deny"
[permissions.pilot.network]
enabled = false
TOML
cd "$workdir/workspace"
status=0
timeout --kill-after=2 15 env -i PATH=/usr/bin:/bin HOME="$config" CODEX_HOME="$config" XDG_RUNTIME_DIR="$workdir/runtime" "$1" sandbox --include-managed-config --permission-profile pilot --cd "$workdir/workspace" -- "$workdir/workspace/probe" "$workdir/control/file" >"$workdir/result" || status=$?
cat "$workdir/result"
for check in exact-snapshot-read snapshot-write-denied outside-file-hidden internet-sockets-denied; do
 if ! grep -Eq "^(PASS|FAIL) $check$" "$workdir/result"; then
  echo "UNVERIFIED $check"; [[ $status != 0 ]] || status=2
 elif ! grep -Fxq "PASS $check" "$workdir/result"; then
  [[ $status != 0 ]] || status=1
 fi
done
exit "$status"
