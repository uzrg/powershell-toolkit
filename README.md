# PowerShell Toolkit

A growing collection of PowerShell scripts for homelab and Windows systems
administration â€” environment bootstrapping, ConfigMgr client management, and
other admin tooling, organized by purpose rather than dumped in one file.

Originally a single PowerShell profile script (`psprofile`); renamed and
restructured as the collection grew beyond just a profile.

## Contents

| Script | Path | Purpose |
|---|---|---|
| `profile.ps1` | [`environment-setup/`](environment-setup/) | Bootstraps a DevOps workstation: verifies Git/VS Code/Ruby, configures Git identity, clones working repos, prints Git/SSH cheat sheets. |
| `Install-SCCMClient.ps1` | [`configmgr/`](configmgr/) | Installs the ConfigMgr/MECM client against an AD-discovered site and Management Point â€” no hardcoded site/server, works against any site published to AD. |

(New scripts land in their own subfolder with a short purpose line added
here â€” see **Adding a script** below.)

## Repository layout

```
powershell-toolkit/
â”œâ”€â”€ README.md
â”œâ”€â”€ environment-setup/
â”‚   â””â”€â”€ profile.ps1
â”œâ”€â”€ configmgr/
â”‚   â””â”€â”€ Install-SCCMClient.ps1
â””â”€â”€ LICENSE
```

Each subfolder is a category, not a per-script dumping ground â€” as the
toolkit grows, related scripts (e.g. more ConfigMgr tooling, or a future
Active Directory folder) join the existing category folder rather than each
getting a new top-level directory.

## Getting started

```powershell
git clone https://github.com/uzrg/powershell-toolkit.git
```

Each script is self-contained and documented with standard PowerShell
comment-based help (`Get-Help .\configmgr\Install-SCCMClient.ps1 -Full`).
Read the script's own `.SYNOPSIS`/`.DESCRIPTION`/`.NOTES` block before running
it against anything.

### Using `profile.ps1` as an actual PowerShell profile

If you want its checks/setup to run automatically every time you open a
console, copy it to your `CurrentUserAllHosts` profile path (see
`$PROFILE | Select-Object *` for the exact path on your system) rather than
running it manually.

## Conventions

- Every script carries `.SYNOPSIS` / `.DESCRIPTION` / `.NOTES` comment-based
  help â€” no separate per-script docs.
- Comments explain *why*, not *when* â€” version history and change dates live
  in git log/commit messages, not inline in the script.
- No environment-specific values hardcoded where AD (or another discoverable
  source) can supply them â€” see `Install-SCCMClient.ps1`'s AD-based site/MP
  discovery for the pattern to follow.
- Placeholder values you must customize for your own environment (domain
  names, usernames, repo URLs) are called out explicitly at the top of the
  relevant script or section, not buried mid-file.

## Adding a script

1. Put it in an existing category folder, or create a new one if it doesn't
   fit any current category.
2. Add a row to the **Contents** table above.
3. Follow the conventions above (comment-based help, no hardcoded
   environment values, no inline version history).

## Support

Provided AS IS â€” homelab tooling, not production-hardened. Read a script
before running it against anything you care about.
