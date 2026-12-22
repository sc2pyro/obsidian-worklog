#!/usr/bin/env bash
# setup.sh - Configure obsidian-worklog skill for your environment
#
# Renders skills/worklog/SKILL.md (a template full of __PLACEHOLDER__ tokens)
# into the install directory with your actual values substituted in.
#
# The tracked template is never modified. That keeps the repo clean so you can
# develop against it and commit skill enhancements normally, while your local
# paths and identity live only in the rendered copy and in .setup.local
# (both gitignored / outside the repo).
#
#   ./setup.sh            interactive: prompt, save answers, render, install
#   ./setup.sh --render    re-render from saved answers in .setup.local
#
# Re-run --render after editing the template to see your changes take effect.

set -euo pipefail

# ---------------------------------------------------------------------------
# Require bash 4+ (this script uses ${var,,} and other bash 4 features).
# macOS still ships bash 3.2, so `/usr/bin/env bash` often resolves to it.
# ---------------------------------------------------------------------------
if [ -z "${BASH_VERSINFO[0]:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
  echo "ERROR: this script requires bash 4 or newer."
  echo "  Found: ${BASH_VERSION:-not running under bash}"
  echo ""
  echo "macOS ships bash 3.2 (2007) for licensing reasons. Install a current bash:"
  echo "  brew install bash"
  echo ""
  echo "Then re-run with the newer bash:"
  echo "  /opt/homebrew/bin/bash $0"
  echo ""
  echo "To make it your default shell instead, register it and switch:"
  echo "  echo /opt/homebrew/bin/bash | sudo tee -a /etc/shells"
  echo "  chsh -s /opt/homebrew/bin/bash"
  exit 1
fi

# ---------------------------------------------------------------------------
# Locate repo root (script's own directory)
# ---------------------------------------------------------------------------
REPO_ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SKILL_FILE="$REPO_ROOT/skills/worklog/SKILL.md"
TEMPLATES_DIR="$REPO_ROOT/templates"

# Saved answers, so --render never has to re-prompt. Gitignored.
CONFIG_FILE="$REPO_ROOT/.setup.local"

# Where the *rendered* skill lands. Claude Code auto-loads any directory under
# ~/.claude/skills/ containing a plugin manifest, so the install location and
# the render target are the same real directory. Nothing here is under git:
# it is a build artifact, regenerated wholesale by render_skill().
RENDER_DIR="$HOME/.claude/skills/obsidian-worklog"

# Subtrees copied from the repo into RENDER_DIR. Everything Claude needs to
# load and run the skill; docs/, examples/ and evals/ stay in the repo only.
RENDER_SUBTREES=(.claude-plugin skills)

# ---------------------------------------------------------------------------
# Parse arguments
# ---------------------------------------------------------------------------
MODE="interactive"
case "${1:-}" in
  "")         MODE="interactive" ;;
  --render)   MODE="render" ;;
  -h|--help)
    echo "Usage: $0 [--render]"
    echo ""
    echo "  (no args)   interactive setup: prompt, save answers, render, install"
    echo "  --render    re-render the installed skill from saved answers in"
    echo "              .setup.local (no prompts). Run after editing the template."
    exit 0
    ;;
  *)
    echo "ERROR: unknown argument: $1"
    echo "Run '$0 --help' for usage."
    exit 1
    ;;
esac

# ---------------------------------------------------------------------------
# Guard: the tracked SKILL.md must still be an unrendered template. setup.sh
# never writes to it, so if a placeholder is missing, restore it from git.
# ---------------------------------------------------------------------------
if [[ ! -f "$SKILL_FILE" ]]; then
  echo "ERROR: $SKILL_FILE not found."
  echo "Run this script from a complete checkout of the repo."
  exit 1
fi
if ! grep -q '__VAULT_PATH__' "$SKILL_FILE"; then
  echo "ERROR: $SKILL_FILE has no __VAULT_PATH__ placeholder, so it is not a"
  echo "template. An older setup.sh rendered it in place. Restore it with:"
  echo "  git -C \"$REPO_ROOT\" checkout -- skills/worklog/SKILL.md"
  echo "then re-run this script."
  exit 1
fi

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
prompt_with_default() {
  local prompt="$1"
  local default="$2"
  local result
  read -r -p "$prompt [$default]: " result
  echo "${result:-$default}"
}

# Escape characters that are special in sed replacement strings (| & \ /)
escape_for_sed() {
  printf '%s' "$1" | sed 's/[|&\\/]/\\&/g'
}

validate_email() {
  local email="$1"
  if [[ "$email" =~ ^[^@]+@[^@]+\.[^@]+$ ]]; then
    return 0
  fi
  return 1
}

# ---------------------------------------------------------------------------
# Vault detection
#
# An Obsidian vault is a directory containing a `.obsidian/` config directory.
# Users routinely point setup at the *parent* of their vault (the folder they
# keep vaults in), which scatters Templates/ and Worklogs/ outside the vault
# where Obsidian never sees them. Detect that before writing anything.
# ---------------------------------------------------------------------------
is_vault() {
  [[ -d "$1/.obsidian" ]]
}

# Print any vault directories nested one level under $1, one per line.
find_nested_vaults() {
  local parent="$1" child
  for child in "$parent"/*/; do
    [[ -d "$child" ]] || continue   # no-match glob leaves the pattern literal
    child="${child%/}"
    if is_vault "$child"; then
      printf '%s\n' "$child"
    fi
  done
}

# Walk up from $1 looking for an enclosing vault. Prints it, or nothing.
find_enclosing_vault() {
  local dir="$1"
  while [[ -n "$dir" && "$dir" != "/" ]]; do
    dir="$(dirname "$dir")"
    [[ "$dir" == "/" ]] && break
    if is_vault "$dir"; then
      printf '%s\n' "$dir"
      return
    fi
  done
}

# Expand a leading ~ and strip trailing slashes.
normalize_path() {
  local p="${1/#\~/$HOME}"
  while [[ "$p" == */ && "$p" != "/" ]]; do
    p="${p%/}"
  done
  printf '%s' "$p"
}

# Detect sed -i syntax: macOS requires '' argument, Linux does not
sed_inplace() {
  if sed --version 2>/dev/null | grep -q GNU; then
    sed -i "$@"
  else
    sed -i '' "$@"
  fi
}

# ---------------------------------------------------------------------------
# Saved answers
# ---------------------------------------------------------------------------
save_config() {
  cat > "$CONFIG_FILE" <<EOF
# obsidian-worklog local setup answers -- gitignored, never committed.
#
# Written by ./setup.sh. Sourced by \`./setup.sh --render\` to re-render the
# installed skill without re-answering the prompts.
#
# Safe to edit by hand; re-run \`./setup.sh --render\` afterwards to apply.

VAULT_PATH="$VAULT_PATH"
DISPLAY_NAME="$DISPLAY_NAME"
GIT_USER_NAME="$GIT_USER_NAME"
GIT_USER_EMAIL="$GIT_USER_EMAIL"
BACKUP_REPO_URL="$BACKUP_REPO_URL"
EOF
  echo "  Saved answers to $CONFIG_FILE"
}

# Source saved answers if present. Values become the defaults for the
# interactive prompts, or the whole input in --render mode.
load_config() {
  [[ -f "$CONFIG_FILE" ]] || return 1
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
  return 0
}

# ---------------------------------------------------------------------------
# Install directory: must be a real directory, not a symlink, since it's
# regenerated wholesale on every render.
# ---------------------------------------------------------------------------
prepare_install_dir() {
  if [[ -L "$RENDER_DIR" ]]; then
    local existing
    existing="$(cd -P "$RENDER_DIR" 2>/dev/null && pwd -P || true)"
    echo ""
    echo "NOTE: $RENDER_DIR is a symlink to:"
    echo "  ${existing:-<broken link>}"
    echo "The rendered skill needs a real directory there instead, so that your"
    echo "local paths never touch the tracked template."

    if [[ "$existing" == "$REPO_ROOT" ]]; then
      # Points at this repo -- safe to replace without asking, since removing
      # the link discards nothing.
      rm "$RENDER_DIR"
      echo "  Replaced the repo symlink with a real directory."
    else
      # Points somewhere unexpected; the user has to weigh in.
      if [[ "$MODE" == "render" ]]; then
        echo "ERROR: refusing to replace a symlink to an unrecognized target in"
        echo "--render mode. Run ./setup.sh interactively to migrate the install."
        exit 1
      fi
      read -r -p "Replace the symlink with a rendered directory? [y/N]: " replace_link
      if [[ "${replace_link,,}" != "y" ]]; then
        echo "Aborted. Remove $RENDER_DIR yourself, then re-run setup."
        exit 1
      fi
      rm "$RENDER_DIR"
      echo "  Removed symlink."
    fi
  elif [[ -e "$RENDER_DIR" && ! -d "$RENDER_DIR" ]]; then
    echo "ERROR: $RENDER_DIR exists and is not a directory."
    echo "Move or remove it, then re-run setup."
    exit 1
  fi
  mkdir -p "$RENDER_DIR"
}

# ---------------------------------------------------------------------------
# Render: copy the template tree into RENDER_DIR, then substitute.
#
# Wholesale replace of the rendered subtrees, so a token that stops being used
# or a file that gets deleted upstream never lingers in the install.
# ---------------------------------------------------------------------------
render_skill() {
  echo ""
  echo "Rendering skill into $RENDER_DIR ..."

  # Stage into a temp directory and swap it in only once every substitution has
  # succeeded, so a failure mid-render leaves the working install untouched.
  local stage
  stage="$(mktemp -d "${TMPDIR:-/tmp}/obsidian-worklog-render.XXXXXX")"
  # shellcheck disable=SC2064  # expand $stage now, not at trap time
  trap "rm -rf '$stage'" RETURN

  local subtree
  for subtree in "${RENDER_SUBTREES[@]}"; do
    if [[ ! -e "$REPO_ROOT/$subtree" ]]; then
      echo "ERROR: missing $subtree/ in $REPO_ROOT -- incomplete checkout?"
      exit 1
    fi
    cp -R "$REPO_ROOT/$subtree" "$stage/$subtree"
  done

  local target="$stage/skills/worklog/SKILL.md"

  # token -> replacement. Every __TOKEN__ the template defines must appear here;
  # the verification pass below keys off exactly this list.
  local -A subs=(
    [__VAULT_PATH__]="$VAULT_PATH"
    [__USER_NAME__]="$DISPLAY_NAME"
    [__GIT_USER_NAME__]="$GIT_USER_NAME"
    [__GIT_USER_EMAIL__]="$GIT_USER_EMAIL"
    [__SKILL_INSTALL_PATH__]="$RENDER_DIR"
    [__BACKUP_REPO_URL__]="$BACKUP_REPO_URL"
  )

  # Use | as delimiter to handle paths with slashes and spaces safely.
  local token
  for token in "${!subs[@]}"; do
    sed_inplace "s|${token}|$(escape_for_sed "${subs[$token]}")|g" "$target"
  done

  if [[ "$BACKUP_REPO_URL" == "NONE" ]]; then
    # Comment out git push in the /worklog sync block
    sed_inplace "s|^git push$|# git push  # configure a backup repo to enable|g" "$target"
    echo "  note: git push disabled in /worklog sync (no backup repo configured)."
  fi

  # Fail loudly rather than installing a half-rendered skill. Checks the known
  # tokens only -- SKILL.md legitimately uses __WORD__ as conversational bold.
  local leftover=()
  for token in "${!subs[@]}"; do
    if grep -q -- "$token" "$target"; then
      leftover+=("$token")
    fi
  done
  if [[ ${#leftover[@]} -gt 0 ]]; then
    echo "ERROR: these placeholders survived substitution:"
    printf '  %s\n' "${leftover[@]}"
    echo "Nothing was installed; $RENDER_DIR is unchanged."
    exit 1
  fi

  # Swap the staged tree in.
  for subtree in "${RENDER_SUBTREES[@]}"; do
    rm -rf "$RENDER_DIR/$subtree"
    mv "$stage/$subtree" "$RENDER_DIR/$subtree"
    echo "  rendered: $subtree/"
  done

  # Breadcrumb, so nobody edits the artifact expecting it to persist.
  cat > "$RENDER_DIR/GENERATED.md" <<EOF
# Generated -- do not edit

This directory is a build artifact, rendered from the template at:

    $REPO_ROOT

Every file here is overwritten by \`./setup.sh --render\`. Edit the template in
the repo instead, then re-render:

    cd "$REPO_ROOT" && ./setup.sh --render
EOF

  echo "  Installed: $RENDER_DIR/skills/worklog/SKILL.md"
}

# ---------------------------------------------------------------------------
# --render: re-render from saved answers and exit.
# ---------------------------------------------------------------------------
if [[ "$MODE" == "render" ]]; then
  if ! load_config; then
    echo "ERROR: no saved answers at $CONFIG_FILE."
    echo "Run ./setup.sh interactively once to create it."
    exit 1
  fi
  for var in VAULT_PATH DISPLAY_NAME GIT_USER_NAME GIT_USER_EMAIL BACKUP_REPO_URL; do
    if [[ -z "${!var:-}" ]]; then
      echo "ERROR: $var is missing or empty in $CONFIG_FILE."
      echo "Fix it by hand, or re-run ./setup.sh interactively."
      exit 1
    fi
  done
  prepare_install_dir
  render_skill
  echo ""
  echo "Done. Restart Claude Code to pick up the changes."
  exit 0
fi

echo ""
echo "=== obsidian-worklog setup ==="
echo "This renders SKILL.md into $RENDER_DIR"
echo "with your local paths and identity. The tracked template is left alone."
echo ""
if [[ -f "$CONFIG_FILE" ]]; then
  echo "Found saved answers in .setup.local -- shown as the defaults below."
  echo "(To re-render without prompts, use: ./setup.sh --render)"
  echo ""
fi

# ---------------------------------------------------------------------------
# Prompt: Vault path
# ---------------------------------------------------------------------------
# Prefer previously-saved answers as the prompt defaults. Captured under
# SAVED_* so the prompt loops below start from a clean slate.
SAVED_VAULT_PATH=""
SAVED_DISPLAY_NAME=""
SAVED_GIT_USER_NAME=""
SAVED_GIT_USER_EMAIL=""
SAVED_BACKUP_REPO_URL=""
if load_config; then
  SAVED_VAULT_PATH="${VAULT_PATH:-}"
  SAVED_DISPLAY_NAME="${DISPLAY_NAME:-}"
  SAVED_GIT_USER_NAME="${GIT_USER_NAME:-}"
  SAVED_GIT_USER_EMAIL="${GIT_USER_EMAIL:-}"
  SAVED_BACKUP_REPO_URL="${BACKUP_REPO_URL:-}"
fi

DEFAULT_VAULT="${SAVED_VAULT_PATH:-$HOME/Documents/Obsidian Vault}"

# Set when we need to create `.obsidian/` ourselves so Obsidian recognizes the
# directory as a vault. Nothing is written until the user confirms below.
CREATE_VAULT_MARKER=0
# Set when the user originally pointed at a parent directory, so we can offer to
# relocate anything a previous run misplaced there.
MISPLACED_PARENT=""

while true; do
  VAULT_PATH=$(normalize_path "$(prompt_with_default "Obsidian vault path" "$DEFAULT_VAULT")")

  if [[ -z "$VAULT_PATH" ]]; then
    echo "  A vault path is required."
    continue
  fi

  # --- Already a vault: nothing to resolve.
  if is_vault "$VAULT_PATH"; then
    echo "  Found Obsidian vault: $VAULT_PATH"
    break
  fi

  # --- Path does not exist yet: offer to create it as a new vault.
  if [[ ! -d "$VAULT_PATH" ]]; then
    echo ""
    echo "WARNING: Directory does not exist: $VAULT_PATH"
    read -r -p "Create it as a new Obsidian vault? [y/N]: " create_vault
    if [[ "${create_vault,,}" == "y" ]]; then
      CREATE_VAULT_MARKER=1
      break
    fi
    echo "  Enter a different path, or Ctrl-C to abort."
    continue
  fi

  # --- Exists but holds vault(s) one level down: the "pointed at the vaults
  #     folder" mistake. Offer the real vault instead.
  NESTED=()
  while IFS= read -r line; do
    NESTED+=("$line")
  done < <(find_nested_vaults "$VAULT_PATH")

  if [[ ${#NESTED[@]} -gt 0 ]]; then
    echo ""
    echo "WARNING: $VAULT_PATH is not itself an Obsidian vault (no .obsidian/),"
    echo "but it contains one. Putting the worklog here would leave it outside"
    echo "the vault, where Obsidian will not see it."
    echo ""
    echo "Vault(s) found inside:"
    for i in "${!NESTED[@]}"; do
      echo "  $((i + 1))) ${NESTED[$i]}"
    done
    echo "  0) use $VAULT_PATH anyway"
    echo ""
    pick=$(prompt_with_default "Which should be the vault root?" "1")

    if [[ "$pick" == "0" ]]; then
      echo "  Using $VAULT_PATH as given."
      break
    elif [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= ${#NESTED[@]} )); then
      MISPLACED_PARENT="$VAULT_PATH"
      VAULT_PATH="${NESTED[$((pick - 1))]}"
      echo "  Using vault: $VAULT_PATH"
      break
    else
      echo "  Not one of the listed choices. Starting over."
      continue
    fi
  fi

  # --- Exists inside a vault: workable, but usually a level too deep.
  ENCLOSING="$(find_enclosing_vault "$VAULT_PATH")"
  if [[ -n "$ENCLOSING" ]]; then
    echo ""
    echo "NOTE: $VAULT_PATH sits inside the vault $ENCLOSING."
    echo "That works, but every worklog path will be nested one level deeper."
    read -r -p "Use $ENCLOSING as the vault root instead? [Y/n]: " use_enclosing
    if [[ -z "$use_enclosing" || "${use_enclosing,,}" == "y" ]]; then
      VAULT_PATH="$ENCLOSING"
    fi
    break
  fi

  # --- Plain directory, unrelated to any vault: adopt it as one.
  echo ""
  echo "NOTE: $VAULT_PATH exists but is not an Obsidian vault (no .obsidian/)."
  read -r -p "Initialize it as a new vault? [Y/n]: " init_vault
  if [[ -z "$init_vault" || "${init_vault,,}" == "y" ]]; then
    CREATE_VAULT_MARKER=1
    break
  fi
  echo "  Enter a different path, or Ctrl-C to abort."
done

# ---------------------------------------------------------------------------
# Prompt: Display name (used in SKILL.md description and intro)
# ---------------------------------------------------------------------------
DEFAULT_DISPLAY_NAME="${SAVED_DISPLAY_NAME:-$(whoami)}"
DISPLAY_NAME=$(prompt_with_default "Your display name (used in skill description)" "$DEFAULT_DISPLAY_NAME")

# ---------------------------------------------------------------------------
# Prompt: Git identity
# ---------------------------------------------------------------------------
DEFAULT_GIT_NAME="${SAVED_GIT_USER_NAME:-$(whoami)}"
GIT_USER_NAME=$(prompt_with_default "Git user.name for vault commits" "$DEFAULT_GIT_NAME")

GIT_USER_EMAIL=""
while true; do
  GIT_USER_EMAIL=$(prompt_with_default "Git user.email for vault commits" "$SAVED_GIT_USER_EMAIL")
  if [[ -z "$GIT_USER_EMAIL" ]]; then
    echo "  Email is required. Enter your git email address."
  elif validate_email "$GIT_USER_EMAIL"; then
    break
  else
    echo "  Invalid email format. Please try again."
  fi
done

# ---------------------------------------------------------------------------
# Prompt: Backup repo URL
# ---------------------------------------------------------------------------
BACKUP_REPO_URL=$(prompt_with_default "Backup repo URL (enter NONE to skip)" "${SAVED_BACKUP_REPO_URL:-NONE}")

# ---------------------------------------------------------------------------
# Preview and confirm
# ---------------------------------------------------------------------------
echo ""
echo "=== Configuration preview ==="
echo "  Vault path:         $VAULT_PATH"
if [[ "$CREATE_VAULT_MARKER" -eq 1 ]]; then
  echo "                      (will be initialized as a new Obsidian vault)"
fi
echo "  Display name:       $DISPLAY_NAME"
echo "  Git user.name:      $GIT_USER_NAME"
echo "  Git user.email:     $GIT_USER_EMAIL"
echo "  Backup repo URL:    $BACKUP_REPO_URL"
echo "  Template (tracked): $SKILL_FILE"
echo "  Renders into:       $RENDER_DIR"
echo ""
read -r -p "Apply these settings? [y/N]: " confirm
if [[ "${confirm,,}" != "y" ]]; then
  echo "Aborted. No changes made."
  exit 0
fi

# ---------------------------------------------------------------------------
# Save answers, then render into the install directory.
# ---------------------------------------------------------------------------
echo ""
save_config
prepare_install_dir
render_skill

# ---------------------------------------------------------------------------
# Build out the vault: marker, directory structure, seed files
#
# This runs whether or not the vault already existed. Previously the structure
# was only created for a brand-new directory, so pointing setup at an existing
# vault left every directory the skill expects missing.
# ---------------------------------------------------------------------------
echo ""
echo "Preparing vault at $VAULT_PATH ..."

mkdir -p "$VAULT_PATH"

if [[ "$CREATE_VAULT_MARKER" -eq 1 ]]; then
  mkdir -p "$VAULT_PATH/.obsidian"
  echo "  Created .obsidian/ (Obsidian will now open this folder as a vault)."
fi

# Keep this list in sync with the Vault Layout section of SKILL.md.
VAULT_DIRS=(
  Worklogs
  People
  Programs
  Teams
  Preferences
  Sources
  DocTargets
  Meetings
  Archive
  Summaries
  Reports
  Templates
)
for d in "${VAULT_DIRS[@]}"; do
  if [[ -d "$VAULT_PATH/$d" ]]; then
    echo "  exists: $d/"
  else
    mkdir -p "$VAULT_PATH/$d"
    echo "  created: $d/"
  fi
done

# --- Weekly.md template. If a previous run dropped it outside the vault, move
#     that copy in rather than leaving a stray duplicate behind.
WEEKLY_TEMPLATE="$TEMPLATES_DIR/Weekly.md"
VAULT_WEEKLY="$VAULT_PATH/Templates/Weekly.md"
if [[ -n "$MISPLACED_PARENT" && -f "$MISPLACED_PARENT/Templates/Weekly.md" && ! -f "$VAULT_WEEKLY" ]]; then
  echo ""
  echo "Found a Weekly.md template outside the vault, left by an earlier run:"
  echo "  $MISPLACED_PARENT/Templates/Weekly.md"
  read -r -p "Move it into the vault? [Y/n]: " move_tmpl
  if [[ -z "$move_tmpl" || "${move_tmpl,,}" == "y" ]]; then
    mv "$MISPLACED_PARENT/Templates/Weekly.md" "$VAULT_WEEKLY"
    rmdir "$MISPLACED_PARENT/Templates" 2>/dev/null || true
    echo "  Moved to: $VAULT_WEEKLY"
  fi
fi
if [[ ! -f "$VAULT_WEEKLY" && -f "$WEEKLY_TEMPLATE" ]]; then
  cp "$WEEKLY_TEMPLATE" "$VAULT_WEEKLY"
  echo "  created: Templates/Weekly.md"
fi

# --- Persistent backlog.
BACKLOG_FILE="$VAULT_PATH/Worklogs/Backlog.md"
if [[ ! -f "$BACKLOG_FILE" ]]; then
  cat > "$BACKLOG_FILE" <<'EOF'
---
type: backlog
status: active
---

# Backlog

Items that aren't scoped to a single week. Move one into the current week file
when you start work on it.

**Unscheduled**

EOF
  echo "  created: Worklogs/Backlog.md"
fi

# --- .gitignore, so a vault sync never commits Obsidian's local state.
GITIGNORE_FILE="$VAULT_PATH/.gitignore"
if [[ ! -f "$GITIGNORE_FILE" ]]; then
  cat > "$GITIGNORE_FILE" <<'EOF'
.obsidian/plugins/*/data.json
.obsidian/workspace.json
.obsidian/workspace-mobile.json
.DS_Store
*.swp
.env
EOF
  echo "  created: .gitignore"
fi

# ---------------------------------------------------------------------------
# Git: /worklog sync needs the vault to be a repo with a remote
# ---------------------------------------------------------------------------
if [[ "$BACKUP_REPO_URL" != "NONE" ]]; then
  if git -C "$VAULT_PATH" rev-parse --git-dir >/dev/null 2>&1; then
    echo ""
    echo "Vault is already a git repository."
    if ! git -C "$VAULT_PATH" remote get-url origin >/dev/null 2>&1; then
      read -r -p "Add $BACKUP_REPO_URL as remote 'origin'? [Y/n]: " add_remote
      if [[ -z "$add_remote" || "${add_remote,,}" == "y" ]]; then
        git -C "$VAULT_PATH" remote add origin "$BACKUP_REPO_URL"
        echo "  Added remote origin -> $BACKUP_REPO_URL"
      fi
    fi
  else
    echo ""
    echo "The vault is not a git repository, so /worklog sync cannot back it up."
    read -r -p "Run git init and add $BACKUP_REPO_URL as 'origin'? [Y/n]: " do_git
    if [[ -z "$do_git" || "${do_git,,}" == "y" ]]; then
      git -C "$VAULT_PATH" init -q
      git -C "$VAULT_PATH" remote add origin "$BACKUP_REPO_URL"
      echo "  Initialized repo and set origin -> $BACKUP_REPO_URL"
      echo "  Note: first /worklog sync may need 'git push -u origin HEAD'."
    fi
  fi
fi

# ---------------------------------------------------------------------------
# Success
#
# No install step: render_skill() wrote straight into ~/.claude/skills/, which
# Claude Code loads on startup.
# ---------------------------------------------------------------------------
echo ""
echo "=== Setup complete! ==="
echo ""
echo "Next steps:"
echo "  1. Start a new Claude Code session (plugins load at startup)."
echo "     Confirm with: claude plugin list   # obsidian-worklog@skills-dir"
echo "  2. Open your Obsidian vault in the app and enable Templater plugin"
echo "     if you want to use the Weekly.md template for new week files."
echo "  3. In Claude Code, try: /worklog status"
echo "  4. Run /worklog sync after your first review to back up to your repo."
echo ""
echo "Developing the skill: edit the template in $REPO_ROOT,"
echo "then re-render and restart Claude Code:"
echo "  ./setup.sh --render"
echo ""
echo "Updating: git pull, then ./setup.sh --render"
echo ""
