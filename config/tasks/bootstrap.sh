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
# gh login by way of the ets-iron agent. No PAT is stored.
github_login() {
  # ets-iron reads the stored login, so a token in the environment does not count.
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

# Decides a Tailscale tag of this machine's own and keeps it in config.local.toml, which
# is not synced. In order: the environment variable, the tag kept earlier, the answer to
# a question, and without a terminal the default. Leaves it in the variable REPLY.
tailscale_tag() {
  local env_name=$1 var_name=$2 default=$3 header=$4
  local local_config=~/.config/mise/config.local.toml kept tag

  kept=$(mise config get --file "$local_config" "vars.$var_name" 2>/dev/null) || kept=
  if [[ -n "${!env_name:-}" ]]; then
    tag=${!env_name}
  elif [[ -n "$kept" ]]; then
    tag=$kept
  elif [[ -t 0 ]]; then
    tag=$(gum input --header "$header" --value "$default") || return 1
  else
    tag=$default
  fi

  tag=tag:${tag#tag:}
  if [[ ! "$tag" =~ ^tag:[a-zA-Z][a-zA-Z0-9-]*$ ]]; then
    err "Not a Tailscale tag: use letters, digits and dashes" value "$tag" variable "$env_name"
    return 1
  fi
  if [[ "$tag" != "$kept" ]]; then
    touch "$local_config"
    mise config set --file "$local_config" "vars.$var_name" "$tag"
  fi
  info "Tailscale tag" "$var_name" "$tag"
  REPLY=$tag
}

# To change the tags later, run this again with the variables set.
tailscale_tags() {
  # Tags have no "_" or ".", which user names can have.
  local user=${USER//[^a-zA-Z0-9]/-}

  tailscale_tag TAILSCALE_GATEWAY_TAG tailscale_gateway_tag "tag:gateway-$user" \
    "Tailscale tag of this Mac"
  gateway_tag=$REPLY
  tailscale_tag TAILSCALE_VM_TAG tailscale_vm_tag "tag:infra-$user" \
    "Tailscale tag of the VMs that may use GitHub through this Mac"
  vm_tag=$REPLY

  # mise rendered this before the tag was known.
  mise dot apply --yes ~/.config/ets-iron/config.cue
}

restart_agent() {
  local label=$1
  if ! launchctl kickstart -k "gui/$(id -u)/$label" >/dev/null 2>&1; then
    err "Could not restart agent; is it loaded? Run 'mise bootstrap macos launchd-agents apply'" label "$label"
    return 1
  fi
}

ets_iron() {
  # mise loaded the agent before ets-iron and gh were installed, so restart it now.
  restart_agent dev.mise.ets-iron

  # On a new machine Tailscale comes later (see the next steps), and until then the
  # status fails because VMs cannot be recognised. Only the GitHub token matters here.
  local i out
  for i in 1 2 3 4 5 6 7 8 9 10; do
    out=$(ets-iron status --timeout 5s 2>&1) || true
    if [[ $out == *"ok    github"* ]]; then
      info "ets-iron is serving GitHub tokens to iron-proxy"
      return
    fi
    sleep 1
  done
  err "ets-iron is not working; run 'ets-iron status' and see ~/Library/Logs/ets-iron.log"
  return 1
}

# ets-iron replaced the gh-ets-iron gh extension. mise does not unload an agent that
# was removed from its config, so machines set up before the move need this. Runs
# after iron-proxy has restarted with the new socket, so nothing uses the old agent.
remove_gh_ets_iron() {
  local label=dev.mise.gh-ets-iron extensions
  local plist=~/Library/LaunchAgents/$label.plist

  if launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1; then
    launchctl bootout "gui/$(id -u)/$label"
    info "Unloaded old agent" label "$label"
  fi
  rm -f "$plist"

  extensions=$(gh extension list)
  if [[ $extensions == *disintegrator/gh-ets-iron* ]]; then
    gh extension remove ets-iron
    info "Removed gh extension" name gh-ets-iron
  fi
}

iron_secrets
github_login
tailscale_tags
ets_iron
# Pick up the rendered config, the CA and the OpenRouter key.
restart_agent dev.mise.iron-proxy
remove_gh_ets_iron

mkcert -install

sed -e "s/@GATEWAY_TAG@/$gateway_tag/" -e "s/@VM_TAG@/$vm_tag/" <<'EOF' | gum format --type markdown
# Next steps

## Tailscale

1. Install Tailscale: https://tailscale.com/download
2. Log in, and give this machine the tag `@GATEWAY_TAG@`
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
4. Join the VM to the tailnet with the tag `@VM_TAG@`. ets-iron gives GitHub
   access to machines with that tag only
5. Check on this Mac that the VM is listed:

  ```sh
  ets-iron status
  ```
EOF

