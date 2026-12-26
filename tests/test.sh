#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/setup-arvan-mirror.sh"
ROOT="$(mktemp -d)"
trap 'rm -rf -- "$ROOT"' EXIT
PASS=0

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_contains() { grep -Fq -- "$2" "$1" || fail "Expected '$2' in $1"; }
assert_not_contains() { if grep -Fq -- "$2" "$1"; then fail "Unexpected '$2' in $1"; fi; }
assert_same() { cmp -s -- "$1" "$2" || fail "Files differ: $1, $2"; }
pass() { PASS=$((PASS + 1)); printf 'ok %d - %s\n' "$PASS" "$1"; }

reset_root() {
  rm -rf -- "$ROOT/sandbox"
  mkdir -p "$ROOT/sandbox/etc/apt/sources.list.d" "$ROOT/sandbox/etc"
  cat > "$ROOT/sandbox/etc/os-release" <<'OS'
ID=ubuntu
VERSION_CODENAME=noble
OS
  cat > "$ROOT/fake-apt-get" <<'MOCK'
#!/usr/bin/env bash
[[ "$1" == update && "$2" == --error-on=any ]] || exit 10
if [[ -f "${ARVAN_TEST_ROOT}/fail-apt" ]]; then exit 99; fi
printf 'update\n' >> "${ARVAN_TEST_ROOT}/apt-calls"
MOCK
  chmod +x "$ROOT/fake-apt-get"
}

run_script() {
  ARVAN_TEST_ROOT="$ROOT/sandbox" ARVAN_TEST_APT_GET="$ROOT/fake-apt-get" \
    bash "$SCRIPT" "$@"
}

reset_root
cat > "$ROOT/sandbox/etc/apt/sources.list.d/ubuntu.sources" <<'SOURCES'
# Ubuntu with custom settings
Types: deb deb-src
URIs: http://archive.ubuntu.com/ubuntu/
Suites: noble noble-updates noble-backports
Components: main restricted
Architectures: amd64
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb
URIs: http://security.ubuntu.com/ubuntu/
Suites: noble-security
Components: main restricted universe
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: noble
Components: stable
Signed-By: /etc/apt/keyrings/docker.gpg
SOURCES
SOURCE="$ROOT/sandbox/etc/apt/sources.list.d/ubuntu.sources"
cp "$SOURCE" "$ROOT/original"
run_script --dry-run > "$ROOT/diff-output"
assert_same "$SOURCE" "$ROOT/original"
assert_contains "$ROOT/diff-output" 'https://mirror.arvancloud.ir/ubuntu/'
[[ ! -d "$ROOT/sandbox/var/backups" ]] || fail 'dry-run wrote backups'
[[ ! -e "$ROOT/sandbox/apt-calls" ]] || fail 'dry-run called apt-get'
pass 'dry-run displays diff without modifications'

run_script --apply > /dev/null
assert_contains "$SOURCE" 'URIs: https://mirror.arvancloud.ir/ubuntu/'
assert_contains "$SOURCE" 'URIs: http://security.ubuntu.com/ubuntu/'
assert_contains "$SOURCE" 'Architectures: amd64'
assert_contains "$SOURCE" 'Types: deb deb-src'
assert_contains "$SOURCE" 'URIs: https://download.docker.com/linux/ubuntu'
[[ $(wc -l < "$ROOT/sandbox/apt-calls") == 1 ]] || fail 'Expected one update'
pass 'deb822 edit preserves options, security, and third-party stanzas'

run_script --apply > /dev/null
[[ $(wc -l < "$ROOT/sandbox/apt-calls") == 1 ]] || fail 'Second application should be a no-op'
[[ $(find "$ROOT/sandbox/var/backups/arvan-mirror-setup" -maxdepth 1 -name 'snapshot-*' -type d | wc -l) == 1 ]] \
  || fail 'Idempotence: unexpected extra snapshot'
pass 'second apply is idempotent'

run_script --restore > /dev/null
assert_same "$SOURCE" "$ROOT/original"
[[ $(wc -l < "$ROOT/sandbox/apt-calls") == 2 ]] || fail 'Restore did not validate apt'
pass 'restore retrieves latest backup'

reset_root
cat > "$ROOT/sandbox/etc/apt/sources.list" <<'LEGACY'
# deb http://archive.ubuntu.com/ubuntu noble main
deb [arch=amd64 signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] http://archive.ubuntu.com/ubuntu noble main restricted
deb http://archive.ubuntu.com/ubuntu noble-updates main
deb http://security.ubuntu.com/ubuntu noble-security main
deb-src http://archive.ubuntu.com/ubuntu noble-backports main
deb https://download.docker.com/linux/ubuntu noble stable
LEGACY
LEGACY_FILE="$ROOT/sandbox/etc/apt/sources.list"
run_script --apply > /dev/null
assert_contains "$LEGACY_FILE" 'deb [arch=amd64 signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] https://mirror.arvancloud.ir/ubuntu/ noble main restricted'
assert_contains "$LEGACY_FILE" 'deb-src https://mirror.arvancloud.ir/ubuntu/ noble-backports main'
assert_contains "$LEGACY_FILE" 'deb http://security.ubuntu.com/ubuntu noble-security main'
assert_contains "$LEGACY_FILE" 'deb https://download.docker.com/linux/ubuntu noble stable'
assert_contains "$LEGACY_FILE" '# deb http://archive.ubuntu.com/ubuntu noble main'
pass 'legacy format preserves options and unrelated repositories'

reset_root
cat > "$ROOT/sandbox/etc/apt/sources.list.d/ubuntu.sources" <<'MIXED'
# Existing configuration from the original installer
Types: deb
URIs: http://mirror.arvancloud.ir/ubuntu/
Suites: noble noble-updates noble-backports noble-security
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
MIXED
MIXED_FILE="$ROOT/sandbox/etc/apt/sources.list.d/ubuntu.sources"
run_script --apply > /dev/null
assert_contains "$MIXED_FILE" 'Suites: noble noble-updates noble-backports'
assert_contains "$MIXED_FILE" 'Suites: noble-security'
assert_contains "$MIXED_FILE" 'URIs: https://security.ubuntu.com/ubuntu/'
assert_contains "$MIXED_FILE" 'URIs: https://mirror.arvancloud.ir/ubuntu/'
run_script --dry-run > "$ROOT/empty-diff"
assert_contains "$ROOT/empty-diff" 'Nothing to change'
pass 'migration splits old mixed deb822 suites and stays idempotent'

reset_root
cat > "$ROOT/sandbox/etc/apt/sources.list" <<'FAILSOURCE'
deb http://archive.ubuntu.com/ubuntu noble main
FAILSOURCE
cp "$ROOT/sandbox/etc/apt/sources.list" "$ROOT/pre-failure"
touch "$ROOT/sandbox/fail-apt"
if run_script --apply > "$ROOT/failure-output" 2>&1; then fail 'Expected apt update to fail'; fi
assert_same "$ROOT/sandbox/etc/apt/sources.list" "$ROOT/pre-failure"
pass 'failed apt update restores the old configuration'

reset_root
cat > "$ROOT/sandbox/etc/apt/sources.list" <<'ALLMIRROR'
deb http://archive.ubuntu.com/ubuntu noble main
deb http://security.ubuntu.com/ubuntu noble-security main
ALLMIRROR
run_script --all-mirror > /dev/null
assert_contains "$ROOT/sandbox/etc/apt/sources.list" 'deb https://mirror.arvancloud.ir/ubuntu/ noble-security main'
pass '--all-mirror includes security sources when explicitly requested'

reset_root
cat > "$ROOT/sandbox/etc/apt/sources.list" <<'NONUBUNTU'
deb http://archive.ubuntu.com/ubuntu noble main
NONUBUNTU
sed -i 's/ID=ubuntu/ID=debian/' "$ROOT/sandbox/etc/os-release"
if run_script --apply > "$ROOT/nonubuntu-output" 2>&1; then fail 'Expected Debian to be rejected'; fi
assert_contains "$ROOT/sandbox/etc/apt/sources.list" 'http://archive.ubuntu.com/ubuntu'
pass 'rejects unsupported distributions without writing'

reset_root
cat > "$ROOT/sandbox/etc/apt/sources.list" <<'UNSAFE'
deb http://archive.ubuntu.com/ubuntu noble main
UNSAFE
if ARVAN_TEST_ROOT="$ROOT/sandbox" ARVAN_TEST_ARCH=arm64 ARVAN_TEST_APT_GET="$ROOT/fake-apt-get" \
   bash "$SCRIPT" --dry-run > "$ROOT/arch-output" 2>&1; then
  fail 'Expected arm64 to be rejected'
fi
pass 'unsupported architectures fail safely'

reset_root
cat > "$ROOT/sandbox/etc/apt/sources.list" <<'CUSTOM'
deb http://archive.ubuntu.com/ubuntu noble main
CUSTOM
run_script --mirror https://mirror.example.net/ubuntu > /dev/null
assert_contains "$ROOT/sandbox/etc/apt/sources.list" 'https://mirror.example.net/ubuntu/'
pass 'custom mirror option is honored'

reset_root
cat > "$ROOT/sandbox/etc/apt/sources.list.d/ubuntu.sources" <<'DISABLED'
Types: deb
URIs: http://archive.ubuntu.com/ubuntu/
Suites: noble
Components: main
Enabled: no

Types: deb
URIs: http://archive.ubuntu.com/ubuntu/
Suites: noble
  noble-updates
  noble-backports
Components: main
DISABLED
run_script --apply > /dev/null
DISABLED_FILE="$ROOT/sandbox/etc/apt/sources.list.d/ubuntu.sources"
assert_contains "$DISABLED_FILE" 'URIs: http://archive.ubuntu.com/ubuntu/'
assert_contains "$DISABLED_FILE" 'URIs: https://mirror.arvancloud.ir/ubuntu/'
assert_contains "$DISABLED_FILE" 'Suites: noble noble-updates noble-backports'
pass 'disabled stanzas are skipped and folded Suites are preserved semantically'

reset_root
cat > "$ROOT/sandbox/etc/apt/sources.list" <<'BOTH'
deb http://archive.ubuntu.com/ubuntu noble main
BOTH
cat > "$ROOT/sandbox/etc/apt/sources.list.d/ubuntu.sources" <<'BOTHDEB822'
Types: deb
URIs: http://archive.ubuntu.com/ubuntu/
Suites: noble noble-updates
Components: main
BOTHDEB822
cp "$ROOT/sandbox/etc/apt/sources.list" "$ROOT/original-legacy"
cp "$ROOT/sandbox/etc/apt/sources.list.d/ubuntu.sources" "$ROOT/original-deb822"
touch "$ROOT/sandbox/fail-apt"
if run_script --apply > "$ROOT/two-file-failure" 2>&1; then fail 'Expected failure with two source files'; fi
assert_same "$ROOT/sandbox/etc/apt/sources.list" "$ROOT/original-legacy"
assert_same "$ROOT/sandbox/etc/apt/sources.list.d/ubuntu.sources" "$ROOT/original-deb822"
pass 'rollback restores multiple files together'


reset_root
cat > "$ROOT/sandbox/etc/apt/sources.list" <<'RESTORE_FAIL'
deb http://archive.ubuntu.com/ubuntu noble main
RESTORE_FAIL
run_script --apply > /dev/null
cp "$ROOT/sandbox/etc/apt/sources.list" "$ROOT/applied-state"
touch "$ROOT/sandbox/fail-apt"
if run_script --restore > "$ROOT/restore-fail-output" 2>&1; then fail 'Expected restore validation failure'; fi
assert_same "$ROOT/sandbox/etc/apt/sources.list" "$ROOT/applied-state"
pass 'failed restore validation rolls back to its pre-restore state'

reset_root
cat > "$ROOT/sandbox/etc/apt/sources.list" <<'UNKNOWN'
deb https://archive.ubuntu.com/not-an-ubuntu-repo noble main
deb https://packages.example.com/ubuntu noble main
UNKNOWN
run_script --apply > "$ROOT/unknown-output"
assert_contains "$ROOT/unknown-output" 'Nothing to change'
assert_contains "$ROOT/sandbox/etc/apt/sources.list" 'https://archive.ubuntu.com/not-an-ubuntu-repo'
pass 'unrecognized repository paths are not modified'


reset_root
cat > "$ROOT/sandbox/etc/apt/sources.list" <<'MENU_SOURCE'
deb http://archive.ubuntu.com/ubuntu noble main
MENU_SOURCE
if run_script --menu > "$ROOT/menu-error" 2>&1; then
  fail 'Expected explicit menu to reject non-TTY'
fi
assert_contains "$ROOT/menu-error" 'requires a terminal'
[[ ! -d "$ROOT/sandbox/var/backups" ]] || fail 'Non-TTY menu modified backups'
pass 'interactive menu safely refuses non-TTY input'

run_script --help > "$ROOT/help-output"
assert_contains "$ROOT/help-output" '--menu'
pass 'help documents interactive menu'


reset_root
cat > "$ROOT/sandbox/etc/apt/sources.list" <<'NAMED'
deb http://archive.ubuntu.com/ubuntu noble main
NAMED
run_script --list-mirrors > "$ROOT/mirrors"
assert_contains "$ROOT/mirrors" 'pishgaman'
assert_contains "$ROOT/mirrors" 'https://archive.ubuntu.com/ubuntu'
pass 'mirror catalog includes official Ubuntu and Pishgaman'

run_script --mirror pishgaman --dry-run > "$ROOT/named-preview"
assert_contains "$ROOT/named-preview" 'https://ubuntu.pishgaman.net/ubuntu/'
pass 'named mirror resolves Pishgaman URL'

run_script --mirror ubuntu --dry-run > "$ROOT/official-preview"
assert_contains "$ROOT/official-preview" 'https://archive.ubuntu.com/ubuntu/'
pass 'named official Ubuntu mirror is selectable'

if run_script --auto --mirror ubuntu --dry-run > "$ROOT/mirror-conflict" 2>&1; then
  fail 'Expected --auto and --mirror conflict'
fi
pass 'auto conflicts with explicit mirror'


reset_root
cat > "$ROOT/sandbox/etc/apt/sources.list" <<'SECURITY_SWAP'
deb https://ubuntu.pishgaman.net/ubuntu/ noble main
deb https://ubuntu.pishgaman.net/ubuntu/ noble-security main
SECURITY_SWAP
run_script --apply > /dev/null
assert_contains "$ROOT/sandbox/etc/apt/sources.list" 'deb https://security.ubuntu.com/ubuntu/ noble-security main'
pass 'switching away from Pishgaman restores official security origin'

reset_root
cat > "$ROOT/sandbox/etc/apt/sources.list.d/ubuntu.sources" <<'DEB822_SWAP'
Types: deb
URIs: https://mirror.iranserver.com/ubuntu/
Suites: noble noble-updates noble-security
Components: main
DEB822_SWAP
run_script --apply > /dev/null
assert_contains "$ROOT/sandbox/etc/apt/sources.list.d/ubuntu.sources" 'URIs: https://security.ubuntu.com/ubuntu/'
pass 'deb822 IranServer security is migrated to official origin'


# Regression: an interactive auto selection must freeze the selected mirror
# before both the preview and the confirmed apply. A second --auto would
# silently select another mirror if download speeds change.
MENU_FUNCTION="$(sed -n '/^menu_preview_and_apply() {/,/^}/p' "$SCRIPT")"
[[ "$MENU_FUNCTION" == *'selected_mirror="$BEST_MIRROR"'* ]] \
  || fail 'Interactive auto selection does not retain selected mirror'
[[ "$MENU_FUNCTION" == *'args+=(--mirror "$selected_mirror")'* ]] \
  || fail 'Interactive auto apply is not locked to selected mirror'
[[ "$MENU_FUNCTION" == *'preview+=(--mirror "$selected_mirror")'* ]] \
  || fail 'Interactive auto preview is not locked to selected mirror'
if [[ "$MENU_FUNCTION" == *'args+=(--auto)'* ||
      "$MENU_FUNCTION" == *'preview+=(--auto)'* ]]; then
  fail 'Interactive auto action would re-benchmark after confirmation'
fi
pass 'auto preview and apply pin the same selected mirror'


# Regression tests for the TUI navigation and mirror selection behavior.
assert_contains "$SCRIPT" 'APP_VERSION="1.4.0"'
assert_contains "$SCRIPT" '11) printf'
assert_contains "$SCRIPT" 'menu_choose_mirror default'
assert_contains "$SCRIPT" 'menu_choose_mirror all'
assert_contains "$SCRIPT" 'benchmark_mirror()'
assert_contains "$SCRIPT" 'binary-amd64/Packages.xz'
pass 'interactive menu includes exit and manual mirror pickers'

# A clean menu exit never modifies the sandbox's APT files.
reset_root
cat > "$ROOT/sandbox/etc/apt/sources.list" <<'MENU_EXIT'
deb http://archive.ubuntu.com/ubuntu noble main
MENU_EXIT
cp "$ROOT/sandbox/etc/apt/sources.list" "$ROOT/menu-original"
if command -v script >/dev/null 2>&1; then
  # script(1) allocates a pseudo-TTY for the non-interactive CI process.
  printf 'q' | ARVAN_TEST_ROOT="$ROOT/sandbox" \
    ARVAN_TEST_APT_GET="$ROOT/fake-apt-get" \
    script -q -e -c "bash '$SCRIPT' --menu" /dev/null > "$ROOT/menu-exit-output"
  assert_contains "$ROOT/menu-exit-output" 'Goodbye!'
  assert_same "$ROOT/sandbox/etc/apt/sources.list" "$ROOT/menu-original"
  pass 'TTY menu exits without changing APT sources'
fi

# Built-in manual choices in both modes must pass a pinned URL to preview
# and apply, rather than re-running automatic mirror selection.
MENU_FUNCTION="$(sed -n '/^menu_preview_and_apply() {/,/^}/p' "$SCRIPT")"
[[ "$MENU_FUNCTION" == *'args+=(--mirror "$selected_mirror")'* ]] \
  || fail 'Manual apply did not pin its mirror'
[[ "$MENU_FUNCTION" == *'preview+=(--mirror "$selected_mirror")'* ]] \
  || fail 'Manual preview did not pin its mirror'
pass 'manual preview and apply use the same selected mirror'


# TUI dashboard: check the new navigation and read-only status components.
assert_contains "$SCRIPT" 'dashboard_uri()'
assert_contains "$SCRIPT" 'dashboard_host()'
assert_contains "$SCRIPT" 'dashboard_size()'
assert_contains "$SCRIPT" 'dashboard_item()'
assert_contains "$SCRIPT" 'MENU_CHOICE=9; MENU_ACTIVATE=1'
pass 'dashboard renders structured status with discoverable help navigation'

reset_root
cat > "$ROOT/sandbox/etc/apt/sources.list.d/ubuntu.sources" <<'DASHBOARD_SOURCES'
Types: deb
URIs: https://mirror.iranserver.com/ubuntu/
Suites: noble noble-updates noble-backports
Components: main

Types: deb
URIs: https://security.ubuntu.com/ubuntu/
Suites: noble-security
Components: main
DASHBOARD_SOURCES
if command -v script >/dev/null 2>&1; then
  printf 'q' | ARVAN_TEST_ROOT="$ROOT/sandbox" \
    ARVAN_TEST_APT_GET="$ROOT/fake-apt-get" TERM=xterm \
    script -q -e -c "bash '$SCRIPT' --menu" /dev/null > "$ROOT/dashboard-output"
  assert_contains "$ROOT/dashboard-output" 'mirror.iranserver.com'
  assert_contains "$ROOT/dashboard-output" 'security.ubuntu.com'
  assert_contains "$ROOT/dashboard-output" 'Not tested'
  assert_contains "$ROOT/dashboard-output" 'Goodbye!'
  pass 'dashboard reads configured mirrors safely and exits with q'
fi


# Regression: a tall terminal must not exit due to arithmetic test status
# under set -e. Resize the PTY to 100x35 before opening the dashboard.
if command -v script >/dev/null 2>&1 && command -v stty >/dev/null 2>&1; then
  printf 'q' | ARVAN_TEST_ROOT="$ROOT/sandbox" \
    ARVAN_TEST_APT_GET="$ROOT/fake-apt-get" TERM=xterm \
    script -q -e -c "stty rows 35 cols 100; bash '$SCRIPT' --menu" /dev/null \
      > "$ROOT/dashboard-tall-output"
  assert_contains "$ROOT/dashboard-tall-output" 'ARVAN MIRROR MANAGER'
  assert_contains "$ROOT/dashboard-tall-output" 'Goodbye!'
  pass 'tall 100x35 TTY dashboard stays interactive under errexit'
fi

# Regression: --status counts all managed Iranian mirrors, not only ArvanCloud.
reset_root
cat > "$ROOT/sandbox/etc/apt/sources.list" <<'STATUS_MIRRORS'
deb https://mirror.iranserver.com/ubuntu/ noble main
deb https://ubuntu.pishgaman.net/ubuntu/ noble-updates main
# deb https://mirror.arvancloud.ir/ubuntu/ noble-backports main
STATUS_MIRRORS
run_script --status > "$ROOT/status-output"
assert_contains "$ROOT/status-output" 'Active-looking managed mirror references: 2'
pass '--status counts all active managed mirrors and ignores comments'

# Regression: typing an invalid multi-digit menu choice (e.g. 15) must not
# fall back to activating item 1.
if command -v script >/dev/null 2>&1; then
  printf '15q' | ARVAN_TEST_ROOT="$ROOT/sandbox" \
    ARVAN_TEST_APT_GET="$ROOT/fake-apt-get" TERM=xterm \
    script -q -e -c "bash '$SCRIPT' --menu" /dev/null > "$ROOT/menu-invalid-digits"
  assert_not_contains "$ROOT/menu-invalid-digits" 'Select mirror ('
  assert_contains "$ROOT/menu-invalid-digits" 'Goodbye!'
  pass 'invalid multi-digit menu input does not activate item 1'
fi

printf 'Final result: %d integration tests passed.\n' "$PASS"
