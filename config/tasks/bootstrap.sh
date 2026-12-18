#!/usr/bin/env bash

set -euf -o pipefail

log() {
  local level=$1 message=$2
  shift 2
  gum log --time timeonly --structured --level "$level" "$message" "$@"
}

info() {
  log info "$@"
}
warn() {
  log warn "$@"
}
err() {
  log error "$@"
}

iron_secrets() {
  local openrouter_key

  local ca_cnf=~/.config/iron-proxy/iron-ca.cnf
  local ca_key=~/.local/share/iron-proxy/iron-ca.key
  local ca_crt=~/.local/share/iron-proxy/iron-ca.crt

  if [[ ! -f "$ca_key" ]]; then
    mkdir -p ~/.local/share/iron-proxy
    umask 077
    openssl req -x509 -new -sha256 -days 730 \
      -newkey ec -pkeyopt ec_paramgen_curve:P-256 -pkeyopt ec_param_enc:named_curve -nodes \
      -config "$ca_cnf" \
      -keyout "$ca_key" -out "$ca_crt"
    chmod 400 "$ca_key" "$ca_crt"
    info "Created iron proxy CA" key "$ca_key" cert "$ca_crt" config "$ca_cnf"
  else
    warn "iron-proxy CA already exists, skipping" key "$ca_key"
  fi

  openrouter_key=$(
    gum input \
      --password \
      --header "OpenRouter Key - allows agents to make inference requests"
  ) || return 1

  mise set --global --env iron OPENROUTER_KEY="$openrouter_key"
}

# Agents reach GitHub through iron-proxy, which gets the token from this machine's
# gh login by way of the gh-ets-iron agent. No PAT is stored.
github_login() {
  # gh-ets-iron reads the stored login, so a token in the environment does not count.
  local gh=(env -u GH_TOKEN -u GITHUB_TOKEN gh)

  if "${gh[@]}" auth status --hostname github.com >/dev/null 2>&1; then
    info "GitHub CLI already logged in"
    return
  fi
  if [[ ! -t 0 ]]; then
    err "GitHub CLI is not logged in and there is no TTY. Run 'gh auth login --expiring', then 'mise run bootstrap'."
    return 1
  fi
  info "Log in to the GitHub CLI: agents use this login for gh and git"
  # --expiring asks for a short-lived token that gh refreshes itself.
  "${gh[@]}" auth login --hostname github.com --git-protocol https --web --expiring
}

gh_ets_iron() {
  local extensions label
  extensions=$(gh extension list)
  if [[ $extensions != *disintegrator/gh-ets-iron* ]]; then
    gh extension install disintegrator/gh-ets-iron
    info "Installed gh extension" name gh-ets-iron
  fi

  # mise loaded the agent before gh and the extension were there, and it may have
  # started without a login, so restart it now.
  label=dev.mise.gh-ets-iron
  if ! launchctl kickstart -k "gui/$(id -u)/$label" 2>/dev/null; then
    warn "Could not restart agent; is it loaded? Run 'mise bootstrap macos launchd-agents apply'" label "$label"
    return
  fi

  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    # status probes with the placeholder, so it must match --placeholder in config.toml.
    if gh ets-iron status --placeholder __secret_github_token >/dev/null 2>&1; then
      info "gh-ets-iron is serving GitHub tokens to iron-proxy"
      return
    fi
    sleep 1
  done
  warn "gh-ets-iron is not answering; see ~/Library/Logs/gh-ets-iron.log"
}

iron_secrets
github_login
gh_ets_iron

mkcert -install

cat <<'EOF' | gum format --type markdown
# Next steps

## Tailscale

1. Install Tailscale: https://tailscale.com/download
2. Log in
3. Re-render the iron-proxy config with this machine's Tailscale IP and restart it:

  ```sh
  mise dot apply
  launchctl kickstart -k gui/$(id -u)/dev.mise.iron-proxy
  ```

## Virtual machine

1. Install a virtual machine manager:
  - OrbStack: https://orbstack.dev/
  - VMPal: https://vmpal.com/
2. Set up an Ubuntu LTS VM
3. Run the following in that VM

  ```sh
  curl -fsSL https://mise.run | sh
  ~/.local/bin/mise bootstrap --adopt disintegrator/dotfiles-guest-ubuntu
  ```
EOF

