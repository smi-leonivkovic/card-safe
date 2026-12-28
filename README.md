# Card Safe

Menu bar app for camera cards. It has no window: the card icon shows and animates the state (scanning, hopping = files to copy,
filling up = copying, tick = safe, shaking = problem), and a click opens the panel. Plug in a card: the panel opens by itself (can be switched off in the ⋯ menu) and shows which files aren't copied yet, copies them to
`<drive>/<NN_Client>/<yyyyMMdd>_<Event>/<Wide|Tele|Moving|DJI|Audio|Photos|Misc>` and says when the card is safe to eject.

- A file is safe only after the copy was read back from the drive and its SHA-256 matched the card, and while that copy still exists.
- It never writes to, deletes from or formats a card, and never overwrites a file (a name clash gets `_2`).
- If the drive drops out, it retries for a while; pressing Copy again continues where it stopped.
- The date comes from the recordings; before 8:00 counts as the night before. A new client gets the next number.
- Give each card a name (sticker). The app knows it again by its footage until the card is formatted. "Find a file…" shows which card a file came from and whether it is still on it; `Card log.csv` in the event folder has the same list.
- Several cards can be copied at once, each to its own camera folder; same file names never collide.
- A freshly formatted card (removable, exFAT or FAT, no client folders) counts as a card, never as a drive to copy to.
- `PRIVATE` and `MISC` camera index files are skipped, media in there (Sony) is not.
- Office NAS and Google Drive (switches at the bottom, off by default): a second copy of the event folder to `<folder>/<Client>/<Event>`, read from the drive, never from the card. It waits while cards are copied, continues after a restart and never deletes. NAS copies are read back and compared; Drive counts a file once Google confirms the upload, then the space on this Mac is freed. `Exports`, caches and `Card log.csv` are left out.
- Plug in a drive while this Mac is in the NAS's own network (not over VPN): a message says which dated folders (`20261223_Pacha`) aren't on the NAS yet and offers to back them up. Accepting does it once and switches off again; it pauses outside the office.
- Three files of a card overlap (read, write, check), so the card is always being read: about 25-40 % faster than one after the other.
- Copies and uploads outside the app show under "Transfers" and in the menu bar icon (a second card that fills up; with no card plugged in it also shows the percentage). Start them with `bin/cardsafe-job`, e.g. `nohup caffeinate -ims cardsafe-job --title "Backup → Drive" -- rclone copy <src> <remote:dst> &`. rclone gets JSON stats added, so bytes, speed and time left show; its `--log-file` becomes the job's log. Any other command shows as running until it ends. A job whose process is gone shows as stopped. Status files: `~/Library/Application Support/Card Safe/jobs/`; finished jobs can be hidden with ×, and go away after a week. `CardSafe --jobs` lists them.
- SMI NAS section: shows whether the NAS is reachable (office network or Tailscale), whether the rclone mount `~/NAS` (LaunchAgent `de.smi.rclone-nas`) runs, and the free space. "Copy to NAS…" copies folders or files into a NAS folder as an rclone job with progress under Transfers; use it for footage instead of Finder, which would park everything in this Mac's cache first. "Open" opens `~/NAS`, ⋯ restarts the connection or shows its log. What the mount still has to upload shows as the first transfer. It reads the mount's rc at 127.0.0.1:5572 and never touches the mount itself, so a hanging NAS can't freeze the app. Settings (defaults): `nas.mount`, `nas.remote`, `nas.host`, `nas.rc`, `nas.agent`. `CardSafe --nas` prints the status.
- Each Mac keeps its own list: `~/Library/Application Support/Card Safe/index.json`.

`./build.sh` builds `build/Card Safe.app`, `./test.sh` tests the copy engine on disk images.
`CardSafe --demo <card>,<card>` copies cards through the panel (tests only).

## Install (for an agent)

Needs an Apple silicon Mac with macOS 14 or newer and `gh` signed in to an account that can read this repo.

```sh
d=$(mktemp -d)
gh release download --repo smi-leonivkovic/card-safe --pattern Card-Safe.zip --dir "$d"
osascript -e 'quit app "Card Safe"' 2>/dev/null || true
mkdir -p ~/Applications
ditto -x -k "$d/Card-Safe.zip" ~/Applications
codesign -v ~/Applications/"Card Safe.app" && open ~/Applications/"Card Safe.app"
```

The same commands update an installed copy. Don't quit the app while a card is being copied.
The user has to click Allow when macOS asks about removable volumes. If the release can't be used,
clone the repo and run `./build.sh` (needs the Xcode Command Line Tools), then copy `build/Card Safe.app` to `~/Applications`.
