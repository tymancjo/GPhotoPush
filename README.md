# GPhotos Push

A small macOS menu bar app that uploads photos from local folders to **Google Photos**, one way.

Google Drive for desktop stopped backing up folders to Google Photos on **10 August 2026**. The only built-in replacement is "Back up folders" on photos.google.com, which runs only while a Chrome tab is open. GPhotos Push fills that gap. It runs quietly in the menu bar (ideally on an always-on Mac) and pushes new JPGs to Google Photos using [rclone](https://rclone.org).

- **Upload only.** It never downloads, changes or deletes anything locally or in Google Photos.
- **Folders and all their subfolders.** Each top-level folder becomes **one flat album** (e.g. `Analog`, `Digital`), or you can upload to the library without albums.
- **Remembers what it has sent.** A local list of uploaded files means each run only pushes new photos.
- **Manual or daily.** An *Upload now* button, plus an optional daily automatic run at a chosen hour.
- **iCloud Drive aware.** Files that are only in iCloud (not downloaded) are requested from iCloud and uploaded on the next run.
- **Original quality.** Uploads through the Google Photos API are always stored at original quality and count toward your Google storage.

Currently uploads `.jpg` / `.jpeg` files.

---

## Requirements

- macOS 15 or later (built with Xcode 26)
- [Homebrew](https://brew.sh) and rclone: `brew install rclone`
- A Google account with Google Photos
- Your own Google Cloud OAuth client ID (free; setup below). rclone's shared client ID is being retired during 2026.

---

## Setup

### 1. Create a Google Cloud OAuth client (one time)

1. Open [console.cloud.google.com](https://console.cloud.google.com) and create a new project (e.g. "GPhotos Push").
2. **APIs & Services → Library**: search for **Photos Library API** and click **Enable**.
3. **APIs & Services → OAuth consent screen** (opens *Google Auth Platform*):
   - **Branding**: app name, support email, plus
     - Home page: `https://<your-github-user>.github.io`
     - Privacy policy: `https://<your-github-user>.github.io/privacy.html`
     - Authorised domain: `<your-github-user>.github.io`

     Google needs these before it lets you publish. Any public page you control works. A GitHub Pages repo with a simple `index.html` and `privacy.html` is the easiest option.
   - **Audience**: choose **External** and add your own Google account as a test user.
   - **Data Access**: add these scopes manually:
     ```
     https://www.googleapis.com/auth/photoslibrary.appendonly
     https://www.googleapis.com/auth/photoslibrary.readonly.appcreateddata
     https://www.googleapis.com/auth/photoslibrary.edit.appcreateddata
     ```
4. **Clients → Create OAuth client** → type **Desktop app**. Copy the **Client ID** and **Client secret**.
5. **Audience → Publish app.** The status must say **In production**.
   *If you leave the app in Testing, Google expires the login after 7 days and uploads stop.*

You can ignore the banner saying the app *needs verification*. Verification is only required for apps used by other people. A personal app with fewer than 100 users works without it; you just click through an "unverified app" warning once when signing in.

### 2. Connect rclone to Google Photos (one time)

```sh
rclone config
```

| Prompt | Answer |
|---|---|
| `n/s/q>` | `n` (new remote) |
| `name>` | `gphotos` |
| `Storage>` | `google photos` |
| `client_id>` / `client_secret>` | paste yours |
| `read_only>` | Enter (`false`), so it can upload |
| `Edit advanced config?` | `n` |
| `Use web browser to automatically authenticate?` | `y` |
| `Keep this remote?` | `y` |

A browser opens. Sign in with **the Google account that has your Google Photos**. On "Google hasn't verified this app", click **Advanced → Go to … (unsafe)** and allow access.

Check it works:

```sh
rclone lsd gphotos:
```

You should see `album`, `media`, `upload` and a few other folders.

### 3. Build and install the app

Open `GPhotosPush.xcodeproj` in Xcode and press ⌘R, or build a Release version from Terminal:

```sh
xcodebuild -target GPhotosPush -configuration Release build
ditto -c -k --keepParent build/Release/GPhotosPush.app ~/Desktop/GPhotosPush.zip
```

Unzip and move **GPhotosPush.app** to `/Applications`.

The app is signed locally only ("Sign to Run Locally"). On a Mac other than the one that built it, macOS blocks it on first launch. Allow it with **System Settings → Privacy & Security → Open Anyway**, or:

```sh
xattr -dr com.apple.quarantine /Applications/GPhotosPush.app
```

### 4. First run

The app starts in the **menu bar** (photo stack icon); there is no Dock icon. Click it → **Open window…**

1. **Folders → Add folder…**: choose your top-level photo folders. Each becomes an album; rename it if you like, or untick a folder to skip it.
2. **Google Photos connection**: check the rclone path shows a green tick, then click **Test connection**. You should see `✔ Connection OK`.
3. **Already uploaded**: if these photos are already in Google Photos (e.g. from the old Google Drive backup), pick a date such as **10 Aug 2026** and click **Mark as uploaded…**. Files modified before that date are recorded as done *without uploading*. Skip this step and the app uploads everything.
4. Click **Dry run** (eye icon) to see in the log what would be uploaded.
5. Click **Upload now**.

Optional, for an always-on Mac:

- **Upload automatically every day after …**: runs once a day while the app is open.
- **Launch at login.**

---

## Moving to another Mac (e.g. an always-on Mac mini)

You don't need to repeat the Google setup. Copy these three things:

| What | Where | Why |
|---|---|---|
| `GPhotosPush.app` | `/Applications` | the app |
| `rclone.conf` | `~/.config/rclone/rclone.conf` | Google client ID and login token |
| `.gphotos_push/` | `~/.gphotos_push` | folder list and the record of what was uploaded |

```sh
# on the new Mac
brew install rclone
mkdir -p ~/.config/rclone
# copy rclone.conf into ~/.config/rclone/ and the .gphotos_push folder into ~
```

Or copy straight over the network (turn on *Remote Login* on the target Mac):

```sh
scp -r ~/.gphotos_push ~/.config/rclone/rclone.conf user@mac-mini.local:~/
# then on the mini:
mkdir -p ~/.config/rclone && mv ~/rclone.conf ~/.config/rclone/
```

If your user name differs between the Macs, the folder paths differ too. Remove the folders in the app and add them again.

**Upload from one Mac only.** Each Mac keeps its own record of uploaded files, so uploading from two Macs could send duplicates.

For iCloud Drive folders, turn off *Optimize Mac Storage* on the uploading Mac so photos are always downloaded locally. With it on, the app still works but needs one extra run for files that weren't downloaded yet.

---

## How it works

- For each enabled folder, the app walks all subfolders and collects `.jpg`/`.jpeg` files not yet in its list. Hidden files are skipped.
- Files are uploaded with one rclone call per subfolder:
  ```
  rclone copy <subfolder> gphotos:album/<Album> --files-from-raw <list> --no-check-dest
  ```
  (`gphotos:upload` instead when *Upload to library only* is on.)
  `--no-check-dest` is needed because Google Photos can't compare files by size or date, so the app keeps its own record instead.
- After each successful batch, the files are appended to `~/.gphotos_push/uploaded.tsv` (album, relative path, size). A failed batch is retried on the next run.
- A file that was edited (and so changed size) counts as new and is uploaded again.
- *Only files added or changed in the last N days* filters by the newer of the file's modification and creation date.
- iCloud placeholder files (not downloaded) are requested with `brctl download` and picked up on the next run.

### Data files

All in `~/.gphotos_push/`:

| File | Contents |
|---|---|
| `config.json` | folders and settings |
| `uploaded.tsv` | everything already uploaded (album, relative path, size) |
| `app.log` | log of all runs |

Delete lines from `uploaded.tsv` (or the whole file) to make the app upload those files again.

### Limits of the Google Photos API

- Uploads are always stored at **original quality** and count toward your Google storage. "Storage saver" isn't available through the API.
- Since 31 March 2025, apps can only see photos and albums they created themselves. The app can't check your existing library for duplicates, which is why it keeps its own record.
- Albums are created by the app. Photos added to albums you created yourself in Google Photos aren't visible to it.
- Daily API quotas limit how much can be uploaded per day. A very large first upload may take several days. Just run it again.

---

## Command-line alternative

`scripts/gphotos_push.py` does the same job without the app (Python 3 standard library plus rclone) and uses the same `~/.gphotos_push/uploaded.tsv`, so the two can be used interchangeably. Edit the `SOURCES` block at the top of the script, then:

```sh
python3 scripts/gphotos_push.py --mark-done-before 2026-08-10   # one time
python3 scripts/gphotos_push.py --dry-run
python3 scripts/gphotos_push.py                                  # upload
python3 scripts/gphotos_push.py --days 30                        # only recent files
python3 scripts/gphotos_push.py --library-only                   # no albums
```

---

## Project layout

```
GPhotosPush.xcodeproj/      Xcode project
GPhotosPush/
  GPhotosPushApp.swift      app entry: menu bar extra + main window
  MenuBarView.swift         menu bar popover
  ContentView.swift         main window (folders, options, connection, log)
  AppModel.swift            state, settings, scheduling, launch at login
  UploadEngine.swift        scanning, state file, rclone calls
  Models.swift              settings and folder models, file paths
scripts/gphotos_push.py     command-line version
```

## Troubleshooting

| Problem | Fix |
|---|---|
| Red cross next to the rclone path | `brew install rclone`, then check the path with `which rclone` |
| *Test connection* fails | Run `rclone lsd gphotos:` in Terminal and read the error. If the login expired, run `rclone config reconnect gphotos:` |
| Login expires after about a week | The Google Cloud app is still in **Testing**. Publish it (Audience → Publish app), then `rclone config reconnect gphotos:` |
| A folder path is red | The folder was moved or renamed. Remove it and add it again |
| "N waiting for iCloud" | Files aren't downloaded yet. They upload on the next run, or turn off *Optimize Mac Storage* |
| App won't open on another Mac | `xattr -dr com.apple.quarantine /Applications/GPhotosPush.app` |
