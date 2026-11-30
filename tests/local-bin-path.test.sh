#!/usr/bin/env bash
# Behavioral contract for declarative $HOME/.local/bin PATH integration.
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$REPO_ROOT"

fail() {
  printf 'local-bin-path.test.sh: %s\n' "$*" >&2
  exit 1
}

assert_eq() {
  expected=$1
  actual=$2
  [ "$expected" = "$actual" ] || fail "expected '$expected', got '$actual'"
}

assert_path_order() {
  path_value=$1
  earlier=$2
  later=$3
  python3 - "$path_value" "$earlier" "$later" <<'PY' \
    || fail "expected '$earlier' before '$later' in PATH=$path_value"
import sys

entries = sys.argv[1].split(":")
earlier = sys.argv[2]
later = sys.argv[3]
assert earlier in entries, f"missing {earlier}"
assert later in entries, f"missing {later}"
assert entries.index(earlier) < entries.index(later), (
    f"{earlier} ({entries.index(earlier)}) not before {later} ({entries.index(later)})"
)
PY
}

session_path=$(nix eval --impure --json \
  'path:.#darwinConfigurations.macbook.config.home-manager.users.kevindam.home.sessionPath')
jq -e 'index("$HOME/.local/bin") != null' <<<"$session_path" >/dev/null \
  || fail "home.sessionPath omitted \$HOME/.local/bin: $session_path"

session_vars_pkg=$(nix build --impure --no-link --print-out-paths \
  'path:.#darwinConfigurations.macbook.config.home-manager.users.kevindam.home.sessionVariablesPackage')
session_vars_file="$session_vars_pkg/etc/profile.d/hm-session-vars.sh"
[ -f "$session_vars_file" ] || fail 'Home Manager did not build hm-session-vars.sh'
# shellcheck disable=SC2016
grep -Fq 'export PATH="$HOME/.local/bin${PATH:+:}$PATH"' "$session_vars_file" \
  || fail "hm-session-vars.sh did not prepend \$HOME/.local/bin to PATH"

generation=$(nix build --impure --no-link --print-out-paths \
  'path:.#darwinConfigurations.macbook.config.home-manager.users.kevindam.home.activationPackage')
for file in .zshenv .zprofile .zshrc; do
  [ -f "$generation/home-files/$file" ] || fail "Home Manager did not generate $file"
done
grep -Fq 'hm-session-vars.sh' "$generation/home-files/.zshenv" \
  || fail 'generated .zshenv omitted hm-session-vars.sh'
grep -Fq 'hm-session-vars.sh' "$generation/home-files/.zprofile" \
  || fail 'generated .zprofile omitted hm-session-vars.sh'

TMP=$(mktemp -d "${TMPDIR:-/tmp}/local-bin-path-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

fake_home="$TMP/home"
local_bin="$fake_home/.local/bin"
mkdir -p "$local_bin"
cat > "$local_bin/t3" <<'EOF'
#!/usr/bin/env bash
printf 'fake-t3\n'
EOF
chmod +x "$local_bin/t3"

ln -s "$generation/home-files/.zshenv" "$fake_home/.zshenv"
ln -s "$generation/home-files/.zprofile" "$fake_home/.zprofile"
ln -s "$generation/home-files/.zshrc" "$fake_home/.zshrc"

run_fresh_zsh() {
  flags=$1
  script=$2
  env -i HOME="$fake_home" USER=kevindam LOGNAME=kevindam TERM=xterm-256color \
    /bin/zsh "$flags" "$script"
}

for flags in -lic -ic -lc -c; do
  resolved=$(run_fresh_zsh "$flags" 'command -v t3') \
    || fail "zsh $flags failed to resolve t3"
  assert_eq "$local_bin/t3" "$resolved"
done

for flags in -lic -ic; do
  # shellcheck disable=SC2016
  interactive_path=$(run_fresh_zsh "$flags" 'printf "%s" "$PATH"')
  assert_path_order "$interactive_path" '/etc/profiles/per-user/kevindam/bin' '/run/current-system/sw/bin'
  assert_path_order "$interactive_path" '/run/current-system/sw/bin' '/usr/local/bin'
  if printf '%s\n' "$interactive_path" | tr ':' '\n' | grep -Fqx '/opt/homebrew/bin'; then
    assert_path_order "$interactive_path" '/usr/local/bin' '/opt/homebrew/bin'
    assert_path_order "$interactive_path" '/opt/homebrew/bin' "$local_bin"
  fi
  assert_path_order "$interactive_path" "$local_bin" '/usr/bin'

  nested_t3=$(run_fresh_zsh "$flags" '/bin/zsh -lc "command -v t3"') \
    || fail "nested zsh -lc inside zsh $flags failed to resolve t3"
  assert_eq "$local_bin/t3" "$nested_t3"
done

printf "ok - \$HOME/.local/bin is on PATH in login and interactive zsh shells without shadowing Nix or Homebrew\n"
