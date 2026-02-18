# WDMyCloud-Tailscale

Tailscale VPN client for WD MyCloud NAS devices. This package includes a Web UI manager, allowing you to connect your NAS to your private network without port forwarding.

## Features

* **Web UI Manager:** Manage the service directly from the NAS interface (`Tailscale/index.php`).
* **Real-time Monitoring:** Integrated log viewer.
* **Service Control:** Start, stop, restart, and update tailscale easily.

## 📥 Installation

1. Download the latest compiled `.bin` file from the **[Releases Page](https://github.com/h4ckua11/WDMyCloud-Tailscale/releases)** which is compatible with your device model and firmware version.
2. Log in to your WD MyCloud Dashboard.
3. Navigate to **Apps** > **Install an app manually**.
4. Upload the downloaded `.bin` file.
5. Open the Web Interface through **App Settings** to connect to your Tailscale account.

## 🛠 Building from Source

To compile this package manually, you must use the [wdpksrc](https://github.com/WDCommunity/wdpksrc) repository.

**⚠️ Important:** You **should** use the Docker container to build this package. The build environment requires OpenSSL 1.x. Building on systems with newer OpenSSL versions will cause decryption issues with the resulting package.

### Prerequisites

* Docker installed on your host machine.
* (Optional) `wdpksrc` repository.

### Build Steps

1. Run the Docker container inside the root of this repository:
```bash
docker run -it -v $(pwd):/wdpksrc wdpk/wdpk /bin/bash

```


2. Navigate to the `Tailscale/` directory and run the appropriate `mksapkg` command based on your MyCloud OS version:
```bash
cd Tailscale/
# If you have MyyCloud OS 3:
mksapkg-OS3 -E -s -m [model_name]
# If you have MyyCloud OS 5:
mksapkg-OS5 -E -s -m [model_name]

exit
```


3. The output file will be located the root of this repository.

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