# virals-ibkr-cli-login

Start and log in to Interactive Brokers' **IB Gateway** or **TWS** on Linux from a terminal, including from another device over SSH.

The script asks which app and trading mode (live or paper) you want, takes your username and password (or uses ones saved in your keyring), logs in, and passes on the 2FA prompt.

## Why

The main use case is starting IB Gateway or TWS on your computer from somewhere else, such as a laptop or phone, over SSH. The app opens and logs in on that computer's own desktop, so you don't need to sit at it or use remote desktop.

I use it to bring up Gateway or TWS for a local MCP server and scripts that connect to the IBKR API.

## Requirements

- **Linux with a desktop session** (tested on Fedora with GNOME, Wayland; X11 works too).
- **IB Gateway**, installed in its default location (`~/Jts/ibgateway/`). It's needed even if you only use TWS, because its bundled Java is used to build a small helper.
- **TWS** (optional), installed in its default location (`~/Jts/tws`).
- **Java 11 or newer** on your `PATH`. On Fedora: `sudo dnf install java-latest-openjdk`.
- **Optional, to save passwords:** `secret-tool` and GNOME Keyring. On Fedora: `sudo dnf install libsecret`.

## Setup

```bash
git clone https://github.com/viralypatel/virals-ibkr-cli-login.git
cd virals-ibkr-cli-login
```

That's all. A small Java helper is built automatically the first time you run the script.

## Usage

### Log in

1. Run the script:

   ```bash
   ./ibkr-cli-login.sh
   ```

2. **Pick the app**: IB Gateway or TWS. Use ↑/↓ and Enter.
3. **Pick the trading mode**: Live or Paper.
4. **Enter your username and password.** Once you have saved accounts, you pick one from a list instead.
5. **Choose whether to save them** in the GNOME keyring. If you do, next time you won't need to type them.
6. **Wait for the app to open and fill in the login form.** It then clicks Log In for you.
7. **Complete 2FA** if IBKR asks: type the code at the prompt, or approve the notification in the IBKR Mobile app.

When it finishes you'll see `logged in`. A full run looks like this:

```
App: IB Gateway
Trading mode: Paper
Username (paper): myuser
Password:
Save to the GNOME keyring for next time?: Yes
Launching IB Gateway 1046 (paper) from /home/me/Jts/ibgateway/1046/ibgateway
  selected Paper Trading
  filled username and password in 'IBKR Gateway'
  clicked 'Log In'
  Code requested: 'Second Factor Authentication' Enter the security code ...
2FA code: 123456
  entered code and clicked 'OK'
login form closed: logged in
```

### Skip the questions

Once an account is saved, you can pass everything as options:

```bash
./ibkr-cli-login.sh -a gateway -m paper   # choose app and mode, still ask for the rest
./ibkr-cli-login.sh -y                    # no questions: Gateway, live, last saved account
```

If the app is already running, the script asks whether to restart it. Add `-r` to restart without asking.

### From another device over SSH

1. Make sure you're logged in to the desktop on the computer that runs IBKR. A locked screen is fine, but the computer must be awake, not suspended.
2. SSH in and run the script as usual:

   ```bash
   ssh my-desktop
   cd virals-ibkr-cli-login
   ./ibkr-cli-login.sh
   ```

The app opens on the computer's own screen, not on the device you're typing on. Saved passwords work as long as the keyring is unlocked, which it is once you've logged in to the desktop.

### Stop the apps

```bash
./ibkr-cli-stop.sh            # stop IB Gateway and TWS, if running (asks first)
./ibkr-cli-stop.sh -a tws     # only TWS (or -a gateway)
./ibkr-cli-stop.sh -y         # don't ask
```

Stopping or restarting ends the IBKR session and any API connections. Orders already placed stay on IBKR's servers.

## Recommended security setup

Being able to start a brokerage login remotely means your SSH access deserves care. This is the setup I use:

1. **Reach the computer only over [Tailscale](https://tailscale.com/)**, a private network between your own devices. Don't expose SSH to the internet or forward port 22 on your router.

   ```bash
   sudo dnf install tailscale
   sudo systemctl enable --now tailscaled
   sudo tailscale up
   ```

   Then connect from your other devices with their Tailscale name, for example `ssh my-desktop`.

2. **Use SSH keys only, on your own devices.** On each device you connect from, create a key and copy it over:

   ```bash
   ssh-keygen -t ed25519
   ssh-copy-id you@my-desktop
   ```

3. **Turn off password logins** on the computer running IBKR, once key login works. Create `/etc/ssh/sshd_config.d/10-keys-only.conf`:

   ```
   PasswordAuthentication no
   KbdInteractiveAuthentication no
   PermitRootLogin no
   ```

   Then `sudo systemctl restart sshd`. Keep your current SSH session open and check that a new one still connects before you log out.

4. **Optional: allow SSH only from Tailscale.** With firewalld (Fedora's default):

   ```bash
   sudo firewall-cmd --permanent --zone=trusted --add-interface=tailscale0
   sudo firewall-cmd --permanent --remove-service=ssh
   sudo firewall-cmd --reload
   ```

5. **Keep the IBKR API local.** In TWS or Gateway, under API settings, keep "Allow connections from localhost only" on, so only programs on that computer (like a local MCP server) can use the API.

Also:

- **Save passwords in the keyring**, not in scripts or environment variables. The script never writes them to files, logs or command lines.
- **Use 2FA** on your IBKR account. Failed logins can lock it, so the script never submits a login without real credentials.

## More

- [docs/REFERENCE.md](docs/REFERENCE.md): all options, environment variables, detailed behaviour, troubleshooting and tests.
- [docs/DESIGN.md](docs/DESIGN.md): how it works inside and why.

## Licence

MIT. See [LICENSE](LICENSE). Not affiliated with or endorsed by Interactive Brokers.
