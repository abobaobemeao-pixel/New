# SwfPad

A small editor for macOS that opens a SWF, lets you change its ActionScript or
P-code, and builds a new SWF. The original file is never overwritten.

It uses the [FFDec](https://github.com/jindrapetrik/jpexs-decompiler) library to
decompile and compile, and [Monaco](https://github.com/microsoft/monaco-editor),
the text editor inside VS Code. It runs entirely on your Mac.

## Build

**Codemagic:** start the workflow "SwfPad (SWF editor for Mac)" on the `swfpad`
branch and download `SwfPad.dmg` from the finished build.

**On your own Mac:** install a JDK 21 (`brew install --cask temurin@21`), then run
`bash SwfPad/build.sh`. The result is in `SwfPad/build`.

The build downloads FFDec and Monaco in fixed versions, checks them, bundles Java
into the app, and tests the finished app with two sample SWFs from FFDec.

## Install

1. Open `SwfPad.dmg` and drag SwfPad into Applications.
2. The app is not signed with an Apple developer account, so run this once:

   ```
   xattr -dr com.apple.quarantine /Applications/SwfPad.app
   ```
3. Open it. It gets its own window if Chrome, Edge or Brave is installed, and
   otherwise opens in your default browser.

The app is built for Apple silicon.

## Use

| Key | What it does |
|---|---|
| Cmd+O | Open a SWF |
| Cmd+P | Go to a class. `Player:13` jumps to line 13 |
| Cmd+Shift+F | Search all scripts, ActionScript or P-code |
| Cmd+S | Compile the current script into the SWF in memory |
| Cmd+Shift+B | Write the new SWF, `name_mod.swf` next to the original |
| F5 | Build and run with the AIR SDK from `~/sdks/air` |
| Cmd+Shift+P | All commands: new class, undo last compile, build as... |

- Compiled changes stay in memory until you build. After closing the window they
  are kept for 4 hours. Open SwfPad again to get back to them.
- "Compiled" means the code is valid, not that the SWF works. Test the result.
- Warnings about unknown names are usually typos, but properties created while
  the SWF runs can also cause them.
- Log file: `~/Library/Logs/SwfPad.log`

## Files

| Path | Contents |
|---|---|
| `src/swfpad/Engine.java` | Everything that touches the SWF |
| `src/swfpad/Main.java` | Local server behind the window, running the SWF |
| `web/` | The editor window |
| `mac/` | Launcher, Info.plist, icon, third-party licences |
| `test/smoke.py` | Test of the finished app |
| `build.sh` | Builds, tests and packages the app |
