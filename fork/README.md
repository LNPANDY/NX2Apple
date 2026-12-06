# How this fork works

NX2Apple Online is NX2Apple with online play (rooms and friends over P2P with no account, and Nextendo Network for the games that need an online server), a different name and update source, so it installs next to NX2Apple, and the automation that keeps it in step with NX2Apple. Everything that is only the fork's lives in new files where it can. The few lines it has to change in NX2Apple's own files are written as rules.

## The rules

`fork/rewrite.py` lists every change this fork makes to a file NX2Apple owns: the update repository, the engine download address, the public key that checks the engine manifest, the bundle identifier and name, the version, the patch series, the top of AGENTS.md. Whole files the fork owns instead of upstream's are copied over upstream's, so a change NX2Apple makes to its own does not reach the fork's: the night app icon (`fork/icon/`) and the READMEs, one per language the app speaks (`fork/readme/`, English first, the others translated from it). A README NX2Apple deletes stays, and one it adds in a language the fork has is the fork's. `CONTRIBUTING.md` is the fork's too (`fork/CONTRIBUTING.md`), and the translations of NX2Apple's are not shipped: a file the fork drops stays dropped when NX2Apple edits it. Each rule says what upstream has and what the fork wants. Where NX2Apple's own texts (`frontend/l10n`, every language) name the app, `fork_texts` puts the fork's name in, and the iPhone shell's code that names those texts by their English follows (`NamedLiterals`), so a new upstream string that says NX2Apple reads NX2Apple Online without a rule of its own. Text that means NX2Apple itself lives in the fork's files (the READMEs, the issue forms, `fork/l10n`).

```sh
python3 fork/rewrite.py apply    # turn upstream's text into the fork's (a no-op when it is already there)
python3 fork/rewrite.py check    # fails when a file still has upstream's text or a rule no longer matches
python3 fork/rewrite.py version  # the fork's version
```

A change to one of these values is a change to `fork/fork.json` or to a rule, followed by `apply`. Before a change to the strings (`fork/l10n`), the rules, the patch queue goes in, run `fork/precheck.sh`: the checks that run on Linux in seconds (rules, the fork's tests, the shell's string catalogs, the Qt front end's key tests, dashes and semicolons in strings, words left in English, the patch queue, the p2p crate's tests), which the macOS jobs would otherwise fail on much later. Never edit the rewritten lines by hand, the next sync would put the rule's text back. `python3 -m unittest discover -s fork/tests` tests the rules and the sync.

## The daily sync

`.github/workflows/fork-sync.yml` runs every day after NX2Apple's nightly engine sync, and by hand from the Actions tab.

1. It merges NX2Apple's `main` (`fork/sync.py merge`). A conflict in a file the rules cover is settled by taking NX2Apple's side and applying the rules again. A conflict anywhere else, a ruled file NX2Apple deleted, or a rule that no longer matches stops the run.
3. It checks the rules and the patch queue (`tools/engine.py check`, which applies NX2Apple's patches and this fork's on top of the pinned nxnative commit), then runs NX2Apple's `tests.yml` and the fork's `fork-checks.yml` on the merge and puts the merge on `main` when it is green. It then disables every workflow that `fork/fork.json` does not list. NX2Apple's own project automation (issue triage, labels for its board, the stack reruns, its nightly bump of the nxnative pin, its Pages site, the Windows build) needs its secrets or belongs to NX2Apple, so it does not run here. A workflow NX2Apple adds later is off until it is added to the list.
3. It publishes `main`'s engine to the `engine-experimental` pre-release, signed with this fork's key, once a `tests.yml` run is green on a commit with the same pin and patches (it waits for one that is running). Without one it publishes nothing and the next sync does.
4. When NX2Apple has published a final release that this fork has not followed yet and `main` is at its version, or when the run is started with `release: rc`, it tags a release candidate on the merge it tests, the moment its tests start. With nothing to merge it tests `main` as it is, the same way: a release always has `tests.yml` and `fork-checks.yml` green on exactly its tree. `build-mac-app.yml` builds it next to them as a draft, and the run publishes the draft when the tests and the build are both green, or deletes it and its tag when they are not. What lands on `main` meanwhile is not in the candidate. A final release is then tagged on the same commit and ships the candidate's files. When `main` has already moved past that version (NX2Apple bumped it the day it released), the run stops and says so. Either release the fork's build of it by hand (a branch at NX2Apple's tag with the fork's commits on it, tagged `v<version>.1-rc1`, published with `gh release edit v<version>.1-rc1 --draft=false` once its build is green, then `v<version>.1` on the same commit), or add NX2Apple's tag to `skipped_releases` in `fork/fork.json` to let it go. The next green run closes the issue.

The pushes (the merge, the tags) use a token of the GitHub App `nx2apple-online-sync`, from the variable `NX2A_SYNC_APP_ID` and the secret `NX2A_SYNC_APP_KEY`. The workflow's own token may not push a commit that changes a workflow, and NX2Apple's merges often do, and its pushes start no workflow. The App's token needs Contents and Workflows (read and write) on this repository and nothing else.

When a step fails it opens one issue titled "Fork sync needs a look" (or comments on the open one) with the run link, the failed steps and the files or rules that stopped the merge, and the next green run closes it. It also posts a one-line notice to the ntfy topic in the repository secret `NTFY_URL`, linking the issue. Fix it in a pull request: resolve the conflict by merging NX2Apple's `main` into a branch, or update the rule that no longer matches, or refresh the fork's patch (below).

The fork follows NX2Apple's nxnative pin and does not move it on its own, so the engine is always NX2Apple's engine plus this fork's patch.

## Versions and releases

The fork's version is NX2Apple's `appVersion` plus a fourth number, the `revision` in `fork/fork.json` (1.5.4.1 is the fork's build of NX2Apple 1.5.4). The app treats only digits and dots as a release version, and the tag `v1.5.4.1` never clashes with NX2Apple's `v1.5.4`. A new NX2Apple version starts the revision at 1 again. For a release of the fork between NX2Apple releases, raise the revision in a pull request and run the sync with `release` set to `rc` or `final`.

Releases are built and signed the way NX2Apple builds them (RELEASING.md): the app is signed ad hoc in CI, an IPA is signed on the player's Mac, and `latest.json` is signed with the Ed25519 key in the secret `ENGINE_SIGNING_KEY`. Its public half is `frontend/engine-signing.pub` and the key in `EngineManifest.swift`. No Apple certificate is involved.

The app's bundle identifier is `io.github.lumysia.nx2apple-online` and the zip holds `NX2Apple Online.app`, so it installs beside NX2Apple and keeps its own settings. Both apps share the game library, the saves and the engine store under Application Support, which keeps engines apart by their `engine_id`. The iPhone and iPad app the launchers build is the fork's own too, `io.github.lumysia.nx2apple-online.shell`, so it installs beside NX2Apple's shell on the same device. On the Mac its folder (shell.json, the frameworks' mirror) is `~/Library/Application Support/io.github.lumysia.nx2apple-online/shell`, on Windows `shell-online` in the launcher's state folder, apart from NX2Apple's.

## Online play

The fork's own layer, internet play and friends with no account or server of ours, is described in [p2p.md](p2p.md). Friends, rooms and the connections under them are [Burrow](https://github.com/Lumysia/burrow), a library of its own: `fork/burrow.sh` fetches it into `burrow/` at the tag and commit `fork/fork.json` pins (`burrow`), checks that the tag still names that commit, and builds it. A change to Burrow is made there and released as a tag, then the pin moves here. Nextendo Network stays for the games that need an official-style game server.

The online part is one patch in the engine queue, `patches/9000-nextendo-online.patch`, and the sign-in in the launcher and the iPhone shell. The client ID of the fork's Nextendo application comes from the repository variable `NEXTENDO_CLIENT_ID` when CI builds the app.

nxnative itself keeps Nextendo out of its main branch (seedds/nxnative#951, #2589, #3257) but carries the generic parts every online game needs: real sockets, name resolution and TLS behind `DM_NETWORK=online`, the game's own errno, both `addrinfo` layouts, six cores on Switch 2 and the address of the default route. The patch adds only what is specific to Nextendo. It starts from [MJC626/nxnative-nextendo-online](https://github.com/MJC626/nxnative-nextendo-online) (MIT), the smallest of the three published integrations and the one tested on an iPad with Mario Kart World 1.8.0, whose own plan was to move onto `DM_NETWORK=online` and keep only these parts. The closed seedds/nxnative#3257 by @cyril94440 (Super Mario Party Jamboree on a Mac) and NX Port Studio by @RobiiAragon (Splatoon 3, with signed game adapters) were read for what each game needed. They are larger because they also carry the socket layer that nxnative has since taken in.

### The Nextendo session

One session per app (`NextendoSession.shared`): the Mac launcher, the games it starts and the iPhone shell all go through it. A game that starts asks it for an environment: its room's while a room is open, nothing when online play is off for the game, else `DM_NEXTENDO=1` with a game token and the server's network configuration. A start waits a few seconds for Nextendo at most and then starts offline, saying why. The request goes on and serves the next start.

Only the refresh token is kept between launches, and no token is ever logged. On the Mac it is a file only the user can read (0600 in a 0700 folder): the app is signed ad hoc, so a keychain item would ask for the password after every update. On iPhone and iPad it is a keychain item of this device only. Nextendo hands out a new refresh token with each access token and takes the old one back, so the session renews one at a time: two renewals at once would sign the player out.

The app's folder for these files is `Application Support/<bundle identifier>` on the Mac and the app's Documents on iPhone and iPad.

### Another server

Nextendo Network is the default server, not the only one. A server that speaks Nextendo's API (the OAuth sign-in, `nex-token`, `developers/network-config`, `online-status`) takes its place with one file, `online-server.json`, in `~/Library/Application Support/io.github.lumysia.nx2apple-online/` on the Mac or in the app's folder in the Files app on iPhone and iPad:

```json
{"name": "My server", "api": "https://online.example/api", "client_id": "the app's client ID on that server"}
```

The same file with Nextendo Network's address (`https://nextendo.network/api`) and a `client_id` signs in through a Nextendo application of your own instead of the fork's. The launcher has no field for it. The game servers, the NAT server and the certificate authority come from that server's `network-config`, so nothing else changes. Only name a server you trust: the games trust the certificate authority it hands out, and the address must be https (http only to this Mac or device). Without the file the app uses Nextendo Network. With one that does not read it uses Nextendo Network too and says so. Each server has its own sign-in: a server never sees another one's tokens. The launcher's Client ID field still wins over the file's.

The same file names the relays rooms and friends connect through when two devices cannot reach each other directly: `"relays": ["https://relay.example"]` for relays of your own (iroh's relay server), `"relays": []` for direct connections only. Without it they are n0's public relays. A file with only `relays` leaves the Nextendo server as it is. The app reads it when the online features start.

## Upstream's code

The fork changes NX2Apple's and nxnative's code only for its own features. A small problem upstream is left for upstream to fix, unless upstream clearly will not, so the fork's rules stay few and seldom collide with upstream's work. A fix that would clearly pay off for the fork is offered upstream as a pull request instead of being carried here.

## Windows

The fork ships the Windows launcher too (`frontend-qt`, built by `build-qt.yml` into `NX2Apple-windows-x64.zip`). A PC runs no games: it builds the iPhone and iPad app, and that app is the fork's shell with rooms and friends, so a player on Windows plays online from the iPhone. The PC side has nothing online. `build-qt.yml` builds the shell template on a Mac runner after `p2p/apple.sh`, and the template and the export keep `Frameworks/NXP2PFFI.framework`, the p2p library the shell links. Its rules give the launcher the fork's name, update source, repository and icon (`fork/icon/windows`). On a release candidate it makes a draft as `build-mac-app.yml` does, and the sync publishes the candidate only when both builds are green.
