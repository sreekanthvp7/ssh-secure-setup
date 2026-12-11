# ssh-secure-setup

Set up SSH on an Ubuntu server that is reached through a **Cloudflare Tunnel**, and help people connect to it.

- `ssh-secure-setup.sh` runs on the server. It gives a user key login, blocks root over SSH, and allows passwords only from the office LAN. Anything arriving through the tunnel (or the internet) needs a key.
- `guide/index.html` is a one-page, step-by-step guide for the people who connect: Windows, macOS and Linux, from the first connection to a saved shortcut and passwordless login. It fills in each reader's server name and username. Open it in a browser; it needs no server.

## Fastest: one command on your computer

Sets up your computer and the server in one go: installs cloudflared, makes a key on your computer,
saves an `ssh <server>` shortcut, puts the key on the server, checks key login, then locks the server
down with `ssh-secure-setup.sh`. You type the server password twice (send key, sudo). If key login
fails it stops before changing the server.

```powershell
# Windows (PowerShell)
irm https://sshsetup.infowebs.in/connect.ps1 | iex
```

```bash
# macOS / Linux
curl -fsSL https://sshsetup.infowebs.in/connect.sh | bash
```

`-NoLockdown` / `--no-lockdown` sets up only your computer and key. Give a hostname (e.g.
`ssh.example.com`) to go through the Cloudflare tunnel, or the server's IP address (e.g. `10.10.10.23`)
to connect directly on the office LAN.

The files are served from GitHub Pages at https://sshsetup.infowebs.in. If that address is ever down,
the same files are at `https://raw.githubusercontent.com/sreekanthvp7/ssh-secure-setup/main/<file>`.

## Result on the server

| Login from | Before (Ubuntu default) | After |
|---|---|---|
| Internet or Cloudflare tunnel | Password or key | **Key only** |
| Office LAN | Password or key | Password or key |
| root, from anywhere | Often allowed | **Blocked** (use sudo) |

## Use

```bash
curl -fsSLO https://sshsetup.infowebs.in/ssh-secure-setup.sh   # or copy it from the guide
chmod +x ssh-secure-setup.sh

sudo ./ssh-secure-setup.sh --dry-run -u ubuntu --no-key   # preview, changes nothing
sudo ./ssh-secure-setup.sh -u ubuntu --key-only           # 1. make + install a key (.pem), rules unchanged
#    download the .pem to your PC and test a key login, then:
sudo ./ssh-secure-setup.sh -u ubuntu --no-key             # 2. lock SSH down
sudo ./ssh-secure-setup.sh -u ubuntu                      # or both at once (download the .pem from the LAN after)
sudo ./ssh-secure-setup.sh -u john -k "ssh-ed25519 AAAA... john@pc"   # use a key made on the user's PC
sudo ./ssh-secure-setup.sh -u john --create-user --sudo   # new user with sudo + key
./ssh-secure-setup.sh --help
```

Keep your current session open and test a new login before you close it.

## Safety checks

- Refuses to apply if the user has no SSH key (no lock-out).
- Tests the new rules on a copy of the full sshd config with `sshd -T -C` for internet, tunnel (127.0.0.1) and LAN addresses before writing anything; changes nothing if a result is wrong, and lists the files that conflict.
- Refuses a "LAN" range that is not a private network.
- `--fix-conflicts` removes `127.0.0.1` / `::1` / `localhost` from other files' `Match Address` rules. Tunnel traffic arrives from 127.0.0.1, so such a rule opens passwords to the internet. Originals are backed up in `/root/`.
- Backs up its previous policy file, runs `sshd -t`, then reloads sshd (open sessions stay connected).
- Safe to run again.

The policy goes in `/etc/ssh/sshd_config.d/00-access-policy.conf`. To undo: delete that file and `sudo systemctl reload ssh`.

Tested on Ubuntu 24.04 (OpenSSH 9.6).

## Guide

Edit `guide/template.html`, then run `guide/build.sh` to embed the current script into `guide/index.html`.

## License

MIT, see [LICENSE](LICENSE).
