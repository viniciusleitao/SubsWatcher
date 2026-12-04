<img src="Resources/IconSource/AppIcon-preview.png" width="128" alt="SubsWatcher icon">

# SubsWatcher

A small Mac menu bar app that finds subtitles for your videos. Pick the folders you want watched. When a new video lands in one of them, SubsWatcher downloads a matching subtitle from [OpenSubtitles](https://www.opensubtitles.com) and saves it next to the video as an `.srt` file.

- Matches subtitles by file hash first, so they line up with your exact release.
- Waits for downloads and copies to finish before it looks.
- Keeps trying for a while when a subtitle is not out yet. New releases often get subtitles a day or two later.
- Supports 30 languages. You pick which ones you want.
- Can open at login and notify you when a subtitle is found.

<img src="docs/settings.png" width="420" alt="SubsWatcher Settings window with two watched folders and three subtitle languages">

Requires macOS 14 or later. Runs on Apple silicon and Intel Macs.

## Install

1. Download the latest `SubsWatcher-x.y.zip` from [Releases](https://github.com/viniciusleitao/SubsWatcher/releases).
2. Unzip it and move **SubsWatcher.app** to your Applications folder.
3. Open it. macOS will say it can't check the app for malware. That is expected, because the app is not notarized by Apple. Click **Done**.
4. Open **System Settings > Privacy & Security**. Scroll down and click **Open Anyway** next to the SubsWatcher message. Confirm with your password.

You only need to do this once. After that SubsWatcher opens like any other app.

## Set up

SubsWatcher uses your own free OpenSubtitles account.

1. Create an account at [opensubtitles.com](https://www.opensubtitles.com).
2. Go to [API consumers](https://www.opensubtitles.com/consumers) and create a new consumer to get an API key.
3. Click the SubsWatcher icon in the menu bar and open **Settings**.
4. In **Account**, paste your API key. Your username and password are optional, but logging in gives you more downloads per day.
5. In **General**, add the folders you want watched and choose your languages.

Your key and password are stored in the macOS Keychain. They are only ever sent to OpenSubtitles.

## Build from source

You need Xcode or the Xcode Command Line Tools. This builds the app and copies it to `/Applications`.

```bash
SIGN_IDENTITY=- ./scripts/build-app.sh --install
```

## License

[MIT](LICENSE)
