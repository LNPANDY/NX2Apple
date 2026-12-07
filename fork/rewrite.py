#!/usr/bin/env python3
"""The fork's edits to files NX2Apple owns, kept as rules instead of as hand edits.

Every rule names a file, the text upstream has and the text this fork wants. `apply` turns upstream's text into ours and is
a no-op on a file that already has ours, so it can run after every merge. `check` fails when a file still has upstream's
text or when a rule matches neither text (upstream rewrote the line: the rule needs a look). The daily sync resolves a
merge conflict in a file these rules cover by taking upstream's side and applying the rules again (fork/sync.py).

  python3 fork/rewrite.py apply [PATH...]
  python3 fork/rewrite.py check
  python3 fork/rewrite.py files
  python3 fork/rewrite.py version            the fork's version, upstream's appVersion plus the revision in fork.json
  python3 fork/rewrite.py upstream-version   upstream's appVersion as the tree has it
"""
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
UPSTREAM_BUNDLE = 'org.nxnative.NSPortBuilder'
UPSTREAM_KEY = 'PVCqIahW5HtyZPq76zTSFBa+lK2bB2dKWScyb/4R3tY='
APP_VERSION_FILE = 'frontend/Sources/NXModel/AppUpdateStore.swift'
APP_VERSION = re.compile(r'(static let appVersion = ")(\d+\.\d+\.\d+)(?:\.\d+)?(")')


class Stale(Exception):
    pass


class Replace:
    def __init__(self, path, old, new, every=False):
        self.path, self.old, self.new, self.every = path, old, new, every

    def apply(self, text):
        if self.old in self.new and self.new in text:
            return text
        n = text.count(self.old)
        if n == 0:
            if self.new in text:
                return text
            raise Stale(f'{self.path}: neither the upstream text nor ours is there: {self.old!r}')
        if n > 1 and not self.every:
            raise Stale(f'{self.path}: the upstream text is there {n} times, the rule expects one: {self.old!r}')
        return text.replace(self.old, self.new)


class Version:
    path = APP_VERSION_FILE

    def __init__(self, revision):
        self.revision = revision

    def apply(self, text):
        if not APP_VERSION.search(text):
            raise Stale(f'{self.path}: no appVersion line')
        return APP_VERSION.sub(lambda m: f'{m.group(1)}{m.group(2)}.{self.revision}{m.group(3)}', text, count=1)


class QtVersion:
    path = 'frontend-qt/nspb_qt/app_update.py'
    LINE = re.compile(r"^(APP_VERSION = ')(\d+\.\d+\.\d+)(?:\.\d+)?(')", re.M)

    def __init__(self, revision):
        self.revision = revision

    def apply(self, text):
        if not self.LINE.search(text):
            raise Stale(f'{self.path}: no APP_VERSION line')
        return self.LINE.sub(lambda m: f'{m.group(1)}{m.group(2)}.{self.revision}{m.group(3)}', text, count=1)


class SeriesTail:
    path = 'patches/series'

    def __init__(self, patches):
        self.patches = patches

    def apply(self, text):
        lines = [l for l in text.splitlines() if l.strip() not in self.patches]
        return '\n'.join(lines + self.patches) + '\n'


class Rows:

    def __init__(self, path, source):
        self.path, self.source = path, source

    def apply(self, text):
        ours = [l for l in (ROOT / self.source).read_text(encoding='utf-8').splitlines() if l.strip()]
        keys = {l.split('\t', 1)[0] for l in ours}
        kept = [l for l in text.splitlines() if l.split('\t', 1)[0] not in keys]
        return '\n'.join(kept + ours) + '\n'


class Copy:

    def __init__(self, path, source):
        self.path, self.source = path, source

    def apply_bytes(self, data):
        return (ROOT / self.source).read_bytes()


class Gone:

    def __init__(self, path):
        self.path = path


class Texts:

    def __init__(self, code):
        self.code, self.path = code, f'frontend/l10n/{code}.json'

    def apply(self, text):
        return dump_texts(fork_texts(self.code, json.loads(text)))


class ShellCatalog:

    def __init__(self, target):
        self.target, self.path = target, f'frontend-ios/Sources/{target}/Resources/Localizable.xcstrings'

    def apply(self, text):
        sys.path.insert(0, str(ROOT / 'tools'))
        import l10n_shell_catalogs as catalogs
        languages = {f.stem: {k: v for k, v in fork_texts(f.stem, json.loads(f.read_text(encoding='utf-8'))).items() if k != '_language'}
                     for f in sorted((ROOT / 'frontend/l10n').glob('*.json'))}
        try:
            return catalogs.render(catalogs.build(languages, catalogs.prefixes(self.target)))
        except SystemExit as e:
            raise Stale(f'{self.path}: {e}')

FORK_TEXTS = ('nextendo.', 'ios.ui.nextendo.')

APP_WORD = re.compile(r'(?<![A-Za-z0-9])NX2Apple(?![A-Za-z0-9-]| Online)')


def our_name(text):
    return APP_WORD.sub(load()['app_name'], text)


class NamedLiterals:
    LITERAL = re.compile(r'((?:ShellStrings\.text|hostText)\(")((?:[^"\\]|\\.)*)(")')

    def __init__(self, path):
        self.path = path

    def apply(self, text):
        return self.LITERAL.sub(lambda m: m.group(1) + our_name(m.group(2)) + m.group(3), text)


def named_literal_files():
    files = []
    for base in ('frontend-ios/Sources', 'frontend-ios/Tests'):
        for f in sorted((ROOT / base).rglob('*.swift')):
            if f.name != 'LauncherTests.swift' and NamedLiterals.LITERAL.search(f.read_text(encoding='utf-8')) and \
                    any(APP_WORD.search(m.group(2)) or 'NX2Apple Online' in m.group(2) for m in NamedLiterals.LITERAL.finditer(f.read_text(encoding='utf-8'))):
                files.append(f.relative_to(ROOT).as_posix())
    return files


def fork_texts(code, texts):
    ours = ROOT / f'fork/l10n/{code}.json'
    texts = {k: our_name(v) if isinstance(v, str) and not k.startswith('_') else v for k, v in texts.items()}
    if not ours.is_file():
        return texts
    kept = {k: v for k, v in texts.items() if not k.startswith(FORK_TEXTS)}
    return {**kept, **json.loads(ours.read_text(encoding='utf-8'))}


def dump_texts(texts):
    return json.dumps(texts, indent=2, ensure_ascii=False, sort_keys=True) + '\n'


def r(path, old, new, every=False):
    return Replace(path, old, new, every)

UPSTREAM_SHELL_ID = 'org.nxnative.shell'
UPSTREAM_SHELL_ROOT = '/Library/Application Support/NX2Apple/shell'
TESTS_NAMING_THE_SHELL = [
    'frontend/Tests/NX2AppleTests/BuildRecorderTests.swift',
    'frontend/Tests/NX2AppleTests/DeviceFrameworkLibraryTests.swift',
    'frontend/Tests/NX2AppleTests/GameDeletionTests.swift',
    'frontend/Tests/NX2AppleTests/MultiEngineLibraryTests.swift',
    'frontend/Tests/NX2AppleTests/ShellExportCaptureTests.swift',
    'frontend/Tests/NX2AppleTests/ShellExportTests.swift',
    'frontend/Tests/NX2AppleTests/ShellInstallTests.swift',
    'frontend/Tests/NX2AppleTests/ShellReceiptResignTests.swift',
    'frontend/Tests/NX2AppleTests/SignatureTests.swift',
    'frontend/Tests/NX2AppleTests/SingleGameTeamBundleIDTests.swift',
    'frontend/Tests/NXCoreTests/AmiiboLibraryTests.swift',
    'frontend/Tests/NXCoreTests/DeviceFrameworkSyncTests.swift',
    'frontend/Tests/NXCoreTests/DeviceToolsRunnerTests.swift',
    'frontend/Tests/NXCoreTests/ShellRootMigrationTests.swift',
    'frontend/Tests/NXCoreTests/ShellRootMoveTests.swift',
    'frontend/Tests/NXModelTests/BuildStoreTests.swift',
    'frontend/Tests/NXModelTests/DeviceStoreFrameworksTests.swift',
    'frontend/Tests/NXModelTests/FrameworkExportBannerTests.swift',
    'frontend/Tests/NXModelTests/TransferModeAndDraftIsolationTests.swift',
    'frontend-qt/tests/test_amiibo.py',
    'frontend-qt/tests/test_batch_refresh_and_img_guide.py',
    'frontend-qt/tests/test_build_failure_hints.py',
    'frontend-qt/tests/test_pr_b2_regressions.py',
    'frontend-qt/tests/test_swift_parity.py',
    'frontend-qt/tests/test_win_shell_export.py',
]
TESTS_NAMING_THE_SHELL_ROOT = [
    'frontend/Tests/NX2AppleTests/ShellInstallTests.swift',
    'frontend/Tests/NXModelTests/FastRefreshStoreTests.swift',
    'frontend/Tests/NXModelTests/BuildStoreProcessAndStopTests.swift',
    'frontend/Tests/NXModelTests/BuildStoreTests.swift',
    'frontend/Tests/NXCoreTests/ShellRootMoveTests.swift',
    'frontend/Tests/NXCoreTests/PreflightAndProgressCoreTests.swift',
    'frontend/Tests/NXCoreTests/ShellRootMigrationTests.swift',
]
TESTS_NAMING_THE_REPOSITORY = [
    'frontend/Tests/NX2AppleTests/EngineUpdaterTests.swift',
    'frontend/Tests/NX2AppleTests/ReleaseNotesTests.swift',
    'frontend/Tests/NXCoreTests/UninstallTests.swift',
    'frontend/Tests/NXModelTests/EngineSyncStoreTests.swift',
    'tools/tests/test_release_manifest.py',
]
ZIP_STEP = 'ditto -c -k --keepParent "$APP" NX2Apple-macOS-arm64.zip'
P2P_CACHE = ('      - name: Burrow\'s cache\n'
             '{cond}'
             '        uses: actions/cache@v5\n'
             '        with:\n'
             '          path: |\n'
             '            ~/.cargo/registry\n'
             '            burrow/target\n'
             "          key: burrow-{profile}-${{{{ runner.os }}}}-${{{{ hashFiles('fork/fork.json') }}}}\n")
P2P_STEP = (P2P_CACHE.format(profile='release', cond="        if: ${{ !startsWith(github.ref, 'refs/tags/') }}\n")
            + '      - name: Burrow (fork/burrow.sh)\n        run: fork/burrow.sh\n')
P2P_STEP_CI = (P2P_CACHE.format(profile='ci', cond='')
               + '      - name: Burrow (fork/burrow.sh)\n        env:\n          BURROW_PROFILE: ci\n        run: fork/burrow.sh\n')
P2P_FRAMEWORK = ('          mkdir -p "{app}/Contents/Frameworks" && ditto {build}/release/BurrowFFI.framework "{app}/Contents/Frameworks/BurrowFFI.framework"'
                 ' && install_name_tool -add_rpath @executable_path/../Frameworks "{app}/Contents/MacOS/NSPortBuilder"\n')
SYNC_PUSH_SKIP = "    if: github.actor != 'nx2apple-online-sync[bot]' || github.ref != 'refs/heads/main'\n"
QUESTIONS = """  - name: Questions and ideas
    url: {github}/discussions
    about: Ask how something works in Q&A, or suggest and talk over an idea in Ideas. Bugs stay as issues, with the forms here.
"""
FORK_QUESTIONS = """  - name: Questions about online play and Nextendo accounts
    url: https://discord.gg/XPfeCMwnzQ
    about: Nextendo Network's community answers questions about accounts, servers and the games that play online.
  - name: Questions and ideas about NX2Apple
    url: {github}/discussions
    about: NX2Apple's discussions, for how the launcher works and ideas for it. This fork has no discussions of its own.
"""
ALSO_UPSTREAM = """  - type: dropdown
    id: upstream
    attributes:
      label: Does it happen in plain NX2Apple too?
      description: NX2Apple Online is NX2Apple with online play. A problem plain NX2Apple has too is fixed there, report it at {github}/issues.
      options:
        - Only in NX2Apple Online
        - I have not tried plain NX2Apple
    validations:
      required: true
"""
AGENTS_FIRST = '\n\n- **Install the git hooks first.**'
AGENTS_QUICK = "- **The fork's quick checks.** Before a change to `fork/l10n`, `fork/rewrite.py` or `patches/` goes into a PR, run `fork/precheck.sh` (Linux, seconds). A string nothing uses, a semicolon or a word left in English fails the macOS jobs much later otherwise. The friends and rooms library is Burrow (Lumysia/burrow), which `fork/burrow.sh` fetches into `burrow/` at the tag `fork/fork.json` pins and builds: change it there, then move the pin.\n" + "- **No comments in the fork's code** (`fork/`, `nextendo/`, `frontend/Sources/NXOnline`, the iPhone shell's `Nextendo*` files, `fork-sync.yml` and `fork-checks.yml`). Names and structure explain it. Keep one only when the code cannot be understood without it, or a file header must carry it (licence, tool directive, shebang). Never add a comment that restates a line, narrates a change or describes the setup. What a reader needs beyond the code goes in `fork/README.md` or `fork/p2p.md`. Upstream's files keep their own style.\n"
AGENTS_FORK = ('- **This repository is a fork.** It is {repo}, NX2Apple ({upstream}) with online play. Read [fork/README.md](fork/README.md) '
               'first. A change to a line of a file upstream owns is a rule in `fork/rewrite.py`, never a hand edit. The `Fork sync` workflow '
               'merges upstream every day and pushes `main` itself: "never push main" below is for people and agents, not for it.\n')


def load(root=ROOT):
    return json.loads((root / 'fork/fork.json').read_text(encoding='utf-8'))


def rules(fork):
    upstream, repo, app, bundle, key = fork['upstream'], fork['repository'], fork['app_name'], fork['bundle_id'], fork['public_key']
    github, ours = f'https://github.com/{upstream}', f'https://github.com/{repo}'
    shell_id, shell_root = f'{bundle}.shell', f'/Library/Application Support/{bundle}/shell'
    return [
        Version(fork['revision']),
        QtVersion(fork['revision']),
        r('frontend/Sources/NXCore/ReleaseSource.swift', f'init(repository: String = "{upstream}")', f'init(repository: String = "{repo}")'),
        r('frontend/Sources/NXCore/ReleaseNotes.swift', f'static let repository = "{upstream}"', f'static let repository = "{repo}"'),
        r('frontend/Sources/NXCore/EngineUpdater.swift', f'"{github}/releases/download/"', f'"{ours}/releases/download/"'),
        r('frontend/Sources/NXCore/EngineManifest.swift', f'static let publicKey = "{UPSTREAM_KEY}"', f'static let publicKey = "{key}"'),
        r('frontend/engine-signing.pub', f'\n{UPSTREAM_KEY}\n', f'\n{key}\n'),
        r('frontend/Sources/NXModel/RepoStore.swift', f'"{github}.git"', f'"{ours}.git"'),
        r('frontend/Sources/NXLauncher/ToolsCard.swift', f'Link("github.com/{upstream}"', f'Link("github.com/{repo}"'),
        r('frontend/Sources/NXLauncher/UpdateSheet.swift', f'"{github}/releases/tag/', f'"{ours}/releases/tag/', every=True),
        r('frontend/Sources/NXCore/Uninstall.swift', f'origin.contains("{upstream}")', f'origin.contains("{repo}")'),
        r('frontend-ios/Shell/App/ShellApp.swift', f'"{github}/releases"', f'"{ours}/releases"'),
        r('.github/workflows/build-mac-app.yml', f"static let publicKey = \"{UPSTREAM_KEY[:23]}'", f"static let publicKey = \"{key[:23]}'"),
        r('.github/workflows/build-mac-app.yml', f'<key>CFBundleIdentifier</key><string>{UPSTREAM_BUNDLE}</string>',
          f'<key>CFBundleIdentifier</key><string>{bundle}</string>'),
        r('.github/workflows/build-mac-app.yml', '<key>CFBundleName</key><string>NX2Apple</string>', f'<key>CFBundleName</key><string>{app}</string>'),
        r('.github/workflows/build-mac-app.yml', '<key>CFBundleDisplayName</key><string>NX2Apple</string>', f'<key>CFBundleDisplayName</key><string>{app}</string>'),
        r('.github/workflows/build-mac-app.yml', ZIP_STEP,
          f'rm -rf fork-zip && mkdir fork-zip && ditto "$APP" "fork-zip/{app}.app" && (cd fork-zip && ditto -c -k --keepParent "{app}.app" ../NX2Apple-macOS-arm64.zip)'),
        r('.github/workflows/build-mac-app.yml', '--title "NX2Apple $VERSION release candidate $RC"', f'--title "{app} $VERSION release candidate $RC"', every=True),
        r('.github/workflows/build-mac-app.yml', '"Release candidate $RC of NX2Apple $VERSION.', f'"Release candidate $RC of {app} $VERSION.'),
        r('.github/workflows/build-mac-app.yml', 'notes="NX2Apple $GITHUB_REF_NAME"', f'notes="{app} $GITHUB_REF_NAME"'),
        r('frontend-ios/Sources/ShellDemo/HostDemo.swift', f'"{github}/releases"', f'"{ours}/releases"'),
        r('frontend-qt/nspb_qt/app_update.py', f"'https://api.github.com/repos/{upstream}/releases/latest'", f"'https://api.github.com/repos/{repo}/releases/latest'"),
        r('frontend-qt/nspb_qt/app_update.py', f"'{github}/releases/latest'", f"'{ours}/releases'"),
        r('frontend-qt/nspb_qt/model.py', f"REPO_URL = '{github}.git'", f"REPO_URL = '{ours}.git'"),
        r('frontend-qt/nspb_qt/ui.py', f"url = '{github}'", f"url = '{ours}'"),
        r('frontend-qt/nspb_qt/ui.py', "self.title_label = QLabel('NX2Apple')", f"self.title_label = QLabel('{app}')"),
        r('frontend-qt/nspb_qt/ui.py', "self.setWindowTitle(f'NX2Apple v{APP_VERSION}')", f"self.setWindowTitle(f'{app} v{{APP_VERSION}}')"),
        r('frontend-qt/nspb_qt/__main__.py', "app.setApplicationDisplayName('NX2Apple')", f"app.setApplicationDisplayName('{app}')"),
        Copy('frontend-qt/nspb_qt/assets/app_icon.png', 'fork/icon/windows/app_icon.png'),
        Copy('frontend-qt/nspb_qt/assets/app_icon.ico', 'fork/icon/windows/app_icon.ico'),
        r('tools/build_shell_template.py', "        shutil.rmtree(built / 'Frameworks', ignore_errors=True)\n",
          "        for fw in (built / 'Frameworks').glob('*'):\n"
          "            if fw.name != 'BurrowFFI.framework':\n"
          "                shutil.rmtree(fw, ignore_errors=True)\n"),
        r('frontend-qt/nspb_qt/win/shell_export.py', "        shutil.rmtree(staged_app / 'Frameworks', ignore_errors=True)\n",
          "        for fw in (staged_app / 'Frameworks').glob('*'):\n"
          "            if fw.name != 'BurrowFFI.framework':\n"
          "                shutil.rmtree(fw, ignore_errors=True)\n"),
        r('frontend-qt/nspb_qt/win/shell_export.py', "        executables = [f'Payload/{APP_NAME}/{SCHEME}']\n",
          "        executables = [f'Payload/{APP_NAME}/{SCHEME}']\n"
          "        if (staged_app / 'Frameworks' / 'BurrowFFI.framework' / 'BurrowFFI').is_file():\n"
          "            executables.append(f'Payload/{APP_NAME}/Frameworks/BurrowFFI.framework/BurrowFFI')\n"),
        r('.github/workflows/build-qt.yml', "          command -v xcodegen || brew install xcodegen\n          python3 tools/engine.py -q sync\n",
          "          command -v xcodegen || brew install xcodegen\n          python3 tools/engine.py -q sync\n"
          "          fork/burrow.sh\n"
          "          test -d burrow/apple/BurrowFFI.xcframework/ios-arm64\n"),
        r('.github/workflows/build-qt.yml', "          du -sh \"$RUNNER_TEMP/shell_template/DmShell.app\"\n",
          "          du -sh \"$RUNNER_TEMP/shell_template/DmShell.app\"\n"
          "          test -f \"$RUNNER_TEMP/shell_template/DmShell.app/Frameworks/BurrowFFI.framework/BurrowFFI\"\n"),
        r('.github/workflows/build-qt.yml', '              gh release create "$TAG" --prerelease --latest=false --verify-tag \\\n'
          '                --title "NX2Apple $ver release candidate $rc" \\\n                --notes "Release candidate $rc of NX2Apple $ver."\n',
          '              gh release create "$TAG" --draft --prerelease --latest=false --verify-tag \\\n'
          f'                --title "{app} $ver release candidate $rc" \\\n                --notes "Release candidate $rc of {app} $ver."\n'),
        r('.github/workflows/build-qt.yml', '              gh release create "$TAG" --verify-tag --title "$TAG" --notes "NX2Apple $TAG"\n',
          f'              gh release create "$TAG" --verify-tag --title "$TAG" --notes "{app} $TAG"\n'),
        r('frontend/Sources/NXCore/ShellLibrary.swift', f'defaultBundleID = "{UPSTREAM_SHELL_ID}"', f'defaultBundleID = "{shell_id}"'),
        r('frontend/Sources/NXCore/ShellRootMigration.swift', f'home + "{UPSTREAM_SHELL_ROOT}"', f'home + "{shell_root}"'),
        r('frontend/Sources/NXCore/ShellLibrary.swift',
          '    package static func previewRoot(defaults: UserDefaults = .standard, parent: String, home: String = NSHomeDirectory()) -> String {\n',
          '    package static func previewRoot(defaults: UserDefaults = .standard, parent: String, home: String = NSHomeDirectory()) -> String {\n'
          '        forgetSharedRoot(defaults: defaults, home: home)\n'),
        r('frontend/Sources/NXCore/ShellLibrary.swift',
          '    package static func resolveRoot(defaults: UserDefaults = .standard, parent: String, home: String = NSHomeDirectory()) -> String {\n',
          '    package static func resolveRoot(defaults: UserDefaults = .standard, parent: String, home: String = NSHomeDirectory()) -> String {\n'
          '        forgetSharedRoot(defaults: defaults, home: home)\n'),
        r('frontend/Sources/NXCore/ShellLibrary.swift', '    /// Moves an old root to the default place and saves the answer.',
          '    private static func forgetSharedRoot(defaults: UserDefaults, home: String) {\n'
          f'        if defaults.string(forKey: "shellRoot") == home + "{UPSTREAM_SHELL_ROOT}" {{ defaults.removeObject(forKey: "shellRoot") }}\n'
          '    }\n\n'
          '    /// Moves an old root to the default place and saves the answer.'),
        r('tools/build_shell_template.py', f"DM_BUNDLE_ID='{UPSTREAM_SHELL_ID}'", f"DM_BUNDLE_ID='{shell_id}'"),
        r('frontend-qt/nspb_qt/win/shell_export.py', f"DEFAULT_BUNDLE_ID = '{UPSTREAM_SHELL_ID}'", f"DEFAULT_BUNDLE_ID = '{shell_id}'"),
        r('frontend-qt/nspb_qt/ui.py', f"setPlaceholderText('{UPSTREAM_SHELL_ID}')", f"setPlaceholderText('{shell_id}')"),
        r('frontend-qt/nspb_qt/amiibo.py', f"SHELL_BUNDLE_PREFIX = '{UPSTREAM_SHELL_ID}'", f"SHELL_BUNDLE_PREFIX = '{shell_id}'"),
        r('frontend-qt/nspb_qt/refresh_flow.py', f"bundle_id = custom_bid or '{UPSTREAM_SHELL_ID}'", f"bundle_id = custom_bid or '{shell_id}'"),
        r('frontend-qt/nspb_qt/model.py', "return str(lib.default_state_dir() / 'shell')", "return str(lib.default_state_dir() / 'shell-online')"),
        r('frontend-qt/nspb_qt/library.py', "shell_root or str(self.state_dir / 'shell')", "shell_root or str(self.state_dir / 'shell-online')", every=True),
        r('frontend-qt/tests/test_swift_parity.py', "        shell_dir = state_dir / 'shell'\n", "        shell_dir = state_dir / 'shell-online'\n"),
        *[r(path, UPSTREAM_SHELL_ID, shell_id, every=True) for path in TESTS_NAMING_THE_SHELL],
        *[r(path, UPSTREAM_SHELL_ROOT, shell_root, every=True) for path in TESTS_NAMING_THE_SHELL_ROOT],
        r('frontend/Sources/NXLauncher/LauncherWordmark.swift', 'static let text = "NX2Apple"', f'static let text = "{app}"'),
        r('frontend/Sources/NXLauncher/AppCard.swift', 'CardRow("NX2Apple", detail:', f'CardRow("{app}", detail:'),
        r('frontend/Sources/NXLauncher/LauncherBrandMark.swift', '.accessibilityLabel("NX2Apple")', f'.accessibilityLabel("{app}")'),
        r('frontend/Sources/NX2Apple/NX2AppleApp.swift', 'WindowGroup("NX2Apple") {', f'WindowGroup("{app}") {{'),
        r('frontend-ios/Shell/build_shell.sh', 'DM_SHELL_NAME=${DM_SHELL_NAME:-NX2Apple}', f'DM_SHELL_NAME=${{DM_SHELL_NAME:-{app}}}'),
        r('tools/build_shell_template.py', "DM_SHELL_NAME='NX2Apple'", f"DM_SHELL_NAME='{app}'"),
        r('frontend-qt/nspb_qt/win/shell_export.py', "info.setdefault('CFBundleDisplayName', 'NX2Apple')", f"info.setdefault('CFBundleDisplayName', '{app}')"),
        r('tools/githooks.py', "if c.cwd == 'frontend' and not shutil.which('swift'):", "if c.cwd in ('frontend', 'frontend-ios') and not shutil.which('swift'):"),
        r('tools/try-pr', f'REPO=${{NX2APPLE_REPO:-{upstream}}}', f'REPO=${{NX2APPLE_REPO:-{repo}}}'),
        r('tools/try-pr', 'app="$dir/NX2Apple.app"', f'app="$dir/{app}.app"'),
        r('tools/try-pr', 'die "the zip has no NX2Apple.app"', f'die "the zip has no {app}.app"'),
        r('tools/try-pr', UPSTREAM_BUNDLE, bundle, every=True),
        r('tools/try-local', UPSTREAM_BUNDLE, bundle, every=True),
        r('tools/try-local', '<key>CFBundleName</key><string>NX2Apple</string>', f'<key>CFBundleName</key><string>{app}</string>'),
        r('tools/try-local', '<key>CFBundleDisplayName</key><string>NX2Apple</string>', f'<key>CFBundleDisplayName</key><string>{app}</string>'),
        r('tools/release_manifest.py', f"GITHUB_REPO = '{upstream}'", f"GITHUB_REPO = '{repo}'"),
        r('tools/release_notes.py', f"DEFAULT_REPO = '{upstream}'", f"DEFAULT_REPO = '{repo}'"),
        r('.github/ISSUE_TEMPLATE/config.yml', f'url: {github}#readme', f'url: {ours}#readme'),
        r('.github/ISSUE_TEMPLATE/config.yml', QUESTIONS.format(github=github), FORK_QUESTIONS.format(github=github)),
        *[r(f'.github/ISSUE_TEMPLATE/{form}', f'  - type: dropdown\n    id: {first}\n', ALSO_UPSTREAM.format(github=github) + f'  - type: dropdown\n    id: {first}\n')
          for form, first in (('launcher.yml', 'kind'), ('build_problem.yml', 'step'))],
        *[r(path, github, ours, every=True) for path in TESTS_NAMING_THE_REPOSITORY],
        r('AGENTS.md', AGENTS_FIRST, '\n\n' + AGENTS_FORK.format(repo=repo, upstream=upstream) + AGENTS_FIRST.lstrip('\n')),
        r('AGENTS.md', '- **Language and text.** Everything is in English', AGENTS_QUICK + '- **Language and text.** Everything is in English'),
        r('.gitignore', '/engine/\n', '/engine/\n/burrow/\n'),
        r('frontend/Package.swift', '    platforms: [.macOS(.v13)],\n', '    platforms: [.macOS(.v13)],\n    dependencies: [.package(path: "../nextendo")],\n'),
        r('frontend/Package.swift', '        .executableTarget(name: "NX2Apple", dependencies: ["NXLauncher", "NXModel", "NXCore"],',
          '        .target(name: "NXOnline", dependencies: ["NXLauncher", "NXModel", "NXCore", .product(name: "NextendoKit", package: "nextendo")], path: "Sources/NXOnline"),\n'
          '        .executableTarget(name: "NX2Apple", dependencies: ["NXLauncher", "NXModel", "NXCore", "NXOnline"],'),
        r('frontend/Package.swift', '        .testTarget(name: "NX2AppleTests", dependencies: ["NX2Apple", "NXLauncher", "NXModel", "NXCore"])',
          '        .testTarget(name: "NX2AppleTests", dependencies: ["NX2Apple", "NXLauncher", "NXModel", "NXCore"]),\n'
          '        .testTarget(name: "NXOnlineTests", dependencies: ["NXOnline", "NXLauncher", "NXModel", "NXCore"])'),
        r('frontend/Sources/NX2Apple/SettingsPage.swift', 'import NXLauncher\n', 'import NXLauncher\nimport NXOnline\n'),
        r('frontend/Sources/NX2Apple/SettingsPage.swift', '        if let players { PlayersCard(players: players) }\n',
          '        if let players { PlayersCard(players: players) }\n'
          '        OnlineSettingsPointer()\n'),
        # the Friends tab: Library | Builds | Friends in the top bar, the pending requests as a badge (NXOnline/FriendsPage.swift)
        r('frontend/Sources/NX2Apple/LauncherPage.swift', '    case library, builds, settings\n', '    case library, builds, friends, settings\n'),
        r('frontend/Sources/NX2Apple/LauncherPage.swift', '        case .builds: return "shippingbox"\n',
          '        case .builds: return "shippingbox"\n        case .friends: return "person.2"\n'),
        r('frontend/Sources/NX2Apple/LauncherView+Header.swift', 'import NXLauncher\n', 'import NXLauncher\nimport NXOnline\n'),
        r('frontend/Sources/NX2Apple/LauncherView+Header.swift',
          '        if compact { Image(systemName: destination.symbol).accessibilityLabel(loc.t("nav." + destination.rawValue)) }\n',
          '        if compact {\n'
          '            Image(systemName: destination.symbol).accessibilityLabel(loc.t("nav." + destination.rawValue))\n'
          '                .overlay(alignment: .topTrailing) { if destination == .friends { FriendsTabBadge().offset(x: 9, y: -7) } }\n'
          '        }\n'),
        r('frontend/Sources/NX2Apple/LauncherView+Header.swift', '                Text(loc.t("nav." + destination.rawValue))\n            }\n',
          '                Text(loc.t("nav." + destination.rawValue))\n'
          '                if destination == .friends { FriendsTabBadge() }\n            }\n'),
        r('frontend/Sources/NX2Apple/LauncherView+Header.swift', '            ForEach([LauncherPage.library, .builds], id: \\.self) { destination in\n',
          '            ForEach([LauncherPage.library, .builds, .friends], id: \\.self) { destination in\n'),
        r('frontend/Sources/NX2Apple/LauncherView+Header.swift', '                navigationTabs(compact: true, tabInset: 14)\n            }\n',
          '                navigationTabs(compact: true, tabInset: 14)\n                navigationTabs(compact: true, tabInset: 5)\n            }\n'),
        r('frontend/Sources/NX2Apple/LauncherView+Header.swift', '        .background(TitlebarDoubleClick())   // an empty part of the bar acts as the title bar does\n',
          '        .background(TitlebarDoubleClick())   // an empty part of the bar acts as the title bar does\n'
          '        .onReceive(NotificationCenter.default.publisher(for: .openFriendsTab)) { _ in page = .friends }\n'),
        r('frontend/Sources/NX2Apple/LauncherView.swift', 'import NXLauncher\n\nstruct LauncherView: View {', 'import NXLauncher\nimport NXOnline\n\nstruct LauncherView: View {'),
        r('frontend/Sources/NX2Apple/LauncherView.swift',
          '                    if !m.running && !completedActivityVisible { activityBar }\n                }\n            } else {\n',
          '                    if !m.running && !completedActivityVisible { activityBar }\n                }\n'
          '            } else if page == .friends {\n'
          '                FriendsPage(games: library.games.map { OnlineGame(titleID: $0.titleID, name: $0.displayName(loc.lang)) })\n'
          '                    .frame(maxWidth: .infinity, maxHeight: .infinity)\n'
          '            } else {\n'),
        # the iPhone shell: Friends beside Players in the library's top bar, a sheet as Settings' Players and Controllers are
        r('frontend-ios/Sources/ShellUI/LibraryView.swift', '    @State var settingsOpenings = 0\n',
          '    @State var settingsOpenings = 0\n    @State var friendsOpen = false\n'),
        r('frontend-ios/Sources/ShellUI/LibraryView.swift', '            .toolbar { libraryToolbarItems }\n',
          '            .toolbar { libraryToolbarItems }\n            .sheet(isPresented: $friendsOpen) { OnlineFriendsView() }\n'),
        r('frontend-ios/Sources/ShellUI/LibraryView.swift',
          '        if !games.isEmpty || players.count > 1 {\n            ToolbarItem(placement: .primaryAction) {\n                Menu {\n',
          '        ToolbarItem(placement: .primaryAction) {\n'
          '            Button { if !fromSystemEcho { friendsOpen = true } } label: { FriendsToolbarLabel() }\n'
          '                .accessibilityIdentifier("friends.open")\n'
          '                .shellTarget("lib.friends", radius: 22) { friendsOpen = true }\n'
          '                .modifier(ToolbarFocusRegistration(targets: targets, target: "lib.friends", action: { friendsOpen = true }))\n'
          '                .disabled(menuPresented).accessibilityHidden(menuPresented)\n'
          '        }\n'
          '        ToolbarSpacer(.fixed, placement: .primaryAction)\n'
          '        if !games.isEmpty || players.count > 1 {\n            ToolbarItem(placement: .primaryAction) {\n                Menu {\n'),
        r('frontend/Tests/NX2AppleTests/LibraryRefreshTests.swift', '        for id in ["tab.library", "tab.builds", "top.rescan", "top.update", "top.settings"] {\n',
          '        for id in ["tab.library", "tab.builds", "tab.friends", "top.rescan", "top.update", "top.settings"] {\n'),
        r('frontend/Tests/NX2AppleTests/LibraryRefreshTests.swift', '        pad.show(default: "tab.builds")\n        pad.horizontal(1)\n        XCTAssertEqual(pad.focused, "top.rescan")\n',
          '        pad.show(default: "tab.builds")\n        pad.horizontal(1)\n        XCTAssertEqual(pad.focused, "tab.friends")\n'
          '        pad.horizontal(1)\n        XCTAssertEqual(pad.focused, "top.rescan")\n'),
        r('frontend/Tests/NX2AppleTests/BuildNavigationTests.swift', '                let builds = try XCTUnwrap(targets.first { $0.id == "tab.builds" })\n',
          '                let builds = try XCTUnwrap(targets.first { $0.id == "tab.friends" })\n'),
        r('frontend/Tests/NX2AppleTests/LibraryTests.swift', '        for id in ["tab.library", "tab.builds", "top.settings"] {\n',
          '        for id in ["tab.library", "tab.builds", "tab.friends", "top.settings"] {\n'),
        r('frontend/Tests/NX2AppleTests/LibraryTests.swift', '        XCTAssertEqual(pad.focused, "tab.builds")\n        pad.horizontal(1)\n        XCTAssertEqual(pad.focused, "top.update")\n',
          '        XCTAssertEqual(pad.focused, "tab.builds")\n        pad.horizontal(1)\n        XCTAssertEqual(pad.focused, "tab.friends")\n'
          '        pad.horizontal(1)\n        XCTAssertEqual(pad.focused, "top.update")\n'),
        r('frontend/Sources/NX2Apple/DesignGallery/GalleryCoverage.swift', '         ["RootView", "ConsoleInLanguage", "ConsoleDemoView"]),\n    ]\n',
          '         ["RootView", "ConsoleInLanguage", "ConsoleDemoView"]),\n'
          '        ("NX2Apple Online\'s Friends tab: NXOnline\'s own captures draw it in every language.", ["LauncherPage.friends"]),\n    ]\n'),
        r('frontend/Sources/NX2Apple/DesignGallery/COVERAGE.md', '## States: 285 of 285 in a scene\n', '## States: 285 of 286 in a scene\n'),
        r('frontend/Sources/NX2Apple/DesignGallery/COVERAGE.md', '| `LauncherPage.builds` | `buildsIdle` |\n',
          '| `LauncherPage.builds` | `buildsIdle` |\n'
          '| `LauncherPage.friends` | Reason: NX2Apple Online\'s Friends tab: NXOnline\'s own captures draw it in every language. |\n'),
        r('frontend/Sources/NX2Apple/DesignGallery/COVERAGE.md', '`RootView`, `ConsoleInLanguage`, `ConsoleDemoView`\n',
          '`RootView`, `ConsoleInLanguage`, `ConsoleDemoView`\n'
          '- NX2Apple Online\'s Friends tab: NXOnline\'s own captures draw it in every language. `LauncherPage.friends`\n'),
        r('frontend/Sources/NX2Apple/LauncherView+HeroAction.swift', 'import NXLauncher\n', 'import NXLauncher\nimport NXOnline\n'),
        r('frontend/ARCHITECTURE.md', '| `NXLauncher` | views | `NXModel`, `NXCore`, SwiftUI, AppKit |\n',
          '| `NXLauncher` | views | `NXModel`, `NXCore`, SwiftUI, AppKit |\n'
          '| `NXOnline` | NX2Apple Online\'s views: online play and friends (fork/README.md) | `NXLauncher`, `NXModel`, `NXCore`, NextendoKit, SwiftUI, AppKit |\n'),
        r('frontend-ios/Shell/App/ShellMain.m', '        fprintf(stderr, "boot: %s=%s\\n", keys[i], values[i]);',
          '        size_t key_len = strlen(keys[i]);\n'
          '        int secret = key_len >= 6 && !strcmp(keys[i] + key_len - 6, "_TOKEN");\n'
          '        fprintf(stderr, "boot: %s=%s\\n", keys[i], secret ? "(set)" : values[i]);'),
        r('frontend/Sources/NX2Apple/LiveConsoleDriver.swift', 'import NXLauncher\n', 'import NXLauncher\nimport NXOnline\n'),
        r('frontend/Sources/NX2Apple/LiveConsoleDriver.swift',
          '                        self.openGame(latest, environment: environment.merging(choice) { $1 }, gameID: gameID, generation: generation)\n',
          '                        NextendoLaunch.start(latest.titleID) { [weak self] online in\n'
          '                            guard let self, self.launchGeneration == generation, self.state.startingGameID == gameID else { return }\n'
          '                            self.openGame(latest, environment: environment.merging(choice) { $1 }.merging(online) { $1 }, gameID: gameID, generation: generation)\n'
          '                        }\n'),
        r('frontend/Sources/NX2Apple/LauncherView+HeroAction.swift', 'proceed: { startMacGame(game, environment: environment, cloudChoice: $0) },',
          'proceed: { choice in NextendoLaunch.start(game.titleID) { online in startMacGame(game, environment: environment.merging(online) { $1 }, cloudChoice: choice) } },'),
        r('.github/workflows/build-mac-app.yml', '      # swift build -c release with the SDK on the link,',
          '      - name: Nextendo client ID\n        env:\n          NEXTENDO_CLIENT_ID: ${{ vars.NEXTENDO_CLIENT_ID }}\n        run: python3 fork/client_id.py\n\n'
          + P2P_STEP + '\n'
          '      # swift build -c release with the SDK on the link,'),
        r('.github/workflows/build-mac-app.yml', 'cp .build/release/NX2Apple "$APP/Contents/MacOS/NSPortBuilder"\n',
          'cp .build/release/NX2Apple "$APP/Contents/MacOS/NSPortBuilder"\n' + P2P_FRAMEWORK.format(app='$APP', build='.build')),
        r('tools/try-local', 'cp frontend/.build/release/NX2Apple "$app/Contents/MacOS/NSPortBuilder"\n',
          'cp frontend/.build/release/NX2Apple "$app/Contents/MacOS/NSPortBuilder"\n' + P2P_FRAMEWORK.format(app='$app', build='frontend/.build').lstrip()),
        r('tools/try-local', '\nfrontend/tools/build_launcher.sh\n', '\nfork/burrow.sh\nfrontend/tools/build_launcher.sh\n'),
        r('.github/workflows/tests.yml', "      - name: Engine (tools/engine.py sync, issue #214; the launcher's tests read engine/)\n        run: python3 tools/engine.py sync\n",
          "      - name: Engine (tools/engine.py sync, issue #214; the launcher's tests read engine/)\n        run: python3 tools/engine.py sync\n" + P2P_STEP_CI),
        r('.github/workflows/tests.yml', '      - name: iOS shell package (frontend-ios, swift test)\n',
          P2P_CACHE.format(profile='ci', cond="        if: ${{ !cancelled() && steps.sync.outcome == 'success' }}\n")
          + "      - name: Burrow (fork/burrow.sh)\n        if: ${{ !cancelled() && steps.sync.outcome == 'success' }}\n        working-directory: .\n"
          "        env:\n          BURROW_PROFILE: ci\n        run: fork/burrow.sh\n"
          '      - name: iOS shell package (frontend-ios, swift test)\n'),
        r('.github/workflows/build-mac-app.yml', 'rsync -a --exclude .build --exclude .swiftpm ../frontend-ios/ "$APP/Contents/Resources/frontend-ios/"',
          'rsync -a --exclude .build --exclude .swiftpm ../frontend-ios/ "$APP/Contents/Resources/frontend-ios/" && rsync -a --exclude .build --exclude .swiftpm ../nextendo/ "$APP/Contents/Resources/nextendo/"'
          ' && rsync -a --exclude .build --exclude .swiftpm ../burrow/apple/ "$APP/Contents/Resources/burrow/apple/"'),
        r('tools/try-local', 'rsync -a --exclude .build --exclude .swiftpm frontend-ios/ "$app/Contents/Resources/frontend-ios/"',
          'rsync -a --exclude .build --exclude .swiftpm frontend-ios/ "$app/Contents/Resources/frontend-ios/" && rsync -a --exclude .build --exclude .swiftpm nextendo/ "$app/Contents/Resources/nextendo/"'
          ' && rsync -a --exclude .build --exclude .swiftpm burrow/apple/ "$app/Contents/Resources/burrow/apple/"'),
        r('frontend-ios/Package.swift', '    ],\n    targets: [\n', '    ],\n    dependencies: [.package(path: "../nextendo")],\n    targets: [\n'),
        r('frontend-ios/Package.swift', '.target(name: "ShellUI", resources:', '.target(name: "ShellUI", dependencies: [.product(name: "NextendoKit", package: "nextendo")], resources:'),
        r('frontend-ios/Package.swift', '.target(name: "ShellHost", dependencies: ["ShellUI", "ShellControllers"],',
          '.target(name: "ShellHost", dependencies: ["ShellUI", "ShellControllers", .product(name: "NextendoKit", package: "nextendo")],'),
        r('frontend-ios/Package.swift', '.testTarget(name: "ShellUITests", dependencies: ["ShellUI"]),',
          '.testTarget(name: "ShellUITests", dependencies: ["ShellUI", .product(name: "NextendoKit", package: "nextendo")]),'),
        r('frontend-ios/Sources/ShellUI/ShellSettingsView.swift', '                Section {\n                    Toggle(isOn: Binding(get: { store.audioMix }',
          '                NextendoAccountSection()\n\n                Section {\n                    Toggle(isOn: Binding(get: { store.audioMix }'),
        r('frontend-ios/Sources/ShellUI/GameDetailView.swift', '        if askHomeScreen != nil || actions.supportsHomeScreen {\n',
          '        NextendoGameSection(titleID: detail.game.id, name: detail.game.title, native: nativeSections, play: { actions.onPlay(detail.id) })\n'
          '        if askHomeScreen != nil || actions.supportsHomeScreen {\n'),
        r('frontend-ios/Sources/ShellHost/ShellHostModel.swift', 'import Foundation\nimport Observation\n', 'import Foundation\nimport NextendoKit\nimport Observation\n'),
        r('frontend-ios/Sources/ShellHost/ShellHostModel.swift', '        var game = baseGame\n        // Remembered when Play is triggered',
          '        var game = baseGame\n        game.environment.merge(await NextendoSession.shared.launchEnvironment(titleID: game.titleID)) { $1 }\n'
          '        NextendoPresenceFeed.shared.playing(game.titleID) { [config, titleID = game.titleID] in config.activeRunningGameID() == titleID }\n'
          '        // Remembered when Play is triggered'),
        r('.github/workflows/tests.yml', '    name: Stack (is this the tip?)\n', '    name: Stack (is this the tip?)\n' + SYNC_PUSH_SKIP),
        r('.github/workflows/build-mac-app.yml', '    name: Stack (tip, packaging)\n', '    name: Stack (tip, packaging)\n' + SYNC_PUSH_SKIP),
        r('.github/workflows/tests.yml', r"|\.upstream-ref$|frontend-ios/|\.github/workflows/tests", r"|\.upstream-ref$|frontend-ios/|nextendo/|fork/fork\.json|\.github/workflows/tests"),
        r('.github/workflows/tests.yml', "grep -Eq '^(frontend/|frontend-ios/Shell/|", "grep -Eq '^(frontend/|frontend-ios/Shell/|nextendo/|fork/fork\\.json|"),
        r('.github/workflows/build-mac-app.yml', 'gh release create "$GITHUB_REF_NAME" --prerelease --latest=false --verify-tag --title "NX2Apple Online $VERSION release candidate $RC"',
          'gh release create "$GITHUB_REF_NAME" --draft --prerelease --latest=false --verify-tag --title "NX2Apple Online $VERSION release candidate $RC"'),
        r('frontend-ios/Sources/ShellHost/ShellHostModel.swift', '        scheduleJoinAndClaim(isStartup: true)\n',
          '        scheduleJoinAndClaim(isStartup: true)\n'
          '        OnlineLinks.play = { [weak self] titleID in\n'
          '            guard let url = URL(string: "nx2apple://launch/\\(titleID)") else { return }\n'
          '            _ = self?.handleDeepLink(url)\n'
          '        }\n'),
        r('frontend/Sources/NX2Apple/LauncherView+HeroAction.swift', '                    heroPrimary(game)\n                    heroEngineMenu(game)\n',
          '                    heroPrimary(game)\n                    heroEngineMenu(game)\n                    heroPlayTogether(game)\n'),
        r('frontend/Sources/NX2Apple/LauncherView+HeroAction.swift', 'HStack(spacing: 12) { heroPrimary(game); heroEngineMenu(game); heroManage(game) }',
          'HStack(spacing: 12) { heroPrimary(game); heroEngineMenu(game); heroPlayTogether(game); heroManage(game) }'),
        r('frontend/Sources/NX2Apple/LauncherView+HeroAction.swift', '    private func heroManage(_ game: LibraryGame) -> some View {\n',
          '    @ViewBuilder private func heroPlayTogether(_ game: LibraryGame) -> some View {\n'
          '        if game.isReady && game.primary != .openOnDevice {\n'
          '            PlayTogether(titleID: game.titleID, name: game.displayName(loc.lang), play: { primaryAction(game) }) {\n'
          '                heroUtilityButton("person.2.fill", label: loc.t("nextendo.rooms.title"), id: "hero.together", action: $0)\n'
          '            }\n'
          '            .onAppear {\n'
          '                OnlineLinkHandler.play { titleID in\n'
          '                    if let game = library.games.first(where: { $0.titleID.uppercased() == titleID && $0.isReady }) { primaryAction(game) }\n'
          '                }\n'
          '            }\n'
          '        }\n'
          '    }\n\n'
          '    private func heroManage(_ game: LibraryGame) -> some View {\n'),
        r('frontend/Sources/NX2Apple/NX2AppleApp.swift', 'import NXLauncher\n', 'import NXLauncher\nimport NXOnline\n'),
        r('frontend/Sources/NX2Apple/NX2AppleApp.swift', '    func applicationDidFinishLaunching(_ notification: Notification) {\n',
          '    func application(_ application: NSApplication, open urls: [URL]) {\n'
          '        OnlineLinkHandler.open(urls)\n'
          '    }\n\n'
          '    func applicationDidFinishLaunching(_ notification: Notification) {\n'),
        *[r(path, '<key>CFBundlePackageType</key><string>APPL</string>',
            '<key>CFBundleURLTypes</key><array><dict><key>CFBundleURLName</key><string>Rooms and friends</string>'
            '<key>CFBundleURLSchemes</key><array><string>nx2a-online</string></array></dict></array>'
            '<key>CFBundlePackageType</key><string>APPL</string>') for path in ('.github/workflows/build-mac-app.yml', 'tools/try-local')],
        r('frontend-ios/Shell/project-shell.yml', '            CFBundleURLSchemes:\n              - nx2apple\n',
          '            CFBundleURLSchemes:\n              - nx2apple\n              - nx2a-online\n'),
        r('frontend-ios/Sources/ShellHost/ShellHostModel.swift', '    public func handleDeepLink(_ url: URL) -> Bool {\n',
          '    public func handleDeepLink(_ url: URL) -> Bool {\n        if OnlineLinks.open(url) { return true }\n'),
        Rows('patches/fork_env_switches.tsv', 'fork/env_switches.tsv'),
        *[Texts(f.stem) for f in sorted((ROOT / 'fork/l10n').glob('*.json'))],
        ShellCatalog('ShellUI'),
        ShellCatalog('ShellHost'),
        *[NamedLiterals(path) for path in named_literal_files()],
        r('frontend-ios/Tests/ShellHostTests/LauncherTests.swift', '#expect(hostText("NX2Apple") == "NX2Apple")',
          f'#expect(hostText("{app}") == "{app}")', every=True),
        r('frontend-ios/Tests/ShellUITests/ShellStringsTests.swift', '        "NX2Apple": ["de", "sv", "fr", "it", "ja"],',
          f'        "{app}": ["de", "sv", "fr", "it", "ja"],'),
        *[Copy(f'{app}/{part}', f'fork/icon/{part}') for app in ('frontend', 'frontend-ios')
          for part in ('AppIcon.icon/icon.json', 'AppIcon.icon/Assets/glow-soft.svg')],
        Copy('frontend-ios/AppIcon.png', 'fork/icon/AppIcon.png'),
        SeriesTail(fork['patches']),
        *[Copy(f.name, f'fork/readme/{f.name}') for f in sorted((ROOT / 'fork/readme').glob('README*.md'))],
        Copy('CONTRIBUTING.md', 'fork/CONTRIBUTING.md'),
        Gone('CONTRIBUTING.it.md'), Gone('CONTRIBUTING.zh-CN.md'),
    ]


def paths(rules):
    return sorted({rule.path for rule in rules})


def run(rules, only=None, write=True):
    changed, stale = [], []
    for path in paths(rules):
        if only is not None and path not in only:
            continue
        f = ROOT / path
        if any(isinstance(rule, Gone) for rule in rules if rule.path == path):
            if f.is_file():
                changed.append(path)
                if write:
                    f.unlink()
            continue
        copies = [rule for rule in rules if rule.path == path and isinstance(rule, Copy)]
        if not f.is_file() and not copies:
            stale.append(f'{path}: the file is gone')
            continue
        if copies:
            had = f.read_bytes() if f.is_file() else None
            data = copies[-1].apply_bytes(had)
            if data != had:
                changed.append(path)
                if write:
                    f.write_bytes(data)
            continue
        before = f.read_text(encoding='utf-8')
        text = before
        for rule in rules:
            if rule.path != path:
                continue
            try:
                text = rule.apply(text)
            except Stale as e:
                stale.append(str(e))
        if text != before:
            changed.append(path)
            if write:
                f.write_text(text, encoding='utf-8')
    return changed, stale


def upstream_version(text=None):
    text = text if text is not None else (ROOT / APP_VERSION_FILE).read_text(encoding='utf-8')
    m = APP_VERSION.search(text)
    return m.group(2) if m else None


def main(argv):
    cmd = argv[0] if argv else ''
    fork = load()
    RULES = rules(fork)
    if cmd == 'apply':
        changed, stale = run(RULES, only=set(argv[1:]) or None)
        for p in changed:
            print(f'rewrote {p}')
        for s in stale:
            print(f'stale rule: {s}', file=sys.stderr)
        return 1 if stale else 0
    if cmd == 'check':
        changed, stale = run(RULES, write=False)
        for p in changed:
            print(f'{p} still has upstream text: run python3 fork/rewrite.py apply', file=sys.stderr)
        for s in stale:
            print(f'stale rule: {s}', file=sys.stderr)
        return 1 if changed or stale else 0
    if cmd == 'files':
        print('\n'.join(paths(RULES)))
        return 0
    if cmd == 'version':
        print(f'{upstream_version()}.{fork["revision"]}')
        return 0
    if cmd == 'upstream-version':
        print(upstream_version())
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
