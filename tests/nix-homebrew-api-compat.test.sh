#!/usr/bin/env bash
# Non-mutating contract verifying that the locked nix-homebrew Homebrew engine
# parses the generated Brewfile, supports required Cask DSL stanzas (including
# command_wrapper), and loads every declared Homebrew cask and formula against
# the Homebrew JSON API without touching /opt/homebrew or host caches.
#
# By default this refreshes the live upstream Homebrew JSON API inside a
# disposable temp cache (matching HOMEBREW_FORCE_API_AUTO_UPDATE=1 in
# darwin-configuration.nix) so any brew-src vs upstream API DSL drift fails
# before a PR is opened. Set HOMEBREW_TEST_API_CACHE to an existing read-only
# Homebrew api directory (containing internal/packages.*.jws.json) to test
# against a fixed API snapshot offline.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/nix-homebrew-api-compat-test.XXXXXX")
TMP=$(cd "$TMP" && pwd -P)
trap 'rm -rf "$TMP"' EXIT

fail() {
  printf 'nix-homebrew-api-compat.test.sh: %s\n' "$*" >&2
  exit 1
}

assert_eq() {
  expected=$1
  actual=$2
  [ "$expected" = "$actual" ] || fail "expected '$expected', got '$actual'"
}

command -v nix >/dev/null 2>&1 || fail 'nix is required for Homebrew compatibility validation'
command -v nix-store >/dev/null 2>&1 || fail 'nix-store is required for Homebrew compatibility validation'
command -v jq >/dev/null 2>&1 || fail 'jq is required for Homebrew compatibility validation'

# 1. Verify the declarative update boundary remains locked to nix-homebrew.
activation_cfg=$(cd "$SCRIPT_DIR" && nix eval --json --no-write-lock-file \
  '.#darwinConfigurations.macbook.config.homebrew.onActivation' \
  --apply 'x: { inherit (x) autoUpdate upgrade cleanup extraEnv; }')
printf '%s\n' "$activation_cfg" | jq -e '
  .autoUpdate == false
  and .upgrade == false
  and .cleanup == "none"
  and .extraEnv.HOMEBREW_FORCE_API_AUTO_UPDATE == "1"
' >/dev/null || fail 'homebrew.onActivation update boundary changed unexpectedly'

# 2. Evaluate the declared taps, casks, formulae, trust rules, and generated
# Brewfile from the flake.
declared_taps_json=$(cd "$SCRIPT_DIR" && nix eval --json --no-write-lock-file \
  '.#darwinConfigurations.macbook.config.homebrew.taps' \
  --apply 'map (t: if builtins.isAttrs t then t.name else t)')
declared_casks_json=$(cd "$SCRIPT_DIR" && nix eval --json --no-write-lock-file \
  '.#darwinConfigurations.macbook.config.homebrew.casks' \
  --apply 'map (c: if builtins.isAttrs c then c.name else c)')
declared_brews_json=$(cd "$SCRIPT_DIR" && nix eval --json --no-write-lock-file \
  '.#darwinConfigurations.macbook.config.homebrew.brews' \
  --apply 'map (b: if builtins.isAttrs b then b.name else b)')
declared_trust_json=$(cd "$SCRIPT_DIR" && nix eval --json --no-write-lock-file \
  '.#darwinConfigurations.macbook.config.nix-homebrew.trust')
brewfile_content=$(cd "$SCRIPT_DIR" && nix eval --raw --no-write-lock-file \
  '.#darwinConfigurations.macbook.config.homebrew.brewfile')

printf '%s\n' "$declared_taps_json" > "$TMP/declared-taps.json"
printf '%s\n' "$declared_casks_json" > "$TMP/declared-casks.json"
printf '%s\n' "$declared_brews_json" > "$TMP/declared-brews.json"
printf '%s\n' "$declared_trust_json" > "$TMP/declared-trust.json"
printf '%s\n' "$brewfile_content" > "$TMP/Brewfile"

tap_count=$(jq 'length' "$TMP/declared-taps.json")
cask_count=$(jq 'length' "$TMP/declared-casks.json")
brew_count=$(jq 'length' "$TMP/declared-brews.json")
[ "$cask_count" -gt 0 ] || fail 'no Homebrew casks evaluated from darwinConfigurations.macbook'
[ "$brew_count" -gt 0 ] || fail 'no Homebrew brews evaluated from darwinConfigurations.macbook'

# 3. Build the darwin system without creating a result symlink and locate the
# locked Homebrew source, wrapper, and taps environment referenced by setup-homebrew.
system=$(cd "$SCRIPT_DIR" && nix build .#darwinConfigurations.macbook.system \
  --no-link --print-out-paths)
[ -x "$system/activate" ] || fail 'built darwin system activation output is unavailable'

setup_text=$(cd "$SCRIPT_DIR" && nix eval --raw --no-write-lock-file \
  '.#darwinConfigurations.macbook.config.system.activationScripts.setup-homebrew.text')
setup_script=$(printf '%s\n' "$setup_text" | awk '/-setup-homebrew$/ { print $1; exit }')
[ -x "$setup_script" ] || fail 'built setup-homebrew script is unavailable'

brew_patched=$(nix-store -q --references "$setup_script" \
  | awk '/-brew-[0-9].*-patched$/ { print; exit }')
brew_wrapper=$(nix-store -q --references "$setup_script" \
  | awk '/-brew$/ { print; exit }')
taps_env=$(nix-store -q --references "$setup_script" \
  | awk '/-taps-env$/ { print; exit }')
[ -d "$brew_patched/Library/Homebrew" ] || fail 'built patched Homebrew source is unavailable'
[ -x "$brew_wrapper" ] || fail 'built nix-homebrew brew wrapper is unavailable'
[ -d "$taps_env" ] || fail 'built nix-homebrew taps environment is unavailable'

make_isolated_prefix() {
  local prefix=$1
  local taps_source=${2:-}
  mkdir -p \
    "$prefix/Library/.homebrew-is-managed-by-nix" \
    "$prefix/Caskroom" \
    "$prefix/Cellar" \
    "$prefix/bin"
  if [ -n "$taps_source" ]; then
    ln -s "$taps_source" "$prefix/Library/Taps"
  else
    mkdir -p "$prefix/Library/Taps"
  fi
  ln -s "$brew_patched/Library/Homebrew" "$prefix/Library/Homebrew"
  sed \
    -e "s|export HOMEBREW_PREFIX=\"/opt/homebrew\"|export HOMEBREW_PREFIX=\"$prefix\"|" \
    -e "s|export HOMEBREW_LIBRARY=\"/opt/homebrew/Library\"|export HOMEBREW_LIBRARY=\"$prefix/Library\"|" \
    -e "s|export HOMEBREW_BREW_FILE=\".*\"|export HOMEBREW_BREW_FILE=\"$prefix/bin/brew\"|" \
    "$brew_wrapper" > "$prefix/bin/brew"
  grep -Fq "export HOMEBREW_PREFIX=\"$prefix\"" "$prefix/bin/brew" \
    || fail 'failed to isolate HOMEBREW_PREFIX in temp brew wrapper'
  grep -Fq "export HOMEBREW_LIBRARY=\"$prefix/Library\"" "$prefix/bin/brew" \
    || fail 'failed to isolate HOMEBREW_LIBRARY in temp brew wrapper'
  grep -Fq "export HOMEBREW_BREW_FILE=\"$prefix/bin/brew\"" "$prefix/bin/brew" \
    || fail 'failed to isolate HOMEBREW_BREW_FILE in temp brew wrapper'
  ! grep -Fq '/opt/homebrew' "$prefix/bin/brew" \
    || fail 'isolated temp brew wrapper still references /opt/homebrew'
  chmod +x "$prefix/bin/brew"
}

current_user=$(id -un)

# 4. Offline deterministic regression check for command_wrapper Cask DSL support.
offline_prefix="$TMP/offline-prefix"
make_isolated_prefix "$offline_prefix"
cask_tap="$offline_prefix/Library/Taps/homebrew/homebrew-cask/Casks"
mkdir -p \
  "$cask_tap" \
  "$TMP/offline-home" \
  "$TMP/offline-config/homebrew" \
  "$TMP/offline-cache" \
  "$TMP/offline-logs" \
  "$TMP/offline-temp"
chmod 700 "$TMP/offline-config/homebrew"

cat > "$cask_tap/antigravity-cli.rb" <<'EOF'
cask "antigravity-cli" do
  version "1.5.20,6722198040346624"
  sha256 :no_check

  url "https://example.invalid/cli_mac_arm64.tar.gz"
  name "Google Antigravity CLI"
  desc "Terminal interface for Antigravity agents"
  homepage "https://antigravity.google/product/antigravity-cli"

  command_wrapper "agy",
                  executable: "#{staged_path}/antigravity",
                  env:        { "AGY_CLI_DISABLE_AUTO_UPDATE" => "true" }

  zap trash: "~/.gemini/antigravity-cli"
end
EOF

cat > "$cask_tap/t3-code.rb" <<'EOF'
cask "t3-code" do
  version "0.1.13"
  sha256 :no_check

  url "https://example.invalid/T3-Code-0.1.13-arm64.dmg"
  name "T3 Code"
  desc "Minimal GUI for AI code agents"
  homepage "https://t3.codes/"

  app "T3 Code (Beta).app"

  zap trash: "~/Library/Preferences/com.t3tools.t3code.plist"
end
EOF

cat > "$TMP/validate-offline.rb" <<'EOF'
raise "Cask::DSL missing command_wrapper" unless Cask::DSL.method_defined?(:command_wrapper)
raise "Cask::Artifact::CommandWrapper missing" unless defined?(Cask::Artifact::CommandWrapper)

agy = Cask::CaskLoader.load("antigravity-cli")
agy_keys = agy.artifacts.map { |a| a.class.dsl_key }
raise "antigravity-cli missing command_wrapper artifact: #{agy_keys.inspect}" unless agy_keys.include?(:command_wrapper)

t3 = Cask::CaskLoader.load("t3-code")
t3_keys = t3.artifacts.map { |a| a.class.dsl_key }
raise "t3-code missing app artifact: #{t3_keys.inspect}" unless t3_keys.include?(:app)

puts "loaded:#{agy.token}:#{agy_keys.join(",")}|#{t3.token}:#{t3_keys.join(",")}"
EOF

offline_env=(
  "PATH=$PATH"
  "HOME=$TMP/offline-home"
  "XDG_CONFIG_HOME=$TMP/offline-config"
  "HOMEBREW_USER_CONFIG_HOME=$TMP/offline-config/homebrew"
  "USER=$current_user"
  "LOGNAME=$current_user"
  "HOMEBREW_CACHE=$TMP/offline-cache"
  "HOMEBREW_LOGS=$TMP/offline-logs"
  "HOMEBREW_TEMP=$TMP/offline-temp"
  "HOMEBREW_NO_AUTO_UPDATE=1"
  "HOMEBREW_NO_API_AUTO_UPDATE=1"
  "HOMEBREW_NO_INSTALL_FROM_API=1"
  "HOMEBREW_NO_ENV_HINTS=1"
  "HOMEBREW_NO_ANALYTICS=1"
  "HOMEBREW_DEVELOPER=1"
)

offline_output=$(env -i "${offline_env[@]}" "$offline_prefix/bin/brew" ruby "$TMP/validate-offline.rb")
assert_eq "loaded:antigravity-cli:command_wrapper,zap|t3-code:app,zap" "$offline_output"

# 5. Live (or injected-snapshot) Homebrew JSON API and pinned-tap validation
# for every declared tap, cask, formula, and the generated Brewfile against
# the locked Homebrew engine.
api_prefix="$TMP/api-prefix"
make_isolated_prefix "$api_prefix" "$taps_env"
mkdir -p \
  "$TMP/api-home" \
  "$TMP/api-config/homebrew" \
  "$TMP/api-cache" \
  "$TMP/api-logs" \
  "$TMP/api-temp"
chmod 700 "$TMP/api-config/homebrew"

api_env=(
  "PATH=$PATH"
  "HOME=$TMP/api-home"
  "XDG_CONFIG_HOME=$TMP/api-config"
  "HOMEBREW_USER_CONFIG_HOME=$TMP/api-config/homebrew"
  "USER=$current_user"
  "LOGNAME=$current_user"
  "HOMEBREW_CACHE=$TMP/api-cache"
  "HOMEBREW_LOGS=$TMP/api-logs"
  "HOMEBREW_TEMP=$TMP/api-temp"
  "HOMEBREW_NO_AUTO_UPDATE=1"
  "HOMEBREW_NO_ENV_HINTS=1"
  "HOMEBREW_NO_ANALYTICS=1"
  "HOMEBREW_DEVELOPER=1"
)

if [ -n "${HOMEBREW_TEST_API_CACHE:-}" ]; then
  [ -d "$HOMEBREW_TEST_API_CACHE" ] \
    || fail "HOMEBREW_TEST_API_CACHE is not a directory: $HOMEBREW_TEST_API_CACHE"
  mkdir -p "$TMP/api-cache/api"
  cp -R "$HOMEBREW_TEST_API_CACHE/." "$TMP/api-cache/api/"
  api_env+=(
    "HOMEBREW_NO_API_AUTO_UPDATE=1"
    "HOMEBREW_API_AUTO_UPDATE_SECS=999999999"
  )
else
  api_env+=("HOMEBREW_FORCE_API_AUTO_UPDATE=1")
  for proxy_var in http_proxy https_proxy ftp_proxy all_proxy no_proxy \
                   HTTP_PROXY HTTPS_PROXY FTP_PROXY ALL_PROXY NO_PROXY; do
    if [ -n "${!proxy_var:-}" ]; then
      api_env+=("${proxy_var}=${!proxy_var}")
    fi
  done
fi

cat > "$TMP/validate-api.rb" <<'EOF'
require "json"
require "bundle"
require "bundle/dsl"
require "bundle/tap"
require "bundle/trust"
require "trust"

taps = JSON.parse(File.read(ARGV[0]))
casks = JSON.parse(File.read(ARGV[1]))
brews = JSON.parse(File.read(ARGV[2]))
trust_cfg = JSON.parse(File.read(ARGV[3]))
brewfile_path = Pathname(ARGV[4])
taps_env_realpath = Pathname(ARGV[5]).realpath.to_s

dsl = Homebrew::Bundle::Dsl.new(brewfile_path)
expected_entries = taps.size + casks.size + brews.size
if dsl.entries.size < expected_entries
  abort "Brewfile parsed #{dsl.entries.size} entries, expected at least #{expected_entries}"
end

installed_taps = Homebrew::Bundle::Tap.installed_taps.map(&:downcase)
bundle_trust_entries = Homebrew::Bundle::Trust.entries(dsl.entries)
nix_trusted_taps = Array(trust_cfg["taps"]).map(&:downcase)
nix_trusted_casks = Array(trust_cfg["casks"]).map(&:downcase)

failures = []

taps.each do |tap_name|
  unless installed_taps.include?(tap_name.downcase)
    failures << "tap #{tap_name}: missing from built nix-homebrew taps-env (#{installed_taps.inspect})"
  end
end

casks.each do |name|
  if name.count("/") == 2
    tap_name = name.split("/").first(2).join("/")
    normalized = name.downcase

    unless installed_taps.include?(tap_name.downcase)
      failures << "cask #{name}: containing tap #{tap_name} is missing from built nix-homebrew taps-env"
      next
    end

    unless nix_trusted_casks.include?(normalized) || nix_trusted_taps.include?(tap_name.downcase)
      failures << "cask #{name}: missing declarative trust in nix-homebrew.trust"
      next
    end

    unless bundle_trust_entries.include?([:cask, normalized]) || bundle_trust_entries.include?([:tap, tap_name.downcase])
      failures << "cask #{name}: missing declarative Brewfile trust entry"
      next
    end

    untrusted_rejected = false
    begin
      Cask::CaskLoader.load(name)
    rescue Homebrew::UntrustedTapError
      untrusted_rejected = true
    rescue => e
      failures << "cask #{name}: unexpected error before trust: #{e.class}: #{e.message}"
      next
    end

    unless untrusted_rejected
      failures << "cask #{name}: expected Homebrew::UntrustedTapError before granting trust"
      next
    end

    unless system(ENV.fetch("HOMEBREW_BREW_FILE"), "trust", "--cask", name, out: File::NULL)
      failures << "cask #{name}: brew trust --cask failed in isolated config home"
      next
    end

    begin
      cask = Cask::CaskLoader.load(name)
      if cask.loaded_from_api?
        failures << "cask #{name}: expected pinned third-party tap load, got JSON API"
        next
      end
      unless cask.tap&.name&.downcase == tap_name.downcase
        failures << "cask #{name}: loaded from unexpected tap #{cask.tap&.name.inspect}"
        next
      end
      source_realpath = cask.sourcefile_path.realpath.to_s
      unless source_realpath.start_with?("#{taps_env_realpath}/")
        failures << "cask #{name}: loaded from #{source_realpath}, outside built taps-env #{taps_env_realpath}"
        next
      end
      if cask.artifacts.empty?
        failures << "cask #{name}: loaded with no artifacts"
        next
      end
    rescue => e
      failures << "cask #{name}: #{e.class}: #{e.message}"
    end
    next
  end

  begin
    cask = Cask::CaskLoader.load(name)
    unless cask.loaded_from_api?
      failures << "cask #{name}: expected cask to load from the Homebrew JSON API"
      next
    end

    api_source = cask.api_source
    unless api_source.is_a?(Hash)
      failures << "cask #{name}: missing api_source metadata on API-loaded cask"
      next
    end

    raw_artifacts = api_source.fetch("raw_artifacts", nil)
    if !raw_artifacts.nil?
      unless raw_artifacts.is_a?(Array)
        failures << "cask #{name}: unexpected non-Array raw_artifacts in JSON API"
        next
      end

      raw_artifacts.each do |entry|
        unless entry.is_a?(Array) && !entry.empty?
          failures << "cask #{name}: malformed raw_artifacts entry #{entry.inspect}"
          next
        end

        stanza_sym = entry.first.to_s.delete_prefix(":").to_sym
        unless Cask::DSL::ARTIFACT_DSL_METHODS.include?(stanza_sym)
          failures << "cask #{name}: unsupported artifact stanza '#{stanza_sym}' in JSON API raw_artifacts"
        end
      end
    elsif (public_artifacts = api_source.fetch("artifacts", nil)).is_a?(Array)
      public_artifacts.each do |entry|
        next unless entry.is_a?(Hash)

        entry.each_key do |key|
          stanza_sym = key.to_s.delete_prefix(":").to_sym
          unless Cask::DSL::ARTIFACT_DSL_METHODS.include?(stanza_sym)
            failures << "cask #{name}: unsupported artifact stanza '#{stanza_sym}' in JSON API artifacts"
          end
        end
      end
    end
  rescue => e
    failures << "cask #{name}: #{e.class}: #{e.message}"
  end
end

brews.each do |name|
  begin
    Formulary.factory(name)
  rescue => e
    failures << "formula #{name}: #{e.class}: #{e.message}"
  end
end

unless failures.empty?
  warn "Locked nix-homebrew engine failed to load declared Homebrew packages:"
  failures.each { |msg| warn "  - #{msg}" }
  warn "If an upstream cask or formula adopted a newer Homebrew DSL stanza, run `nix flake update nix-homebrew`."
  exit 1
end

puts "validated:#{taps.size} taps,#{casks.size} casks,#{brews.size} brews,#{dsl.entries.size} brewfile entries"
EOF

env -i "${api_env[@]}" "$api_prefix/bin/brew" ruby "$TMP/validate-api.rb" \
  "$TMP/declared-taps.json" "$TMP/declared-casks.json" "$TMP/declared-brews.json" \
  "$TMP/declared-trust.json" "$TMP/Brewfile" "$taps_env"

printf 'ok - locked nix-homebrew validates Brewfile, command_wrapper DSL, %d declared taps, %d casks, and %d brews\n' \
  "$tap_count" "$cask_count" "$brew_count"
