#!/usr/bin/env bash
#
# Runs one bot against the shims and records the requests it would have sent.
#
# The bot is copied into a throwaway sandbox first. Every bot begins with
# `cd "$(dirname "$0")"`, so running one in place would let it write history
# files, download media and mutate state inside the real repo. Nothing here
# touches ~/Documents/Git/<bot> after the initial copy.

set -uo pipefail

HARNESS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="${BOT_REPO_ROOT:-$HOME/Documents/Git}"

BOT="${1:?usage: run-bot.sh <bot-name> [output-dir]}"
OUT_DIR="${2:-${HARNESS_ROOT}/goldens/${BOT}}"

# Locate the bot's entry point: most are post.sh, two are not
SRC="${REPO_ROOT}/${BOT}"
[ -d "$SRC" ] || { echo "No such bot repo: $SRC" >&2; exit 1; }

# Locate the bot's entry point. Most are post.sh; the rest are named for what
# they do. Ordered most-common first, and `poster.sh` before `mastobot.sh` so
# that a bot carrying both -- a rename not yet cleaned up -- runs the new one.
ENTRY=""
for candidate in post.sh bot.sh poster.sh mastobot.sh; do
    [ -f "${SRC}/${candidate}" ] && ENTRY="$candidate" && break
done
[ -n "$ENTRY" ] || { echo "No entry script found in $SRC" >&2; exit 1; }

# Sandbox: copy the bot somewhere disposable, excluding the git metadata and
# any large media that the shims will supply instead. `/images/` is anchored
# to the repo root: it is sierra-screenshots' local copy of what lives in S3,
# hundreds of megabytes the bot never reads.
SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/botharness.${BOT}.XXXXXX")
trap 'rm -rf "$SANDBOX"' EXIT
rsync -a --exclude '.git' --exclude '*.mp4' --exclude '*.m4v' \
      --exclude '*.mp3' --exclude '*.wav' --exclude 'clips/' --exclude '/images/' \
      "${SRC}/" "${SANDBOX}/" 2>/dev/null || cp -R "${SRC}/." "${SANDBOX}/"

# Seed any per-bot state the fixtures provide (files.txt, history.txt, config)
STATE="${HARNESS_ROOT}/fixtures/${BOT}/state"
[ -d "$STATE" ] && cp -R "${STATE}/." "${SANDBOX}/"

# Inject test credentials, so the sandboxed copy never needs the real ones.
#
# Two mechanisms, because converted and unconverted bots coexist during the
# migration:
#
#   A converted bot calls load_secrets, which reads BOT_SECRETS_FILE. Pointing
#   that at the fixture below is enough, and the bot's own source is untouched.
#
#   An unconverted bot still has its credentials inline, so those lines are
#   rewritten in the sandboxed copy. Placeholder-style values are replaced too,
#   so a bot shipping {{MASTODON_TOKEN}} still runs.
#
# The two must agree. fixtures/secrets.env carries exactly the values this sed
# injects -- see the comment at the top of that file -- so that converting a
# bot does not, by itself, change what it sends.
CONF="${HARNESS_ROOT}/fixtures/${BOT}/config.env"
[ -f "$CONF" ] && . "$CONF"

export BOT_SECRETS_FILE="${HARNESS_ROOT}/fixtures/secrets.env"

# BLUESKY_HANDLE and BLUESKY_USERNAME are deliberately not rewritten: several
# bots carry a literal placeholder there, and it reaches the wire. Their
# goldens record {{BLUESKY_HANDLE}} and USERNAME_HERE as sent.
sed -i.bak \
    -e 's|^MASTODON_TOKEN=.*|MASTODON_TOKEN="test-mastodon-token"|' \
    -e 's|^MASTODON_SERVER=.*|MASTODON_SERVER="https://mastodon.social"|' \
    -e 's|^BLUESKY_APP_PASSWORD=.*|BLUESKY_APP_PASSWORD="test-app-password"|' \
    -e 's|^BLUESKY_PASSWORD=.*|BLUESKY_PASSWORD="test-app-password"|' \
    "${SANDBOX}/${ENTRY}" && rm -f "${SANDBOX}/${ENTRY}.bak"

# Vendor the library into the sandbox, so a converted bot can source it
# whether or not the copy in its own repo is current. This is what lets a bot
# be converted and verified before the vendored copy is synced to it.
if [ -d "${HARNESS_ROOT}/lib/botlib" ]; then
    mkdir -p "${SANDBOX}/lib"
    cp -R "${HARNESS_ROOT}/lib/botlib" "${SANDBOX}/lib/"
fi

# Fresh capture directory
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

export HARNESS_CAPTURE="$OUT_DIR"
export HARNESS_FIXTURES="${HARNESS_ROOT}/fixtures"
export HARNESS_BOT="$BOT"
export HARNESS_FROZEN_TIME="${HARNESS_FROZEN_TIME:-2026-01-15T12:00:00Z}"

# Shims first on PATH. They are real files, so `command -v` preflight checks
# in the bots still succeed.
#
# The common package prefixes are appended, because the harness is often run
# from an environment with a minimal PATH -- an editor, a CI job, an agent --
# where Homebrew's bin is absent and ffmpeg/ffprobe/aws cannot be found. The
# bots then fail their preflight and capture nothing, which looks exactly like
# a regression. Appending rather than prepending leaves the caller's own
# choices ahead of these.
export PATH="${HARNESS_ROOT}/shims:${PATH}:/opt/homebrew/bin:/usr/local/bin:/opt/local/bin"

# Pin the locale the way BOUS does, so character counting matches production
if locale -a 2>/dev/null | grep -qxi 'C\.UTF-*8'; then
    export LC_ALL="C.UTF-8"
else
    export LC_ALL="en_US.UTF-8"
fi

# Run the bot, capturing its own output alongside the requests
(
    cd "$SANDBOX" || exit 1
    bash "./${ENTRY}"
) > "${OUT_DIR}/stdout.txt" 2> "${OUT_DIR}/stderr.txt"
BOT_EXIT=$?

printf '%s\n' "$BOT_EXIT" > "${OUT_DIR}/exit-code.txt"
# Drop the sequence counter and the per-request lock directories the curl
# shim creates to claim its number, so the capture holds only .request files
rm -f "${OUT_DIR}/.seq"
rm -rf "${OUT_DIR}"/.seq.*

REQ_COUNT=$(ls "${OUT_DIR}"/*.request 2>/dev/null | wc -l | tr -d ' ')
printf '%-22s exit=%-3s requests=%-3s' "$BOT" "$BOT_EXIT" "$REQ_COUNT"
if grep -q '^HARNESS: no fixture' "${OUT_DIR}/stderr.txt" 2>/dev/null; then
    MISSING=$(grep -c '^HARNESS: no fixture' "${OUT_DIR}/stderr.txt")
    printf '  [%s unmatched endpoint(s)]' "$MISSING"
fi
printf '\n'
exit 0
