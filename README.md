<p align="center"><img src="docs/icon.png" width="160" alt="MicroscopeConnect icon: a white microscope on a teal background"></p>
<h1 align="center">MicroscopeConnect</h1>
<p align="center">A clean, simple app for cheap USB and Wi-Fi microscopes.<br>A Camscope alternative for Jiusion, Ninyoon, Cainda and similar 4K WiFi microscopes.</p>
<p align="center"><a href="https://github.com/Zeyphers/MicroscopeConnect/releases/latest"><b>Download</b></a></p>

Plug in your microscope and the picture fills your screen. You can take photos and videos, measure things, slide around to build one big picture, or turn the focus wheel to get a picture that's sharp all over. Everything stays on your computer.

| Version | State |
|---|---|
| **Mac** (macOS 14 or later, M1 chip or newer) | Used with a real microscope over USB. Focus stacking has only been tested with simulated pictures so far, and Wi-Fi isn't fully tested |
| **Windows** (10 or 11) | **Untested.** Has fewer features. Never tried with a real microscope |
| **Linux** (64-bit Intel or AMD) | **Untested.** Has fewer features. Never tried with a real microscope |

## Will it work with my microscope?

It was made for the **Jiusion 4K WiFi Microscope**, which uses the **Camscope** phone app. That's the only one I've tried.

The others in this table look like the same kind, because their makers' instructions describe the same app and the same names:

| Microscope | Phone app | Wi-Fi name | USB name | Tried with this app? |
|---|---|---|---|---|
| [Jiusion 4K WiFi Microscope](https://jiusion.com/pages/4k-wifi-microscope) | Camscope | `HD-Microscope-xxx` | `GENERAL - UVC` | **Yes, on a Mac over USB** |
| [Ninyoon 4K WiFi Microscope](https://ninyoon.com/pages/ninyoon-4k-wifi-microscope) | Camscope | `HD-Microscope-xxx` | `GENERAL - UVC` | Not yet |
| [Ninyoon 4K WiFi Microscope Pro](https://ninyoon.com/pages/ninyoon-4k-wifi-microscope-pro) | Camscope | `HD-Microscope-xxx` | `GENERAL - UVC` | Not yet |
| [Cainda 4K WiFi Digital Microscope X201](https://caindahelp.com/x201-wifi-digital-microscope-driver-a00019a1.html) | Camscope | `HD-Microscope-xxxx` | `GENERAL-UVC` | Not yet |

Yours isn't listed? The same microscope is often sold under different brand names. There's a good chance it's this kind if any of these are true:

- Its instructions tell you to install **Camscope**.
- Its Wi-Fi network name starts with **HD-Microscope**.
- Your computer calls it **GENERAL - UVC** when it's plugged in.

Other microscopes that act like a webcam may work over USB too. The capture button and Wi-Fi only work with this kind.

If you try one, please [tell me how it went](https://github.com/Zeyphers/MicroscopeConnect/issues) so I can update the list.

## Set it up on a Mac

1. Download **MicroscopeConnect-Mac.zip** from the [latest release](https://github.com/Zeyphers/MicroscopeConnect/releases/latest) and double-click it to unzip it.
2. Drag **MicroscopeConnect** into your **Applications** folder.
3. Double-click it. The first time, your Mac will say it can't check the app. That's because I don't pay Apple for a developer account. Click **Done**.
4. Open **System Settings > Privacy & Security**, scroll down, and click **Open Anyway** next to MicroscopeConnect. You only do this once.
5. Turn the microscope on and plug it into the Mac with a USB cable.
6. When the Mac asks about the camera, click **Allow**. The microscope counts as a camera. If you have another USB webcam, unplug it so the app picks the microscope.

If you'd rather not trust a download, you can [build it yourself](#build-it-yourself).

## Set it up on Windows (untested)

1. Download **MicroscopeConnect-Windows-untested.exe** from the [latest release](https://github.com/Zeyphers/MicroscopeConnect/releases/latest).
2. Turn the microscope on, plug it in with a USB cable, then double-click the file. It can take several seconds to open.
3. If Windows says it protected your PC, click **More info**, then **Run anyway**. It says this about programs from people it doesn't know.
4. If you see your webcam, click **Next camera** until the microscope appears.

## Set it up on Linux (untested)

1. Download **MicroscopeConnect-Linux-untested.tar.gz** from the [latest release](https://github.com/Zeyphers/MicroscopeConnect/releases/latest).
2. Turn the microscope on, plug it in, then run:

   ```bash
   tar -xzf MicroscopeConnect-Linux-untested.tar.gz
   ./MicroscopeConnect
   ```

3. If there's no picture, your user may need permission to use cameras. Run `sudo usermod -aG video $USER`, then log out and back in.

## What it does

| | Mac | Windows and Linux |
|---|---|---|
| Live picture, photos, video, freeze | Yes | Yes |
| Rotate, mirror and flip | Yes | Yes |
| **Surface scan:** slide the microscope around and get one big picture | Yes, built live with guidance | Yes, joined when you finish |
| **Focus stack:** turn the focus wheel slowly and get one picture that's sharp all over | Yes | Yes |
| Zoom, brightness, colour, sharpening | Yes | No |
| Measure things, scale bar, grid, crosshair | Yes | No |
| Set which way is up | Yes | No |
| The microscope's own capture button | Yes (needs your Mac password) | No |
| Wi-Fi | Yes, but USB is better | No |

Photos, videos and scans are saved in `Pictures/MicroscopeConnect`.

### Tips

- **Use USB, not Wi-Fi.** The picture is better, and your computer stays on the internet.
- **For a smoother picture, choose a smaller size.** The microscope itself is the limit. Over USB, the one I tested sent about 24 pictures a second at 720p, 12 to 14 at 1080p, and 5 at 4K.
- **Scanning:** move slowly and overlap where you've been. If it gets lost, go back to somewhere it has already seen.
- **Focus stacking:** rest the microscope on something steady, and turn the wheel slowly from one end to the other.
- **Measuring:** first set the scale using something you know the size of, such as a ruler. Set it again if you change the zoom or the height.
- **The + and − buttons** on the microscope don't do anything over USB.

## If there's no picture

1. Unplug the cable, turn the microscope off, wait 10 seconds, then turn it on and plug it back in.
2. Try another cable. Many charging cables can't carry video, even though the light comes on.
3. Plug straight into the computer, not through a hub.
4. Charge it for half an hour. A low battery can make it cut out.
5. Close other apps that use the camera, such as Camscope or a video call.
6. On a Mac, check that MicroscopeConnect is turned on in **System Settings > Privacy & Security > Camera**.

## How it works

- **USB:** the microscope pretends to be a webcam, so the app reads it like one.
- **Surface scan:** the app compares each picture with the ones before it, works out how far you moved, and lays them down like overlapping photos on a table.
- **Focus stack:** only part of a bumpy object is in focus at once. The app lines up every picture you take while turning the wheel, then keeps the sharpest part of each.
- **Capture button (Mac only):** macOS ignores the button, so a small helper program has to talk to the microscope directly. That needs your password each time you turn it on. The helper stops when you quit the app. It's optional, and its code is in [`Helper/helper.c`](Helper/helper.c).
- **Wi-Fi (Mac only):** the microscope sends its video over its own Wi-Fi network, and the app puts the pieces back together.

The app has no accounts, ads or tracking, and doesn't send your pictures anywhere.

## Build it yourself

**Mac:** install Apple's command line tools (`xcode-select --install`) and [Homebrew](https://brew.sh), then:

```bash
brew install libusb
git clone https://github.com/Zeyphers/MicroscopeConnect.git
cd MicroscopeConnect
./build.sh
```

`MicroscopeConnect.app/Contents/MacOS/MicroscopeConnect --selftest` checks it without a microscope.

**Windows and Linux:** install [Python](https://www.python.org/downloads/) 3.10 or later, then, in the `windows-linux` folder:

```bash
pip install -r requirements.txt
python microscopeconnect.py
```

On Linux you may also need Tk, for example `sudo apt install python3-tk`. Add `--selftest` to check it without a microscope.

## Tried it on Windows or Linux?

Please [open an issue](https://github.com/Zeyphers/MicroscopeConnect/issues) and say what happened, even if it just worked.

## Licence

[GPL-3.0](LICENSE). You can use, change and share it, but if you share a changed version, it has to be open source too. The Mac app includes [libusb](https://libusb.info) (LGPL-2.1). The Windows and Linux downloads include Python, OpenCV, NumPy and Pillow, under their own licences.

This is a hobby project. It isn't connected to Jiusion, Ninyoon, Cainda, or the makers of Camscope.
