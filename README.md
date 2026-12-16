# Hermes for macOS

A native macOS client for the [Hermes Agent](https://github.com/NousResearch/hermes-agent) dashboard
(`hermes dashboard`) — the same server the [Android client](https://github.com/juev/hermes) talks to.

Swift 6 and SwiftUI. No Catalyst, no Electron, no web view: the protocol is spoken directly over the
dashboard's HTTP and its JSON-RPC socket.

![Hermes for macOS: the chat list on the left, the chat on the right with what the turn did folded into one line](docs/screenshots/window.png)

## Connect

Enter the dashboard address, choose a connection and click **Test Connection**. For example, to reach
`https://hermes.example.org` through a local SOCKS5 proxy, choose **SOCKS5**, enter `127.0.0.1` and
port `1080`. Click **Connect**. If the dashboard requires sign-in, finish it in your browser.
The browser uses its own network settings. Hermes exchanges the code through the selected route
and keeps the tokens in the Keychain.

**System** uses macOS networking. **HTTP** requires a proxy that supports CONNECT. Both HTTP and
SOCKS5 take a host and port without credentials. Hermes uses the same route for the dashboard,
Gateway WebSocket, downloads, push registration and the ntfy stream. If the proxy fails, the request
fails. macOS can bypass a proxy for loopback destinations, so use the server's network address
instead of `localhost`. The proxy itself can run on `localhost`.

Hermes remembers the route per dashboard. Change it in **Settings → Server → Apply and reconnect**.
If you used the former built-in Tailscale or Headscale node, choose a route before reconnecting.
Your saved addresses and Keychain sign-in are still there. An add-server link such as
`org.evsyukov.hermes://add-server?url=https%3A%2F%2Fhermes.example.org` fills in the address and
leaves the connection to you.

## Use Hermes

- **Chats and Cron** have separate lists. Expand a scheduled job to see its runs. Right-click a
  chat to pin, rename, archive or delete it. **Read saved chats** on the connection screen opens
  local copies offline. Hermes keeps history, text drafts and reading positions by server and account.
  Signing out removes that profile's saved chats. Changing servers keeps them.
- **⌘N** opens a draft. Pick a model before the first send. Return sends by default; Shift+Return
  and Option+Return insert a line break. Attach pictures or files up to 25 MB each.
  Click a delivered file for Quick Look. Right-click an answer to copy, share or hear it.
  You can select text within a table cell or across all paragraphs of a quote.
- **Send** also works during a reply. The gateway decides whether to queue the message, steer the
  current turn or redirect it. A correction appears between the text you saw when you pressed
  Send and the rest of the answer. Queued messages stay below the composer until they start.
  If delivery is unknown, check the chat before sending again.
  Hermes does not automatically retry an uncertain send. On older dashboards a picture may have
  to wait in the composer until the preceding message starts.
- **Commands** include `/new`, `/model`, `/stop` and `/restart`. Restart interrupts active runs
  and asks for confirmation. The server handles other slash commands. Adding a file sends the
  line as a regular prompt.
- **Notifications** cover replies outside the visible chat and approval requests. For replies
  from other clients, configure `hermes-push` and an ntfy topic in **Settings → Notifications**.
  The background check can look for new answers while the app runs without a push listener.
- **Manage server** opens gateway controls, models, configuration, secrets, cron jobs, tools,
  integrations, channels, logs and usage. Available actions depend on the dashboard.
- **Settings → General** (⌘,) controls language, appearance, Return, reasoning and tool details,
  and background checks.

## Screenshots

| | |
| --- | --- |
| ![The chat list, grouped by date](docs/screenshots/sessions.png) | ![Search reads as chats](docs/screenshots/search.png) |
| The chat list, grouped by date, pinned chats first. | Search over the dashboard's index: one row per chat. |
| ![An approval from the agent](docs/screenshots/question.png) | ![A file the agent delivered](docs/screenshots/files.png) |
| A command the agent stops before running. | A file the agent delivered, opened with one click. |
| ![The composer](docs/screenshots/composer.png) | ![A table in an answer](docs/screenshots/table.png) |
| The composer, with a file attached. | A table, with its numbers on the right. |
| ![The window in the dark](docs/screenshots/window-dark.png) | |
| The same window in the dark. | |

Every picture is drawn by a test from synthetic data — no address, no chat and no name of a real
dashboard (`HERMES_DOC_SCREENSHOTS=1 swift test --package-path Core --filter DocScreenshots`).

## Requirements

- macOS 15 or later.
- To build: Xcode 27 with the macOS 27 SDK, and XcodeGen (`brew install xcodegen`).

## Install

A release is a disk image in [Releases](../../releases). It is signed with an identity this project
owns and is **not notarized**. For the first launch, use
System Settings → Privacy & Security → *Open Anyway*, or

```sh
xattr -dr com.apple.quarantine /Applications/Hermes.app
```

To build it yourself instead:

```sh
scripts/build.sh  # build/Build/Products/Debug/Hermes.app
```

## Two clients, one server

The clients live in separate repositories and share no source: the Android app is Kotlin and Compose on
Android APIs, this one is Swift and SwiftUI on macOS. What they share is what the server sends and
expects, and that is written down once, in the Android repository:
[docs/protocol.md](https://github.com/juev/hermes/blob/main/docs/protocol.md).

A behaviour learned from the server is described there, in the same piece of work that relies on it, and
not copied into this README.

## Layout

- `Core/` — a Swift package with everything that has nothing to do with a window.
  - `HermesCore` — the routes and frames of the contract, the sign-in, the socket and its reconnects,
    the transcript and its formatting, the push keys and their decryption, the on-disk cache.
  - `HermesUI` — the typography and the views: the transcript, the composer, the question card, the
    search results. SwiftUI only, so a test can draw it with `ImageRenderer`.
  - `hermes-live` — an executable that runs the client's own code against a live dashboard.
- `App/` — the window, connection and chat models, server controls, notifications and Keychain access.
- `project.yml` — the XcodeGen description. `Hermes.xcodeproj` is generated from it and not committed.
- `docs/signing.md` — the identity releases are signed with, and how to make another.

## Checking

Run the package tests before the proxy test: it uses the test bundle and `hermes-live` from that
build. For the shared payloads, place the Android checkout at `../hermes` or set
`HERMES_CONTRACT_FIXTURES` to its `docs/fixtures` directory.

```sh
scripts/test.sh
python3 scripts/test-proxy.py
scripts/build.sh
```

The local Python fixture exercises HTTP CONNECT and SOCKS5 with synthetic credentials, including
push registration, ntfy, a closed proxy and a redirect to loopback.

For a live check, sign in first and pass the address and route explicitly. Replace the example
values with the dashboard and proxy you use. Pass `system` for the system route.

```sh
scripts/smoke.sh https://hermes.example.org http://127.0.0.1:3128
scripts/smoke.sh https://hermes.example.org socks5://127.0.0.1:1080
```

The live check reads the Keychain without prompting. It checks status, chats, archive, search,
history, an available download, the socket ticket, `gateway.ready` and joining a chat.

The typography is checked by rendering the views with `ImageRenderer` into `build/snapshots/`, and the
pictures above are rendered the same way from synthetic data.

## Local data

Pins stay on this Mac. Text drafts survive relaunch; unsent files stay in memory. To restore the
order of a conversation, the profile cache saves accepted corrections, their delivery status and
the text already visible at Send. Deleting the chat removes these records. Reopening a chat
reads the server's history and pending messages. Old temporary copies without an account identifier
are left in place and never imported into another account. Configure push per profile if you used
the old shared subscription.

## License

[MIT](LICENSE).
