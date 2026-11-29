#!/bin/bash
# smartroom/build-packages: resolves the firmware repository and commit that
# smartroom-release is built from (a local checkout as a file:// URL, or a URL
# cloned to resolve the ref), hands them to every makepkg, and records the
# firmware commit in SOURCE. Offline: local git repositories, stub makepkg,
# repo-add, gpg and uname.
set -euo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
t=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$t"' EXIT
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
fail=0
ok() { echo "ok - $*"; }
bad() { echo "not ok - $*"; fail=1; }
gitc() { git -c user.name=test -c user.email=test@invalid "$@"; }

# build-packages in a tree of its own, with no pinned prebuilt files.
mkdir -p "$t/tree/smartroom/room"
cp "$here/../build-packages" "$t/tree/smartroom/build-packages"
printf '# nothing pinned\n' >"$t/tree/smartroom/room/prebuilt.sha256"

# The pkgs repository: the four package directories build-packages always builds.
git init -q -b smartroom/edge "$t/pkgs"
for pkg in smartroom-omarchy-helpers omarchy-mac-boot smartroom-boot-os smartroom-release; do
  mkdir -p "$t/pkgs/smartroom/pkgbuilds/$pkg"
  printf 'pkgname=%s\n' "$pkg" >"$t/pkgs/smartroom/pkgbuilds/$pkg/PKGBUILD"
done
gitc -C "$t/pkgs" add -A
GIT_COMMITTER_DATE='2026-11-10T12:00:00Z' gitc -C "$t/pkgs" commit -q -m pkgs
pkgs_commit=$(git -C "$t/pkgs" rev-parse HEAD)

# The firmware repository: omarchy-base, and a feature branch one commit ahead
# that the checkout is on. The base commit is late on 2026-11-20 at UTC-5, so
# its UTC date is the 21st.
git init -q -b omarchy-base "$t/fw"
mkdir "$t/fw/sub"
printf 'base\n' >"$t/fw/sub/file"
gitc -C "$t/fw" add -A
GIT_COMMITTER_DATE='2026-11-20T23:30:00-05:00' gitc -C "$t/fw" commit -q -m base
base_commit=$(git -C "$t/fw" rev-parse HEAD)
gitc -C "$t/fw" checkout -q -b feature
printf 'feature\n' >"$t/fw/sub/file"
GIT_COMMITTER_DATE='2026-11-25T08:00:00Z' gitc -C "$t/fw" commit -q -am feature
feature_commit=$(git -C "$t/fw" rev-parse HEAD)
git clone -q --bare "$t/fw" "$t/fw.git"

# Stubs: an aarch64 host, makepkg that logs what it was given, repo-add and gpg.
mkdir "$t/bin"
cat >"$t/bin/uname" <<'EOF'
#!/bin/bash
[[ ${1:-} == -m ]] && echo aarch64 || exec /usr/bin/uname "$@"
EOF
cat >"$t/bin/makepkg" <<'EOF'
#!/bin/bash
pkg=${PWD##*/}
printf '%s repo=%s commit=%s date=%s pkgs=%s pkgsdate=%s\n' "$pkg" "${SMARTROOM_FIRMWARE_REPO-unset}" \
  "${SMARTROOM_FIRMWARE_COMMIT-unset}" "${SMARTROOM_FIRMWARE_DATE-unset}" \
  "${SMARTROOM_MAC_PKGS_COMMIT-unset}" "${SMARTROOM_MAC_PKGS_DATE-unset}" >>"$MAKEPKG_LOG"
: >"$PKGDEST/$pkg-1-1-any.pkg.tar.zst"
EOF
cat >"$t/bin/repo-add" <<'EOF'
#!/bin/bash
[[ $1 == -q ]] && shift
: >"$1"
EOF
cat >"$t/bin/gpg" <<'EOF'
#!/bin/bash
echo 'public key'
EOF
chmod +x "$t/bin"/*

# run NAME=VALUE...: build-packages with only the given firmware settings.
run() {
  rm -rf "$t/out" "$t/makepkg.log"
  env -u SMARTROOM_FIRMWARE_REPO -u SMARTROOM_FIRMWARE_COMMIT -u SMARTROOM_FIRMWARE_DATE \
    -u SMARTROOM_EDGE_BOOT_PACKAGES -u SMARTROOM_ROOM_PACKAGES \
    PATH="$t/bin:$PATH" MAKEPKG_LOG="$t/makepkg.log" SMARTROOM_PKG_KEY=TESTKEY SMARTROOM_PKGS_REPO="$t/pkgs" \
    "$@" bash "$t/tree/smartroom/build-packages" "$t/out" >"$t/stdout" 2>&1
}
# expect NAME REPO COMMIT DATE: every makepkg got them and SOURCE names the commit.
expect() {
  local name=$1 repo=$2 commit=$3 date=$4 want
  want="repo=$repo commit=$commit date=$date pkgs=$pkgs_commit pkgsdate=20261110"
  if [[ -f $t/makepkg.log ]] && (( $(wc -l <"$t/makepkg.log") == 4 )) &&
    ! grep -vqF -- " $want" "$t/makepkg.log" && grep -q '^smartroom-release ' "$t/makepkg.log"; then
    ok "$name: makepkg gets the firmware repo, commit and date"
  else
    bad "$name: makepkg gets the firmware repo, commit and date"
    sed 's/^/# /' "$t/stdout" "$t/makepkg.log" 2>/dev/null || true
  fi
  if [[ $(cat "$t/out/SOURCE" 2>/dev/null) == "omarchy_mac_pkgs_commit=$pkgs_commit"$'\n'"smartroom_firmware_commit=$commit" ]]; then
    ok "$name: SOURCE records the pkgs and firmware commits"
  else
    bad "$name: SOURCE records the pkgs and firmware commits"
  fi
}

run SMARTROOM_FIRMWARE_REPO="$t/fw"
expect "local checkout, no commit" "file://$t/fw" "$feature_commit" 20261125

run SMARTROOM_FIRMWARE_REPO="$t/fw/sub"
expect "local checkout subdirectory" "file://$t/fw" "$feature_commit" 20261125

run SMARTROOM_FIRMWARE_REPO="$t/fw" SMARTROOM_FIRMWARE_COMMIT=omarchy-base
expect "local checkout, a ref" "file://$t/fw" "$base_commit" 20261121

run SMARTROOM_FIRMWARE_REPO="$t/fw.git" SMARTROOM_FIRMWARE_COMMIT="${base_commit:0:12}"
expect "local bare repository, a short SHA" "file://$t/fw.git" "$base_commit" 20261121

run SMARTROOM_FIRMWARE_REPO="file://$t/fw.git"
expect "URL, no commit (origin/omarchy-base)" "file://$t/fw.git" "$base_commit" 20261121

run SMARTROOM_FIRMWARE_REPO="file://$t/fw.git" SMARTROOM_FIRMWARE_COMMIT="$feature_commit"
expect "URL, a full SHA" "file://$t/fw.git" "$feature_commit" 20261125

for bad_case in "SMARTROOM_FIRMWARE_REPO=$t/fw SMARTROOM_FIRMWARE_COMMIT=no-such-ref" \
                "SMARTROOM_FIRMWARE_REPO=file://$t/fw.git SMARTROOM_FIRMWARE_COMMIT=no-such-ref" \
                "SMARTROOM_FIRMWARE_REPO=$t/pkgs/../no-such-dir.git"; do
  read -ra settings <<<"$bad_case"
  if ! run "${settings[@]}" && [[ ! -e $t/makepkg.log && ! -e $t/out/SOURCE ]]; then
    ok "an unresolvable firmware commit stops before any build (${bad_case##*/})"
  else
    bad "an unresolvable firmware commit stops before any build (${bad_case##*/})"
  fi
done

# Without a firmware setting it clones the GitHub repository (not run offline).
grep -qF 'SMARTROOM_FIRMWARE_REPO:-https://github.com/ludagoo/smartroomcontrollerfirmware.git' "$here/../build-packages" &&
  ok "the default firmware repository is the GitHub one" || bad "the default firmware repository is the GitHub one"
exit $fail
