# Earshot

macOS menu-bar read-aloud app: Swift package in `app/`, voice engine in `engine/server.py`.

- **Check:** `make -j3 check` (tests, release build, engine), the same as CI.
- **Where code goes:** logic that needs no app (text, word finding, speeds, transcripts) belongs in `app/Sources/EarshotCore` with tests; `app/Sources/Earshot` holds the app.
- **Trying it out:** `app/scripts/bundle.sh test` makes `app/build/test/Earshot.app`, the only build with the test commands (`#if TEST_COMMANDS`). Run it as a second copy (`open -gn app/build/test/Earshot.app --args <flag>`), always muted. Flags are in `AppDelegate.handleDebugArguments`; results go to `~/Library/Logs/Earshot/earshot.log`. It reads the real app's settings but never saves any.
  - Any program could use those commands to read other apps' windows: never install that build, and run `app/scripts/bundle.sh clean-test` when done.
  - Words from the screen, titles and names go in the log only through `Log.quote` (lengths, unless "Keep pieces of what's read in the log" is on; always on in a test build).
  - `--finder-test` highlight finder and tables, `--ramp-test[=full|=changes]` gradual speed, `--one-line-test` earbuds that open slowly.
  - `--settings-shot=<page>|<file.png>` and `--menu-shot=<file.png>` draw the screens off screen.
  - `--margin-test=Claude` taps beside the text (reads nothing aloud), `--duck-test=3` other audio that is slow to turn down (`=0` sets it up for real, at full volume).
  - `--talk-test=say:a.wav|until:speaking|say:b.wav|until:listening|wait:2|end` a whole voice conversation, muted, with 16 kHz mono files for the microphone and the real Claude (uses the plan); `untilnews` waits for a task's answer, `do:summarize` performs any action, `chat:<folder>` (first) sends to a stand-in page in Chrome for Testing, never to a real chat (records and transcripts in that folder), `typeyes` answers the window that needs Return held down, `projects:<folder>` (first) opens real sessions in the folders in there and nowhere else, `untilask` waits for a question, `untilown` for such a session's answer, `begin` starts the next conversation, `mic` and `finish` press Mic off and End, `untiloff` and `untilcard` wait, `card:read|talk|close` presses the first card, `open` opens the last session (a test copy only logs it), `keep:<folder>` keeps the conversation's words there (a test keeps none otherwise), `speakers` as a step makes it listen only between sentences. `--talk-shot=<folder>` draws its pill. `--chat-look` says which Claude chat it would send to, and writes nothing.
  - `--media-keys-test` presses real media keys: only when Earshot is the "now playing" app, or they reach another one.
- **Installing:** only while nothing is being read. Sign with the usual certificate (`SIGN_IDENTITY`), or macOS drops the permissions.
