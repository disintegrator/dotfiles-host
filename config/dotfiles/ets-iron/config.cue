// Deployed by mise from ~/.config/mise/dotfiles/ets-iron/config.cue: edit it there, then run
// `mise dot apply`. The service picks up the change by itself.
//
//   ets-iron config schema                    every field and its rules
//   ets-iron config check --config <file>     is it valid, and who can use what?
//   ets-iron status                           is it working, and which machines match?

// launchd starts the service with a minimal PATH. The shims keep working when mise
// upgrades a CLI; the real paths have the version in them.
path: ["~/.local/share/mise/shims"]

providers: github: {
	// What the guest VMs export as GH_TOKEN / GITHUB_TOKEN.
	placeholder: "__secret_github_token"
	// Must match the rules of the grpc transform in dotfiles/iron-proxy/config.yaml.tera.
	hosts: ["api.github.com", "github.com", "uploads.github.com"]
	// gh sends "token" or "bearer", git sends "basic".
	schemes: ["bearer", "token", "basic"]
	source: {
		command: ["gh", "auth", "token", "--hostname", "github.com"]
		// Read gh's stored login, never a token from the environment.
		unset_env: ["GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN"]
	}
}

// Everything the login can do.
profiles: sandbox: github: {}

// VMs are recognised by their Tailscale tag, so a new one needs no change here. Machines
// without it get no token.
callers: sandbox_vms: {
	tailscale: tags: ["tag:infra-georges"]
	profile: "sandbox"
}
