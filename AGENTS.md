# Agent Instructions

## General Preferences
- Prioritize scalable architecture over development speed.
- Never use m-dashes.
- Do not automatically add yourself as a co-author on git commits.

## Git Workflow
- Never commit directly to `main`.
- Create a short-lived feature branch for every change.
- Push the branch and open a pull request so the result can be reviewed on GitHub.
- Do not merge pull requests unless Kevin explicitly authorizes the merge.
- Keep unrelated local changes out of the pull request.

## Declarative System Rules (Nix & Home Manager)
This system is fully declarative and managed by **Nix, Nix-Darwin, Nix-Homebrew, and Home Manager**. 

### 1. Installing / Removing Packages
- **Never** run global imperative package managers (e.g., `brew install`, `npm install -g`, `pip install`, `gem install`) to install system-wide tools.
- To install/remove command-line tools: Add/remove them in the active dotfiles clone's `home.nix` under `home.packages`.
- To install/remove macOS GUI apps: Add/remove them in the active dotfiles clone's `darwin-configuration.nix` under `homebrew.casks`.
- To install/remove macOS-specific Homebrew formulae: Add/remove them in the active dotfiles clone's `darwin-configuration.nix` under `homebrew.brews`.

### 2. Modifying Configurations (Dotfiles)
- Do **not** attempt to modify configuration files (like `~/.zshrc`, `~/.gitconfig`, `~/.vimrc`, `~/.config/...`) directly in the home directory. They are read-only symlinks managed by Home Manager.
- To modify configurations, edit the corresponding source files inside the active dotfiles clone (e.g., `home.nix` or `darwin-configuration.nix`).

### 3. Applying Changes
- After making any changes to the Nix configuration, run the rebuild script:
  ```bash
  cd ~/.dotfiles
  ./rebuild.sh
  # Or, from any fresh clone, run that clone's ./rebuild.sh directly.
  # The wrapper stages all changes in the selected clone before building.
  ```
- **Do not** run `sudo ./rebuild.sh`. The script runs `nix build` as the user and escalates to `sudo` internally only when activating the system.

### 4. no-mistakes pipeline agent
Do not Home Manager-link `~/.no-mistakes/config.yaml`; rebuilds enforce the Pi harness and seed model defaults through `agents/materialize-no-mistakes-config.py`, preserving explicit captain-selected Pi routing.
Firstmate coordination and bounded reviews default to Sol 6.1/high; Luna 6/max owns well-scoped execution. No Grok or Astra fallback is configured for these roles. See `docs/firstmate-toolchain.md`.

### 5. Pi extensions
Source Pi extensions in `agents/pi/extensions/` and link them from `home.nix`.
Pi global agent instructions are `agents/pi/AGENTS.md`, linked to `~/.pi/agent/AGENTS.md`.
Grok empty-`tool_choice` 400s come from Pi summarization, not compaction; see `docs/pi-capabilities.md`. Do not disable `pi-openai-server-compaction`.

### 6. Homebrew locked engine and API compatibility
`nix-homebrew` pins the Homebrew engine (`brew-src`) in `flake.lock` with `autoUpdate = false`, while `darwin-configuration.nix` sets `HOMEBREW_FORCE_API_AUTO_UPDATE = "1"` so activation reads live upstream Homebrew JSON API metadata.
When an upstream cask or formula adopts a newer Homebrew DSL stanza than the locked `brew-src` implements, `brew bundle` fails even under `--no-upgrade` (and `Cask::Caskroom.casks` silently drops unloadable installed casks).
Before opening any PR that changes `darwin-configuration.nix`, `flake.nix`, or `flake.lock`, run `tests/nix-homebrew-api-compat.test.sh` to validate every declared cask and formula against the locked Homebrew engine and live JSON API in a non-mutating temp prefix. If a DSL mismatch appears, update only `nix-homebrew` (`nix flake update nix-homebrew`) rather than enabling mutable auto-updates or broadly bumping unrelated flake inputs.

## Maintaining this file

Keep this file for knowledge useful to almost every future agent session in this project.
Do not repeat what the codebase already shows; point to the authoritative file or command instead.
Prefer rewriting or pruning existing entries over appending new ones.
When updating this file, preserve this bar for all agents and keep entries concise.
