# Staging VPS setup (M3-01)

How the staging server was provisioned and secured, so it can be repeated on a new server.
The script is [`setup-staging-vps.sh`](setup-staging-vps.sh). It runs as root on Ubuntu 24.04 or 26.04 LTS and is safe to re-run.

| What                | Result                                                                   |
| ------------------- | ------------------------------------------------------------------------ |
| SSH                 | Key login only, as `deploy` only. No root login, no passwords.           |
| `deploy` user       | Member of `sudo`. Its password is used only for `sudo`, never for SSH.   |
| Firewall (`ufw`)    | Incoming traffic denied except TCP 22 (SSH), 80 (HTTP), and 443 (HTTPS). |
| `fail2ban`          | `sshd` jail: 5 failures within 10 minutes ban the IP address for 1 hour. |
| Unattended upgrades | Security updates are installed automatically every day.                  |
| Timezone / swap     | UTC, and a 2 GB `/swapfile` with `vm.swappiness=10`.                     |

Never commit the server's IP address, SSH keys, or passwords. Below, `<server>` is the server's IP address.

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
    User deploy
```

## 2. Phase 1: `setup` (the last login as root with a password)

From the repository root, in PowerShell:

```powershell
scp deploy/vps/setup-staging-vps.sh $HOME\.ssh\id_ed25519.pub root@<server>:/root/
ssh -t root@<server> "bash /root/setup-staging-vps.sh setup /root/id_ed25519.pub"
```

`-t` gives the script a terminal, so it can ask for the `deploy` sudo password. Pick a strong one and store it in your password manager.

The script checks the OS and size, installs updates, and sets up the user, firewall, fail2ban, automatic upgrades, timezone, and swap. Your root session stays open.

## 3. Test the key login before locking down

Keep the root session open. In a **new** PowerShell window:

```powershell
ssh deploy@<server>      # must log in with the key: only the key passphrase is asked
sudo -v                  # asks for the deploy sudo password
```

If this fails, do not continue. Fix it from the root session (for example, check `/home/deploy/.ssh/authorized_keys`).

## 4. Phase 2: `lockdown`

Back in the root session (or as `deploy` with `sudo`):

```bash
bash /root/setup-staging-vps.sh lockdown
```

It writes `/etc/ssh/sshd_config.d/00-hardening.conf` (`PermitRootLogin no`, `PasswordAuthentication no`, `KbdInteractiveAuthentication no`, `AllowUsers deploy`). This file comes before cloud-init's `50-cloud-init.conf`, and sshd keeps the first value it reads. The script validates the config with `sshd -t` before reloading, and refuses to run if `deploy` has no key or no sudo password. Open sessions are not affected.

If SSH ever stops working, use your VPS provider's web console to log in and fix it.

## 5. Verify (acceptance criteria)

On the server, as `deploy`:

```bash
sudo bash /root/setup-staging-vps.sh check
```

| Check                                           | Expected                                                                                                  |
| ----------------------------------------------- | --------------------------------------------------------------------------------------------------------- |
| SSH settings in `check`                         | `permitrootlogin no`, `passwordauthentication no`, `kbdinteractiveauthentication no`, `allowusers deploy` |
| Firewall in `check` (`sudo ufw status verbose`) | `Status: active`, `deny (incoming)`, and ALLOW only for 22, 80, and 443 (IPv4 and IPv6)                   |
| fail2ban in `check`                             | The `sshd` jail is listed                                                                                 |
| Timezone and swap in `check`                    | `UTC`, and `/swapfile` 2G                                                                                 |

From your PC:

```powershell
ssh root@<server>                                                                  # Permission denied (publickey)
ssh -o PubkeyAuthentication=no -o PreferredAuthentications=password deploy@<server> # Permission denied (publickey)
ssh deploy@<server>                                                                # logs in
docker run --rm instrumentisto/nmap -Pn -p- --min-rate 2000 <server>               # port scan
```

The port scan must show only 22 as `open`. Ports 80 and 443 are allowed but nothing listens on them until M4, so they show as `closed`. Every other port is `filtered` (hidden by the firewall) and is left out of the list.

## Notes for the next issues

- **Docker bypasses `ufw` for published ports.** Docker writes its own iptables rules, so a port published with `ports:` in Compose is reachable from the internet even though `ufw` does not allow it. Staging Compose files must publish only 80 and 443 (the `proxy` service in M4), and nothing in M3. Bind anything else to `127.0.0.1` or don't publish it.
- **GitHub Actions gets its own SSH key** (M3-04), added to `deploy`'s `authorized_keys`. It is not your personal key, so either one can be revoked on its own.
- `deploy` joins the `docker` group in M3-02, so deploys need no `sudo`.
