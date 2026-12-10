# WDMyCloud-Tailscale

Tailscale VPN client for WD MyCloud NAS devices. This package includes a Web UI manager, allowing you to connect your NAS to your private network without port forwarding. It works with the official Tailscale service **and with self-hosted control servers such as [Headscale](https://github.com/juanfont/headscale)**.

## Features

* **Web UI Manager:** status, device name, Tailscale IP, network, server and version at a glance; start, stop, restart, update and log out with one click.
* **Login from the browser:** when the NAS needs to be authenticated, the login link is shown in the UI.
* **Custom control server:** enter your Headscale URL (and optionally a pre-auth key) in *Connection settings*. Also available: device name, subnet routes, exit node, accept routes and MagicDNS.
* **Right build for every device:** the CPU is detected automatically (ARM, ARM64, x86, x86-64, ...), so the same package is meant to work on both the ARM models (e.g. EX2 Ultra) and the x86 models (e.g. PR2100/PR4100). Reports for other models are welcome.
* **Self-healing:** the service is watched every 30 seconds and restarted automatically (with back-off) when `tailscaled` crashes, hangs or loses its connection to the control server for several minutes.
* **Safe updates:** updates are downloaded onto the data volume (not the small system partition), verified with a checksum, and rolled back automatically if the new version does not start.
* **Login survives updates:** the Tailscale login and your settings are stored outside the app folder, so updating or reinstalling the app does not log the NAS out. They are deleted only when the app is uninstalled.
* **Update notice:** the Web UI checks this repository's releases once a day and shows a banner when a newer version of the app is available.
* **Real-time log viewer.**

## 📥 Installation

1. Download the latest compiled `.bin` file from the **[Releases Page](https://github.com/h4ckua11/WDMyCloud-Tailscale/releases)** which is compatible with your device model and firmware version.
2. Log in to your WD MyCloud Dashboard.
3. Navigate to **Apps** > **Install an app manually**.
4. Upload the downloaded `.bin` file. The NAS needs internet access during installation (the Tailscale binaries are downloaded then; if that fails they are fetched again when the service starts).
5. Open the Web Interface through **App Settings**. Click the login link shown there to connect to your Tailscale account, or open *Connection settings* first if you use Headscale.

### Updating the app

When a new release is available, a banner appears in the Web UI. Download the package for your model and OS version from the [Releases Page](https://github.com/h4ckua11/WDMyCloud-Tailscale/releases) and install it the same way as the first time (**Apps** > **Install an app manually**). Your Tailscale login and settings are kept.

> **Note:** the very first update *to* a version with this feature still logs you out once, because the old version removes its own data during the update. Later updates keep the login.

The **Update Tailscale** button is separate: it updates the Tailscale client itself, not this app.

### Using Headscale (or another control server)

1. Open the app, go to **Connection settings**.
2. Enter the server URL, e.g. `https://headscale.example.com`.
3. Either create a pre-auth key on the server (`headscale preauthkeys create --user <user>`) and paste it into *Auth key*, or leave it empty and approve the NAS with the login link that appears.
4. Click **Save & connect**.

Changing the login server logs the NAS out of the previous one. The auth key is used once and is never stored on the NAS.

> **Security note:** the Web UI has no password of its own; it relies on the NAS web interface. Do not expose it to the internet.

## 🔧 Troubleshooting

Everything the service does is written to the log in the Web UI (`.Tailscale_data/tailscale.log` next to the app folder on the data volume, e.g. `/mnt/HD/HD_a2/Nas_Prog/.Tailscale_data/`). Please include it in bug reports. `hooks.log` in the same folder records what the WD installer called during an install or update.

| Symptom | Cause / fix |
| --- | --- |
| `syntax error: unexpected word (expecting ")")` when starting | A binary built for another CPU was installed. This package now detects and replaces it automatically on the next start. |
| `no space left on device` during an update | Use the **Update** button (downloads to the data volume). If you run `tailscale update` over SSH, the package redirects its cache to the data volume too. At least ~120 MB must be free on the data volume. |
| Status stays at *Connecting...* | Check the NAS internet access/DNS. If the control server stays unreachable for ~3 minutes the service restarts itself. |
| Logged out after an update or reinstall | Login data is kept for 15 minutes after removing the app so that an update can pick it up. If you uninstall and reinstall more than 15 minutes later, you start fresh (that is what an uninstall means). Include `hooks.log` in a bug report if an update unexpectedly logged you out. |
| No `/dev/net/tun` on your model | Detected automatically; Tailscale then runs in userspace-networking mode (the NAS is reachable from the tailnet, but it cannot route into it). |

Useful over SSH: `tailscale status`, `tailscale ip`.

## 🛠 Building from Source

To compile this package manually, you must use the [wdpksrc](https://github.com/WDCommunity/wdpksrc) repository.

**⚠️ Important:** You **should** use the Docker container to build this package. The build environment requires OpenSSL 1.x. Building on systems with newer OpenSSL versions will cause decryption issues with the resulting package.

### Prerequisites

* Docker (or Podman) installed on your host machine.
* The `wdpk/wdpk` build image (see the [wdpksrc](https://github.com/WDCommunity/wdpksrc) repository if you need to build it yourself).

### Build all packages (recommended)

From the root of this repository:

```bash
sh build.sh
```

This builds the package for **every supported model and both MyCloud OS versions** inside the container and collects the results in `dist/`, named `<model>_Tailscale_<version>_OS3.bin` and `<model>_Tailscale_<version>_OS5.bin`. Before building it checks the scripts for Windows line endings and syntax errors.

Options (environment variables):

| Variable | Default | Purpose |
| --- | --- | --- |
| `CONTAINER` | `docker`, else `podman` | Container runtime |
| `IMAGE` | `wdpk/wdpk` | Build image |
| `OS_VERSIONS` | `3 5` | Build only some OS versions, e.g. `OS_VERSIONS=5` |
| `MODELS` | all supported models | Build only some models, e.g. `MODELS="MyCloudPR2100 MyCloudEX2Ultra"` |

Supported models: `WDMyCloudEX4`, `WDMyCloudEX2`, `WDMyCloudMirror`, `WDMyCloud`, `WDMyCloudEX4100`, `WDMyCloudDL4100`, `WDMyCloudEX2100`, `WDMyCloudDL2100`, `WDMyCloudMirrorGen2`, `MyCloudEX2Ultra`, `MyCloudPR4100`, `MyCloudPR2100`.

Example for a single model:

```bash
MODELS=MyCloudPR2100 OS_VERSIONS=5 sh build.sh
```

### Build a single package manually

1. Run the Docker container inside the root of this repository:
```bash
docker run -it -v $(pwd):/wdpksrc wdpk/wdpk /bin/bash

```


2. Navigate to the `Tailscale/` directory and run the appropriate `mksapkg` command based on your MyCloud OS version:
```bash
cd Tailscale/
# If you have MyCloud OS 3:
mksapkg-OS3 -E -s -m [model_name]
# If you have MyCloud OS 5:
mksapkg-OS5 -E -s -m [model_name]

exit
```


3. The output file will be located in the root of this repository. `mksapkg` appends the build date to the name (e.g. `MyCloudPR2100_Tailscale_2.0.bin(12102026)`); `build.sh` renames these to clean `.bin` names.

The Tailscale binaries are **not** part of the package: they are downloaded for the NAS's CPU during installation, so one package works for every model.

The package version is set in `Tailscale/apkg.rc` and is independent of the Tailscale version that gets installed.

## 🐛 Reporting Issues

Please report bugs or feature requests via the [Issues](https://github.com/h4ckua11/WDMyCloud-Tailscale/issues) tab. Include the following:

* Device Model (e.g., PR4100, EX2 Ultra)
* Firmware Version
* Logs (copied from the App Web UI)
* Detailed description of the issue
* Steps to reproduce the issue
* Any relevant screenshots

**Note:** If you are reporting a bug, please ensure you have the latest version of the package installed before submitting.

## 💡 Contributing

Contributions are welcome! If you have an idea for a new feature or have found a bug, please open an issue or submit a pull request.

## Credits

* **wdpksrc:** [WDCommunity](https://github.com/WDCommunity/wdpksrc)
* **Tailscale:** [tailscale.com](https://tailscale.com/)

This project is not affiliated with Western Digital or Tailscale in any way. All trademarks and logos are the property of their respective owners.

## License
This project is licensed under the BSD 3-Clause License. 

See the [LICENSE](LICENSE) file for details.
