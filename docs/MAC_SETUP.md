# Running the app from a Mac (Apple Silicon)

## 1. One-time setup

1. Install **Xcode** from the Mac App Store and open it once. Accept the licence and let it install
   the iOS platform (Xcode → Settings → Components if it doesn't ask).
2. In Terminal:
   ```bash
   sudo xcode-select -s /Applications/Xcode.app
   /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
   echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> ~/.zprofile && eval "$(/opt/homebrew/bin/brew shellenv)"
   brew install xcodegen
   ```
3. Add your Apple ID: Xcode → Settings → Accounts → **+** → Apple ID. A free account works (apps
   installed with it expire after 7 days); with the paid developer programme see section 7.

## 2. Get the code

```bash
cd ~/Developer 2>/dev/null || mkdir -p ~/Developer && cd ~/Developer
git clone https://github.com/bashafridi-a11y/Obd.git
cd Obd
git checkout claude/sweet-feynman-9iyk1y
swift test                                   # optional: package tests on the Mac
python3 tools/test_tools.py && python3 tools/test_emulator.py
```

## 3. Make it yours

1. The bundle id is set to `com.bashafridi.obd.app` in `project.yml`. Use the same id in App Store
   Connect and the CarPlay request.
2. Nothing to remove for CarPlay: the app is signed with the empty `App/OBD.entitlements` until
   Apple grants the CarPlay entitlement (see section 7).
3. Generate and open the project:
   ```bash
   xcodegen generate
   open OBD.xcodeproj
   ```
4. Signing: put your Team ID (10 characters, from developer.apple.com → Account → Membership
   details) in your shell profile once, so every `xcodegen generate` keeps it:
   ```bash
   echo 'export OBD_TEAM_ID=AB12CDE345' >> ~/.zprofile   # your own Team ID
   source ~/.zprofile && xcodegen generate
   ```
   (Or pick the **Team** under the OBD target → **Signing & Capabilities**; that choice is lost
   on the next `xcodegen generate`.)

Re-run `xcodegen generate` whenever `project.yml` changes (or after `git pull`).

## 4. Try it in the Simulator with the fake car

1. In a Terminal tab, start the emulator (leave it running):
   ```bash
   python3 tools/elm327_emulator.py --chip v15 --vehicle toyota --host 127.0.0.1
   ```
   Other options: `--vehicle obd2` or `ev`, `--chip genuine|v21|stn`.
2. In Xcode pick an iPhone simulator at the top and press **⌘R**.
3. In the app: **Settings** → profile *Toyota Land Cruiser 100…* → Connection **Wi-Fi** →
   Host `127.0.0.1`, Port `35000` → **Connect**. The Dashboard should start moving.
4. CarPlay: in the Simulator menu **I/O → External Displays → CarPlay** (Xcode 27 renames the
   Simulator to *Device Hub*; the item is under **Device**).

## 5. Run on your iPhone

1. Connect the iPhone by cable, unlock it and tap **Trust**.
2. On the iPhone: Settings → Privacy & Security → **Developer Mode** → on (it restarts).
3. In Xcode choose your iPhone at the top and press **⌘R**.
4. First launch with a free account: iPhone Settings → General → **VPN & Device Management** →
   trust your developer profile.

## 6. In the Land Cruiser

1. Plug the adapter into the OBD port (under the dash, driver's side). Ignition **on**.
2. Wi-Fi adapter: on the iPhone join its network (usually `WiFi_OBDII`). Keep it even though iOS
   says "No Internet". In the app use Host `192.168.0.10`, Port `35000`. Allow **Local Network**
   when asked.
3. Bluetooth LE adapter: choose **Bluetooth LE** → **Scan for adapters** → pick it. Don't pair it
   in iOS Settings; the app connects directly.
4. Tap **Connect**. If it can't find the ECU: **Terminal** tab → **K-Line probe** button → **Run
   auto-probe** (can take a few minutes).
5. To confirm the Toyota byte positions, drive a few minutes with the dashboard open, then
   Settings → **Prepare traffic log** → **Share**, and send the log back for analysis.

## 7. With a paid developer account

* Apps you install don't expire after 7 days, and step 5.4 (trusting the profile) isn't needed.
* **CarPlay entitlement:** request it at developer.apple.com/contact/carplay (category: *Driving
  Task*; describe it as a vehicle diagnostics read-out). Apple reviews it manually.
  Once approved, go to Certificates, Identifiers & Profiles → Identifiers → your app id →
  *Additional Capabilities* and enable **CarPlay Driving Task**. Then in `project.yml` change
  `CODE_SIGN_ENTITLEMENTS: App/OBD.entitlements` to `App/OBD-CarPlay.entitlements`, run
  `xcodegen generate`, and Xcode's automatic signing picks it up.
  The phone then shows the app on a real CarPlay head unit.
* **TestFlight** (install without a cable, share with others): in App Store Connect create an app
  with the same bundle id; in Xcode choose *Any iOS Device*, then Product → **Archive** →
  Distribute App → TestFlight & App Store. The build appears in the TestFlight app on your iPhone
  after processing.

## 8. Optional: let Claude Code build on this Mac

```bash
brew install node
claude mcp add XcodeBuildMCP -- npx -y xcodebuildmcp@latest
```

## Troubleshooting

| Problem | Fix |
|---|---|
| "No such module OBDUI" | Run `xcodegen generate` again, then File → Packages → Reset Package Caches. |
| Signing error mentioning CarPlay | `CODE_SIGN_ENTITLEMENTS` in `project.yml` must be `App/OBD.entitlements` until Apple approves CarPlay. |
| `git pull` refuses: local changes to `App/Info.plist` | An older `project.yml` let xcodegen rewrite it. Run `git checkout -- App` then `git pull`. |
| "Failed to register bundle identifier" | The bundle id is taken; choose another in `project.yml`. |
| Connect times out on Wi-Fi | Check the iPhone is on the adapter's Wi-Fi, and Local Network is allowed (Settings → Privacy → Local Network). |
| `UNABLE TO CONNECT` / `BUS INIT ERROR` | Ignition on? Run the K-Line probe. Cheap "v2.1" clones can't do the Toyota 9600-baud init; the adapter report in Diagnostics says if yours is one. |
