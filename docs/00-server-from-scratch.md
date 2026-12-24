# Server from scratch: hardened SSH over Tailscale

This guide takes you from a freshly created VPS to a patched server that accepts SSH **only from your tailnet**, with key-only logins and no root access. Do it before the Kubernetes guide ([01-kubernetes.md](01-kubernetes.md)); step 1 there then shrinks to its kernel and cluster firewall rules.

## 1. Create the server

Create the VPS with your SSH key already installed, so the server never accepts a password over the internet, not even once.

**1.1 SSH key on your workstation** (skip if you already have an ed25519 key)

```bash
ssh-keygen -t ed25519 -a 100 -C "you@workstation" -f ~/.ssh/id_ed25519
cat ~/.ssh/id_ed25519.pub     # paste this into the provider's "SSH keys" page
```

Use a passphrase and let your agent cache it (`ssh-add`).

**1.2 Provider settings** (Hetzner, OVH, DigitalOcean and Scaleway all have these)

| Setting        | Choose                                                  | Why                                                 |
| -------------- | ------------------------------------------------------- | --------------------------------------------------- |
| Image          | Ubuntu 24.04 LTS (or Debian 12)                         | Supported until 2029+, used by every command here   |
| Size           | ≥ 2 vCPU, 4 GB RAM, 40 GB disk                          | Enough for k3s and the apps in the Kubernetes guide |
| SSH key        | The public key from 1.1                                 | Root login is key-only from the first boot          |
| Hostname       | `kube-01`                                               | Becomes the MagicDNS name on the tailnet            |
| Cloud firewall | Inbound: TCP 22 from your current IP only, nothing else | Temporary; it is closed in step 5                   |
| IPv6           | On                                                      | Free; Tailscale can use it for direct connections   |

Write down the public IP; the guide calls it `SERVER_IP`. Find out how to reach the provider's **web console** (VNC or serial). It is your way back in if you ever lock out SSH.

## 2. First login

Log in as root this one time, patch the system, and create the sudo user you will use from now on.

```bash
ssh root@SERVER_IP
```

**2.1 Update and install basics**

```bash
apt update && apt full-upgrade -y
apt install -y curl ca-certificates gnupg ufw fail2ban unattended-upgrades jq
hostnamectl set-hostname kube-01
grep -q 'kube-01' /etc/hosts || echo '127.0.1.1 kube-01' >> /etc/hosts   # else sudo warns "unable to resolve host"
printf 'preserve_hostname: true\nmanage_etc_hosts: false\n' > /etc/cloud/cloud.cfg.d/99-hostname.cfg   # stop cloud-init reverting it at boot
timedatectl set-timezone Europe/Zurich
dpkg-reconfigure -plow unattended-upgrades        # answer Yes
```

To let security updates reboot the server at night, add this to `/etc/apt/apt.conf.d/52unattended-upgrades-local`:

```
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "04:00";
```

**2.2 Sudo user with your SSH key**

```bash
adduser admin                     # set a strong password: needed for sudo and the web console
usermod -aG sudo admin
```

Write your public key into `admin`'s `authorized_keys` **by pasting it**, instead of copying root's file. On many cloud images root's key line starts with a `command="echo 'Please login as the user ...'"` prefix. Copied over, that prefix breaks `admin` the same way.

```bash
# on the laptop: print the key and copy the whole line
cat ~/.ssh/id_ed25519.pub

# on the server, as root
install -d -m 700 -o admin -g admin /home/admin/.ssh
cat > /home/admin/.ssh/authorized_keys <<'EOF'
ssh-ed25519 AAAA...paste-your-key-here... you@workstation
EOF
chown admin:admin /home/admin/.ssh/authorized_keys
chmod 600 /home/admin/.ssh/authorized_keys
ls -la /home/admin/.ssh        # drwx------ admin admin .ssh / -rw------- admin admin authorized_keys
```

**2.3 Sudoers entry for admin.** The `sudo` group already grants sudo through `%sudo` in `/etc/sudoers`. An explicit drop-in keeps `admin` working even if the group membership is ever lost. Always validate sudoers files with `visudo`: a syntax error disables sudo for everyone.

```bash
echo 'admin ALL=(ALL:ALL) ALL' > /etc/sudoers.d/90-admin
chmod 440 /etc/sudoers.d/90-admin
visudo -cf /etc/sudoers.d/90-admin      # must print: parsed OK
visudo -c                               # whole sudo config: parsed OK
```

Never edit `/etc/sudoers` directly. Use `sudo visudo` or a file in `/etc/sudoers.d/`.

**2.4 Gate: prove admin works before touching SSH.** Keep the root session open. In a **second** terminal on the laptop, run:

```bash
ssh -t -o PreferredAuthentications=publickey -o IdentitiesOnly=yes \
    -i ~/.ssh/id_ed25519 admin@SERVER_IP 'sudo -k; sudo whoami'
# asks for admin's password, then prints: root
```

**Don't start step 3 until this prints `root`.** It proves three things: the key logs `admin` in without any password fallback, sudo works, and the password is right. If it fails, fix it in the root session; `journalctl -u ssh -n 30` shows why sshd refused. From here on, work as `admin`.

## 3. Harden OpenSSH

After this step, only `admin` can log in, only with a key, and root logins are refused.

**3.1 Drop-in config.** sshd keeps the **first** value it reads for each option, and it reads `/etc/ssh/sshd_config.d/*.conf` in name order. A `10-` file therefore beats the `50-cloud-init.conf` that many images ship with `PasswordAuthentication yes`.

`/etc/ssh/sshd_config.d/10-hardening.conf`:

```
# Who and how
PermitRootLogin no
AllowUsers admin
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
AuthenticationMethods publickey

# Limit brute force and idle sessions
MaxAuthTries 3
LoginGraceTime 20
MaxStartups 10:30:60
ClientAliveInterval 300
ClientAliveCountMax 2

# Features you don't need
X11Forwarding no
AllowAgentForwarding no
AllowTcpForwarding local      # still allows ssh -L for kubectl (6443)
PermitTunnel no
```

**3.2 Apply, without locking yourself out**

```bash
# 1. Safety net: undo the hardening automatically in 10 minutes unless you cancel it
sudo systemd-run --unit=ssh-rollback --on-active=10m /bin/sh -c \
  'mv /etc/ssh/sshd_config.d/10-hardening.conf /root/10-hardening.conf.disabled; systemctl restart ssh'

# 2. Check, then apply
sudo sshd -t                                  # syntax check: must print nothing
sudo sshd -T | grep -Ei '^(permitrootlogin|passwordauthentication|allowusers|authenticationmethods)'
# expected: no / no / admin / publickey
sudo systemctl restart ssh
```

Keep the current session open. In a **new** terminal, run `ssh admin@SERVER_IP` and then `sudo whoami`.

- **It works:** cancel the safety net with `sudo systemctl stop ssh-rollback.timer`.
- **It fails:** fix it from the open session. If that session is gone too, wait 10 minutes: the timer moves the file away and restarts sshd, and your old access comes back.

**3.3 fail2ban.** Ubuntu's package enables the `sshd` jail by default. Run `sudo fail2ban-client status sshd` to confirm it is active. It matters mostly until step 5 closes public SSH.

To check the server's ciphers and key exchange algorithms, run [ssh-audit](https://github.com/jtesta/ssh-audit) from your workstation once: `ssh-audit SERVER_IP`.

## 4. Join the tailnet

The server joins your tailnet as a **tagged** device (`tag:server`): its node key never expires, and an access rule decides who may SSH to it. Afterwards `ssh admin@kube-01` works from any of your devices running Tailscale.

**4.1 Define the tag and the access rule.** In the Tailscale admin console → **Access controls**, add the tag owner and a grant. If your policy is still the default allow-all, add your own devices' rule too, so they keep talking to each other.

```json
{
  "tagOwners": {
    "tag:server": ["autogroup:admin"],
    "tag:ci": ["autogroup:admin"],
    // the Tailscale Kubernetes operator (docs/02-platform-services.md) and the
    // devices it creates for exposed Services
    "tag:k8s-operator": ["autogroup:admin"],
    "tag:k8s": ["tag:k8s-operator"],
    "tag:k8s-db": ["tag:k8s-operator"],
    "tag:k8s-monitoring": ["tag:k8s-operator"],
    "tag:k8s-cube": ["tag:k8s-operator"]
  },
  "grants": [
    // your own devices can reach each other
    { "src": ["autogroup:member"], "dst": ["autogroup:self"], "ip": ["*"] },
    // you can SSH and reach the k8s API on servers
    {
      "src": ["you@example.com"],
      "dst": ["tag:server"],
      "ip": ["tcp:22", "tcp:6443"]
    },
    // CI runners (GitHub Actions, tag:ci) may only reach the k8s API
    { "src": ["tag:ci"], "dst": ["tag:server"], "ip": ["tcp:6443"] },
    // Postgres (postgres:5432) and Grafana (http://grafana) from your devices
    { "src": ["you@example.com"], "dst": ["tag:k8s-db"], "ip": ["tcp:5432"] },
    {
      "src": ["you@example.com"],
      "dst": ["tag:k8s-monitoring"],
      "ip": ["tcp:80"]
    },
    // cstimer + cube-db (https://cstimer.<tailnet>.ts.net) from your devices
    { "src": ["you@example.com"], "dst": ["tag:k8s-cube"], "ip": ["tcp:443"] }
  ]
}
```

The `tag:k8s*` entries are only needed once you install the Tailscale operator; they are listed here so the policy is written once.

Servers and cluster devices get no rule as a _source_, so a compromised server can't reach your laptop through the tailnet.

**4.2 Auth key.** Go to **Settings → Keys → Generate auth key**: one-off (not reusable), pre-approved, tag `tag:server`, expiry 1 hour. It is only used once, at enrollment.

**4.3 Install and enroll** (on the server)

```bash
curl -fsSL https://tailscale.com/install.sh | sh
read -rs TS_KEY                    # paste the key; keeps it out of shell history
sudo tailscale up --auth-key="$TS_KEY" --hostname=kube-01 --advertise-tags=tag:server
unset TS_KEY
tailscale status                   # shows kube-01 and your other devices
tailscale ip -4                    # 100.x.y.z
systemctl is-enabled tailscaled    # enabled: comes back after reboot
```

**4.4 Test from your workstation.** Your laptop must be on the tailnet with MagicDNS on (the default).

```bash
ssh admin@kube-01          # via MagicDNS
ssh admin@100.x.y.z        # fallback by tailnet IP
```

Add a host entry to `~/.ssh/config` so the rest of the guides can use `ssh kube-01`. The `LocalForward` line also opens the Kubernetes API tunnel automatically:

```
Host kube-01
  HostName kube-01
  User admin
  IdentityFile ~/.ssh/id_ed25519
  LocalForward 6443 127.0.0.1:6443
```

**Alternative: Tailscale SSH.** `sudo tailscale set --ssh` lets Tailscale authenticate SSH with your tailnet identity instead of keys, controlled by `ssh` rules in the policy. It is convenient, but it ties shell access to Tailscale's control plane. This guide keeps OpenSSH with keys over the tailnet, and the OpenSSH hardening from step 3 still applies.

## 5. Close public SSH

Two firewalls are closed in this step: ufw on the server allows SSH only on the `tailscale0` interface, and the provider's cloud firewall drops port 22. Do this from a session **over the tailnet** (`ssh kube-01`), never over the public IP.

**5.1 ufw on the server**

```bash
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow in on tailscale0 to any port 22 proto tcp
sudo ufw allow in on tailscale0 to any port 6443 proto tcp   # k8s API, used later
sudo ufw allow 41641/udp      # optional: direct WireGuard paths instead of DERP relays
sudo ufw delete allow OpenSSH 2>/dev/null || true
sudo ufw enable
sudo ufw status verbose
```

The tailnet policy from 4.1 already limits who can reach these ports. ufw is the second layer if that policy is ever loosened.

**5.2 Provider cloud firewall.** Delete the TCP 22 rule from step 1. Leave inbound empty, or allow only UDP 41641. Tailscale needs no inbound rule to work, because it connects outbound and traverses NAT.

**5.3 Don't bind sshd to the Tailscale IP.** It looks tidy, but sshd can start before `tailscaled` has the address at boot, which leaves you with no SSH at all. The firewall rules above give the same result without that race.

**5.4 Break-glass access.** If Tailscale is ever down, open the provider's web console and log in as `admin` with the password from 2.2. Then either re-run `sudo tailscale up`, or temporarily open SSH to your IP with `sudo ufw allow from <your-ip> to any port 22 proto tcp`, and delete that rule afterwards.

## 6. Verify

Every check below must pass before you move on to the Kubernetes guide. Run them from your workstation unless noted.

- [ ] `ssh -o ConnectTimeout=5 admin@SERVER_IP` **times out** (public SSH closed)
- [ ] `ssh kube-01` logs in over the tailnet
- [ ] `ssh root@kube-01` → `Permission denied`
- [ ] `ssh -o PubkeyAuthentication=no admin@kube-01` → `Permission denied (publickey)`
- [ ] On the server, `sudo ufw status verbose` shows only `tailscale0` rules (plus 41641/udp if added)
- [ ] On the server, `sudo ss -tlnp` shows sshd but no web server on 80/443
- [ ] In the Tailscale admin console, `kube-01` shows `tag:server` and **Expiry disabled**
- [ ] `sudo reboot`, then `ssh kube-01` works again within about a minute
- [ ] The provider web console login works with the `admin` password (test it once)

Next, continue with section 1 of [01-kubernetes.md](01-kubernetes.md). Skip its SSH and user parts, and reach the server as `ssh kube-01`, which opens the 6443 tunnel automatically through `LocalForward`.
