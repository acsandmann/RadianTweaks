# RadianTweaks

small tweaks for [Radian](https://radian.to), with a page of their own in its settings.

unofficial, and not affiliated with Lustral Studio. needs Apple silicon and macOS 27.

## Install

open Radian once, then paste this into a terminal of your choice:

```sh
curl -fsSL https://raw.githubusercontent.com/acsandmann/RadianTweaks/main/get.sh | sh
```

if macOS asks, let <terminal> modify apps: that's how the tweaks get loaded into Radian. They're in **Radian > Settings > Tweaks**, with **Remove** at the bottom.

## Tweaks

<table>
<tr>
<td><b>Tab Trees</b><br>Tabs opened from a tab go in a tree below it. Fold trees, or drag tabs in and out.</td>
<td width="260"><img src="docs/tab-trees.png" width="240" alt="Tabs in two trees"></td>
</tr>
<tr>
<td><b>Media Controls</b><br>What's playing, at the bottom of the sidebar. Point at it for the controls.</td>
<td><img src="docs/media-controls.png" width="240" alt="A song with its controls"></td>
</tr>
<tr>
<td><b>Swipe Between Spaces</b><br>Swipe with two fingers on the sidebar, or click the dots.</td>
<td><img src="docs/spaces.png" width="240" alt="A dot for each space"></td>
</tr>
<tr>
<td><b>Apple Passwords</b><br>Fills in your logins and verification codes, and saves new logins. ⇧⌘\ opens the list for a site.</td>
<td><img src="docs/apple-passwords.png" width="240" alt="Saved logins below a field"></td>
</tr>
<tr>
<td><b>Strong passwords</b><br>Part of Apple Passwords. Suggests one that fits the site's rules.</td>
<td><img src="docs/strong-password.png" width="240" alt="Suggested passwords below a field"></td>
</tr>
<tr>
<td><b>Adaptive Dark Mode</b><br>Like Safari's. Darkens light websites while your Mac is in dark mode. Turn it on for each in the menu by the address, or for all of them.</td>
<td><img src="docs/adaptive-dark-mode.png" width="240" alt="The switch in the page menu"></td>
</tr>
<tr>
<td><b>Settings Search</b><br>Finds any of Radian's settings. Press ⌘F.</td>
<td><img src="docs/settings-search.png" width="240" alt="Settings that match a search"></td>
</tr>
<tr><td colspan="2"><b>Passkeys</b><br>Sign in with your passkeys from Apple Passwords. A small window of another browser asks for them.</td></tr>
<tr><td colspan="2"><b>Command Line</b><br>Lets agents and scripts use Radian with the <code>radian</code> command. They can be kept to a folder of their own.</td></tr>
<tr><td colspan="2"><b>Pop Out Videos Only Between Tabs</b><br>Videos stay in their page when you switch to another app.</td></tr>
<tr><td colspan="2"><b>Add Tab Button at the Bottom</b>, <b>Hide Add Tab Button</b>, <b>Hide Profile Button</b><br>A tidier sidebar.</td></tr>
</table>

## Good to know

<details>
<summary><b>Setting up Apple Passwords</b></summary>

- Apple hasn't approved Radian for this yet, so it goes through another browser that is. You need one installed: Chrome, Edge, Vivaldi, Helium, or any other made from Chromium that Apple has approved. 
- macOS shows a 6-digit code to type in, once each time you open Radian.
- Passwords stay in memory for up to two minutes, and are never written to disk.
- Radian's own **iCloud Passwords** button is hidden while this is on.

</details>

<details>
<summary><b>Setting up Passkeys</b></summary>

- With one of the browsers above installed, there's nothing to set up. Helium goes first if you have it. macOS may ask once to let it use your passkeys. It opens with an empty profile that's deleted afterwards, so it never sees your tabs or logins.
- Without one, a small Safari window asks instead. In Safari's settings, turn on **Advanced > Show features for web developers**, then **Developer > Allow JavaScript from Apple Events**. Any app you allow to control Safari can then run scripts on its pages. Let `safari-passkey` control Safari when macOS asks. If you said no, it's in **System Settings > Privacy & Security > Automation**.
- Save new passkeys in Passwords when macOS asks where.
- Passkeys in a frame inside another site don't work. Turn off extensions that do the same thing.

</details>

<details>
<summary><b>Using Command Line</b></summary>

```sh
radian open example.com --read
radian tabs
radian skills install   # teaches your agents the command
radian --help
```

While it's on, any program running as you can see and change every page you're signed in to, except in private windows. **Keep Agents in Their Own Folder** keeps agents that use the command to the tabs they opened. Those are still signed in to your sites, and it doesn't stop a malicious program.

</details>

<details>
<summary><b>The <code>radiantweaks</code> command</b></summary>

The same switches, for your terminal: `radiantweaks list` and so on. If it isn't found, add `~/.local/bin` to your `PATH`.

| Command | What it does |
|---|---|
| `list` | Shows the tweaks and which are on |
| `on "Tab Trees"`, `off`, `toggle` | Changes tweaks |
| `pause`, `resume` | Turns every tweak off, and back on |
| `export tweaks.json`, `import` | Saves which tweaks are on, and loads them again |
| `status`, `doctor` | Shows what's installed, and fixes it |
| `update`, `update-radian` | Updates RadianTweaks, or Radian |
| `restore` | Puts the original Radian back. `--purge` deletes RadianTweaks too |

</details>

<details>
<summary><b>Updates and problems</b></summary>

- Radian updates as usual and keeps the tweaks. RadianTweaks updates when Radian quits, unless you turn that off on the Tweaks page. **Check Now** there gets a new one right away.
- After two crashes in a row, Radian opens with every tweak off. If an update breaks a tweak, that one turns itself off and says so.
- If you didn't let Terminal modify apps, turn it on in **System Settings > Privacy & Security > App Management**.
- If macOS says **Possible malware, Paste blocked**, that comes up for any command if you rarely use Terminal. [This is what it runs](get.sh). If you trust it, choose **Paste Anyway**.
- If the Tweaks page is gone, run the install line again. Your choices are kept.

</details>

<details>
<summary><b>What it changes</b></summary>

- Radian's copy of the Sparkle framework gets one extra line that loads the add-on, and a signature made on your Mac. Radian's own executable isn't touched. The original is in `~/Library/Application Support/RadianTweaks`.
- The add-on can do everything Radian is allowed to, like use your camera, microphone and iCloud. Any software running as you could replace it. Only install it if you're fine with that.

</details>

## Build it yourself

Needs Apple's developer tools (`xcode-select --install`) and [Rust](https://rustup.rs). To update, run `git pull && ./install.sh`. [More about the code](CONTRIBUTING.md).

```sh
git clone https://github.com/acsandmann/RadianTweaks.git
cd RadianTweaks && ./install.sh
```

## License

[MIT](LICENSE). The `radian` command is a changed copy of [Ardia's](https://github.com/ardia-browser/plugins), under the [Apache License 2.0](radian-cli/LICENSE). [Its readme](radian-cli/README.md) lists the changes.
