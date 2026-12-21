# Earshot

macOS menu-bar read-aloud app: Swift package in `app/`, voice engine in `engine/server.py`.

- **Check:** `make -j3 check` (tests, release build, engine), the same as CI.
- **Where code goes:** logic that needs no app (text, word finding, speeds, transcripts) belongs in `app/Sources/EarshotCore` with tests; `app/Sources/Earshot` holds the app.
- **Trying it out:** a second copy (`open -gn app/build/Earshot.app --args <flag>`) is always muted. Flags are in `AppDelegate.handleDebugArguments`; results go to `~/Library/Logs/Earshot/earshot.log`. It shares the real app's settings, so a test must never change them.
  - `--finder-test` highlight finder and tables, `--ramp-test` gradual speed, `--one-line-test` earbuds that open slowly.
  - `--settings-shot=<page>|<file.png>` and `--menu-shot=<file.png>` draw the screens off screen.
  - `--media-keys-test` presses real media keys: only when Earshot is the "now playing" app, or they reach another one.
- **Installing:** only while nothing is being read. Sign with the usual certificate (`SIGN_IDENTITY`), or macOS drops the permissions.
