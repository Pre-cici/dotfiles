#!/usr/bin/env bash

set -Eeuo pipefail

DOTFILES_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
STOW_PACKAGES=(zsh git nvim fastfetch tmux fzf)

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------

log() {
  printf '\n==> %s\n' "$*"
}

warn() {
  printf 'warning: %s\n' "$*" >&2
}

run_as_root() {
  if [[ $EUID -eq 0 ]]; then
    "$@"
  elif command -v sudo >/dev/null 2>&1; then
    sudo "$@"
  else
    printf 'error: sudo is required to install system packages\n' >&2
    exit 1
  fi
}

have_root_access() {
  [[ $EUID -eq 0 ]] || command -v sudo >/dev/null 2>&1
}

version_ge() {
  # version_ge <current> <minimum>
  [[ "$(printf '%s\n' "$2" "$1" | sort -V | head -n1)" == "$2" ]]
}

github_latest_tag() {
  # api.github.com is blocked or rate-limited on some networks, so resolve the
  # newest semver tag via git instead. The tag is returned verbatim (e.g. v0.74.5).
  git ls-remote --tags --refs "https://github.com/$1.git" \
    | awk -F/ '{print $3}' \
    | grep -E '^v?[0-9]+(\.[0-9]+)*$' \
    | sort -V \
    | tail -n1
}

# -----------------------------------------------------------------------------
# Shared
# -----------------------------------------------------------------------------

install_submodules() {
  log "Initializing Git submodules"
  git -C "$DOTFILES_DIR" submodule update --init --recursive
}

stow_packages() {
  log "Checking for stow conflicts"
  if ! stow --dir="$DOTFILES_DIR" --target="$HOME" --simulate "${STOW_PACKAGES[@]}"; then
    printf 'error: stow detected conflicts; resolve the files listed above and re-run\n' >&2
    exit 1
  fi

  log "Linking dotfiles into $HOME"
  stow --dir="$DOTFILES_DIR" --target="$HOME" --restow "${STOW_PACKAGES[@]}"
}

install_tpm() {
  local tpm_dir="$HOME/.local/share/tmux/plugins/tpm"
  if [[ -d "$tpm_dir/.git" ]]; then
    log "tmux plugin manager is already installed"
  else
    log "Installing tmux plugin manager"
    mkdir -p "$(dirname "$tpm_dir")"
    git clone https://github.com/tmux-plugins/tpm "$tpm_dir"
  fi
}

# -----------------------------------------------------------------------------
# macOS
# -----------------------------------------------------------------------------

install_macos_packages() {
  if ! command -v brew >/dev/null 2>&1; then
    log "Installing Homebrew"
    NONINTERACTIVE=1 /bin/bash -c \
      "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"

    if [[ -x /opt/homebrew/bin/brew ]]; then
      eval "$(/opt/homebrew/bin/brew shellenv)"
    elif [[ -x /usr/local/bin/brew ]]; then
      eval "$(/usr/local/bin/brew shellenv)"
    fi
  fi

  log "Installing macOS packages"
  brew install \
    stow git curl zsh neovim tmux fzf zoxide fastfetch \
    fd bat tree direnv yazi
}

# -----------------------------------------------------------------------------
# Linux
# -----------------------------------------------------------------------------

install_apt_packages() {
  local packages=(
    stow git curl zsh neovim tmux fzf zoxide fastfetch
    fd-find bat tree direnv yazi locales unzip
  )
  local available=()
  local package

  log "Refreshing APT package metadata"
  run_as_root apt-get update

  for package in "${packages[@]}"; do
    if apt-cache show "$package" >/dev/null 2>&1; then
      available+=("$package")
    else
      warn "$package is not available from the configured APT repositories; skipping"
    fi
  done

  log "Installing Debian/Ubuntu packages"
  run_as_root apt-get install -y "${available[@]}"

  # Debian-based distributions rename these commands to avoid name conflicts.
  mkdir -p "$HOME/.local/bin"
  if ! command -v fd >/dev/null 2>&1 && command -v fdfind >/dev/null 2>&1; then
    ln -sfn "$(command -v fdfind)" "$HOME/.local/bin/fd"
  fi
  if ! command -v bat >/dev/null 2>&1 && command -v batcat >/dev/null 2>&1; then
    ln -sfn "$(command -v batcat)" "$HOME/.local/bin/bat"
  fi

  if command -v locale-gen >/dev/null 2>&1 && ! locale -a 2>/dev/null | grep -qi '^en_US\.utf'; then
    log "Generating en_US.UTF-8 locale"
    run_as_root locale-gen en_US.UTF-8
  fi
}

install_dnf_packages() {
  local packages=(
    stow git curl zsh neovim tmux fzf zoxide fastfetch
    fd-find bat tree direnv yazi unzip
  )
  local available=()
  local package

  for package in "${packages[@]}"; do
    if dnf -q list --available "$package" >/dev/null 2>&1; then
      available+=("$package")
    else
      warn "$package is not available from the configured DNF repositories; skipping"
    fi
  done

  log "Installing Fedora packages"
  run_as_root dnf install -y "${available[@]}"
}

install_pacman_packages() {
  log "Installing Arch Linux packages"
  run_as_root pacman -Syu --needed --noconfirm \
    stow git curl zsh neovim tmux fzf zoxide fastfetch \
    fd bat tree direnv yazi unzip
}

install_linux_packages() {
  if command -v apt-get >/dev/null 2>&1; then
    install_apt_packages
  elif command -v dnf >/dev/null 2>&1; then
    install_dnf_packages
  elif command -v pacman >/dev/null 2>&1; then
    install_pacman_packages
  else
    printf 'error: supported Linux package manager not found (apt, dnf, or pacman)\n' >&2
    exit 1
  fi
}

# apt 仓库里的版本往往太旧，不足时从 GitHub releases 安装新版。
# 有 root/sudo 时装到系统目录，否则退回到 ~/.local（PATH 里优先于 /usr/bin）。

ensure_nvim_linux() {
  local minimum="0.11.0"
  local current=""
  command -v nvim >/dev/null 2>&1 && current="$(nvim --version | awk 'NR==1 {gsub(/^v/, "", $2); print $2}')"

  if version_ge "$current" "$minimum"; then
    log "neovim $current already meets the $minimum+ requirement"
    return
  fi

  log "Installing latest neovim from GitHub releases (found: ${current:-none})"
  local tmp
  tmp="$(mktemp -d)"
  curl -fsSL \
    "https://github.com/neovim/neovim/releases/latest/download/nvim-linux-x86_64.tar.gz" \
    -o "$tmp/nvim.tar.gz"

  if have_root_access; then
    run_as_root rm -rf /opt/nvim-linux-x86_64
    run_as_root tar -C /opt -xzf "$tmp/nvim.tar.gz"
    run_as_root ln -sfn /opt/nvim-linux-x86_64/bin/nvim /usr/local/bin/nvim
  else
    rm -rf "$HOME/.local/opt/nvim-linux-x86_64"
    mkdir -p "$HOME/.local/opt" "$HOME/.local/bin"
    tar -C "$HOME/.local/opt" -xzf "$tmp/nvim.tar.gz"
    ln -sfn "$HOME/.local/opt/nvim-linux-x86_64/bin/nvim" "$HOME/.local/bin/nvim"
  fi
  rm -rf "$tmp"
}

ensure_fzf_linux() {
  local minimum="0.48.0" # fzf --zsh requires >= 0.48.0
  local current=""
  command -v fzf >/dev/null 2>&1 && current="$(fzf --version | awk '{print $1}')"

  if version_ge "$current" "$minimum"; then
    log "fzf $current already meets the $minimum+ requirement"
    return
  fi

  local tag
  tag="$(github_latest_tag junegunn/fzf)"
  if [[ -z "$tag" ]]; then
    warn "could not determine the latest fzf release; keeping the existing version"
    return
  fi

  log "Installing fzf $tag from GitHub releases (found: ${current:-none})"
  local tmp
  tmp="$(mktemp -d)"
  curl -fsSL \
    "https://github.com/junegunn/fzf/releases/download/$tag/fzf-${tag#v}-linux_amd64.tar.gz" \
    | tar -C "$tmp" -xzf -

  if have_root_access; then
    run_as_root install -m 755 "$tmp/fzf" /usr/local/bin/fzf
  else
    mkdir -p "$HOME/.local/bin"
    install -m 755 "$tmp/fzf" "$HOME/.local/bin/fzf"
  fi
  rm -rf "$tmp"
}

ensure_fastfetch_linux() {
  command -v fastfetch >/dev/null 2>&1 && { log "fastfetch is already installed"; return; }

  log "Installing latest fastfetch from GitHub releases"
  local tmp
  tmp="$(mktemp -d)"
  curl -fsSL \
    "https://github.com/fastfetch-cli/fastfetch/releases/latest/download/fastfetch-linux-amd64.tar.gz" \
    -o "$tmp/fastfetch.tar.gz"
  tar -C "$tmp" -xzf "$tmp/fastfetch.tar.gz"

  if have_root_access; then
    run_as_root cp -R "$tmp/fastfetch-linux-amd64/usr/." /usr/local/
  else
    mkdir -p "$HOME/.local"
    cp -R "$tmp/fastfetch-linux-amd64/usr/." "$HOME/.local/"
  fi
  rm -rf "$tmp"
}

ensure_yazi_linux() {
  command -v yazi >/dev/null 2>&1 && { log "yazi is already installed"; return; }

  log "Installing latest yazi from GitHub releases"
  local tmp
  tmp="$(mktemp -d)"
  curl -fsSL \
    "https://github.com/sxyazi/yazi/releases/latest/download/yazi-x86_64-unknown-linux-gnu.zip" \
    -o "$tmp/yazi.zip"
  unzip -q -o "$tmp/yazi.zip" -d "$tmp"

  if have_root_access; then
    run_as_root install -m 755 \
      "$tmp/yazi-x86_64-unknown-linux-gnu/yazi" \
      "$tmp/yazi-x86_64-unknown-linux-gnu/ya" \
      /usr/local/bin
  else
    mkdir -p "$HOME/.local/bin"
    install -m 755 \
      "$tmp/yazi-x86_64-unknown-linux-gnu/yazi" \
      "$tmp/yazi-x86_64-unknown-linux-gnu/ya" \
      "$HOME/.local/bin"
  fi
  rm -rf "$tmp"
}

ensure_linux_tools() {
  ensure_nvim_linux
  ensure_fzf_linux
  ensure_fastfetch_linux
  ensure_yazi_linux
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------

main() {
  case "$(uname -s)" in
    Darwin)
      install_macos_packages
      ;;
    Linux)
      install_linux_packages
      ensure_linux_tools
      ;;
    *)
      printf 'error: unsupported operating system: %s\n' "$(uname -s)" >&2
      exit 1
      ;;
  esac

  command -v stow >/dev/null 2>&1 || {
    printf 'error: GNU Stow was not installed successfully\n' >&2
    exit 1
  }

  install_submodules
  stow_packages
  install_tpm

  log "Dotfiles setup complete"
}

main
