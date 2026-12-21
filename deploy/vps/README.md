# Staging VPS setup (M3-01)

How the staging server was provisioned and secured, so it can be repeated on a new server.
The script is [`setup-staging-vps.sh`](setup-staging-vps.sh). It runs as root on Ubuntu 24.04 or 26.04 LTS and is safe to re-run.

| What                | Result                                                                                  |
| ------------------- | --------------------------------------------------------------------------------------- |
| SSH                 | Key login only, as `deploy` only (plus `EXTRA_SSH_USERS`). No root login, no passwords. |
| `deploy` user       | Member of `sudo`. Its password is used only for `sudo`, never for SSH.                  |
| Firewall (`ufw`)    | Incoming traffic denied except the SSH port, 80 (HTTP), and 443 (HTTPS).                |
| `fail2ban`          | `sshd` jail: 5 failures within 10 minutes ban the IP address for 1 hour.                |
| Unattended upgrades | Security updates are installed automatically every day.                                 |
| Timezone / swap     | UTC, and a 2 GB `/swapfile` with `vm.swappiness=10`.                                    |

Never commit the server's IP address, SSH keys, or passwords. Below:

- `<server>` is the server's public IP address.
- `<port>` is the **public SSH port** your provider gave you. It is 22 on a normal VPS. On a NAT VPS it is a forwarded port such as `10064`, which the provider forwards to sshd's port inside the server (usually 22).
- Run the `ssh`/`scp` commands from **your PC**, not from inside the server: on a NAT VPS, connecting to the server's own public IP address from the server itself is usually refused.

## SSH port and firewall

The script finds the port(s) sshd listens on inside the server (`sshd -T`) and allows exactly those in `ufw`, so it works both when sshd listens on 22 behind a forwarded public port and when sshd itself listens on a custom port. If an earlier run opened 22 and sshd does not listen there, the rule is removed. To add a port by hand, pass `SSH_PORT=<port>`. `lockdown` refuses to run while `ufw` would block the SSH port.

To see the port inside the server: `sudo sshd -T | grep '^port'` (and `sudo ss -tlnp | grep ssh`).

## 1. Create an SSH key on your PC (once)

In PowerShell:

```powershell
ssh-keygen -t ed25519 -C "bookstore-staging"
```

Accept the default path (`C:\Users\<you>\.ssh\id_ed25519`) and set a passphrase. The private key never leaves your PC; only `id_ed25519.pub` goes to the server.

Optional, so that `ssh bookstore-staging` works: add this to `C:\Users\<you>\.ssh\config`:

```
Host bookstore-staging
    HostName <server>
    Port <port>
    User deploy
```

## 2. Phase 1: `setup`

From the repository root, in PowerShell. Log in with the account your provider gave you: `root`, or a sudo user such as `administrator` (then use `/home/administrator/` instead of `/root/` and run the script with `sudo`).

```powershell
scp -P <port> deploy/vps/setup-staging-vps.sh $HOME\.ssh\id_ed25519.pub root@<server>:/root/
ssh -p <port> -t root@<server> "bash /root/setup-staging-vps.sh setup /root/id_ed25519.pub"
```

Note the capital `-P` for `scp` and the lowercase `-p` for `ssh`. `-t` gives the script a terminal, so it can ask for the `deploy` sudo password. Pick a strong one and store it in your password manager.

The script checks the OS and size, installs updates, and sets up the user, firewall, fail2ban, automatic upgrades, timezone, and swap. Keep this session open.

## 3. Test the key login before locking down

In a **new** PowerShell window on your PC:

```powershell
ssh -p <port> deploy@<server>   # must log in with the key: only the key passphrase is asked
sudo -v                         # asks for the deploy sudo password
```

If this fails, do not continue. Fix it from the first session (for example, check `/home/deploy/.ssh/authorized_keys`, `sudo ufw status`, and the SSH port above).

Forgot the `deploy` sudo password? As root (the first session, or the provider's web console): `passwd deploy`.

## 4. Phase 2: `lockdown`

Back in the first session (as root, or with `sudo`):

```bash
bash /root/setup-staging-vps.sh lockdown
```

It writes `/etc/ssh/sshd_config.d/00-hardening.conf` (`PermitRootLogin no`, `PasswordAuthentication no`, `KbdInteractiveAuthentication no`, `AllowUsers deploy`). This file comes before cloud-init's `50-cloud-init.conf`, and sshd keeps the first value it reads. The script:

- refuses to run if `deploy` has no key or no sudo password, or if `ufw` would block the SSH port;
- lists the other users who will lose SSH access (for example the provider's `administrator` or `ubuntu` user). To keep one with key login, run `EXTRA_SSH_USERS="administrator" bash /root/setup-staging-vps.sh lockdown`; it then needs its own key in `~/.ssh/authorized_keys`;
- validates the config with `sshd -t` before reloading. Open sessions are not affected.

If SSH ever stops working, use your VPS provider's web console to log in and fix it. The console is not SSH, so `lockdown` does not apply to it.

## 5. Verify (acceptance criteria)

On the server, as `deploy`:

```bash
sudo bash /root/setup-staging-vps.sh check
```

| Check                                           | Expected                                                                                                  |
| ----------------------------------------------- | --------------------------------------------------------------------------------------------------------- |
| SSH settings in `check`                         | `permitrootlogin no`, `passwordauthentication no`, `kbdinteractiveauthentication no`, `allowusers deploy` |
| Firewall in `check` (`sudo ufw status verbose`) | `Status: active`, `deny (incoming)`, and ALLOW only for the SSH port, 80, and 443 (IPv4 and IPv6)         |
| fail2ban in `check`                             | The `sshd` jail is listed                                                                                 |
| Timezone and swap in `check`                    | `UTC`, and `/swapfile` 2G                                                                                 |

From your PC:

```powershell
ssh -p <port> root@<server>                                                            # Permission denied (publickey)
ssh -p <port> -o PubkeyAuthentication=no -o PreferredAuthentications=password deploy@<server> # Permission denied (publickey)
ssh -p <port> deploy@<server>                                                          # logs in
docker run --rm instrumentisto/nmap -Pn -p- --min-rate 2000 <server>                   # port scan
```

The port scan must show only the SSH port as `open`. Ports 80 and 443 are allowed but nothing listens on them until M4, so they show as `closed` (or are missing on a NAT VPS that does not forward them). Every other port is `filtered` and left out of the list. On a NAT VPS the scan shows what the provider forwards, so the `ufw` output above is the proof for the server's own firewall.

## Notes for the next issues

- **Docker bypasses `ufw` for published ports.** Docker writes its own iptables rules, so a port published with `ports:` in Compose is reachable from the internet even though `ufw` does not allow it. Staging Compose files must publish only 80 and 443 (the `proxy` service in M4), and nothing in M3. Bind anything else to `127.0.0.1` or don't publish it.
- **NAT VPS and HTTPS (M4):** web traffic needs public ports 80 and 443 forwarded to the server. If the provider only forwards a port range, M4 has to use those ports instead; check what the provider offers before M4.
- **GitHub Actions gets its own SSH key** (M3-04), added to `deploy`'s `authorized_keys`, and connects to `<server>` on `<port>`. It is not your personal key, so either one can be revoked on its own.
- `deploy` joins the `docker` group in M3-02, so deploys need no `sudo`.
