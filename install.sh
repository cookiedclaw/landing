#!/usr/bin/env bash
# cookiedclaw — one-line install/upgrade.
#
# Usage:  curl -fsSL https://cookiedclaw.com/install.sh | bash
#
# Installs (or upgrades) the gateway binary in ~/.cookiedclaw/bin/.
# Does NOT touch keys.env, systemd units, or identity files — that's
# what `/cookiedclaw:setup` (inside Claude Code) handles after this
# script lands the binary on disk.
#
# Upgrade path: if a CLI-capable binary (>= v0.3.0) is already
# installed, this script delegates to `cookiedclaw-gateway update` so
# there's a single source of truth for the swap/restart logic. Older
# binaries fall through to the in-script download path below.

set -euo pipefail

# ─────────────────────────── ascii splash ────────────────────────────
# Brand moment in the install path, not in the setup skill — saves the
# tokens for everyone who runs `/cookiedclaw:setup` afterwards.
cat <<'COOKIE'

                       .-r T~``~T^ - _
                   _,r`.- '`    `'^= _^a_
                 _*",ryr^g,         __ <`=_
                z` f  gy$@'        ay_~y~.`a,
               4      `~`     w_    ~4PF    T_
              *   _          $@@F            3,
        _ __ y  y@$F   _     `~     _         $  _ _
        F*@Mg$   ~   sF~g$_      _#~~@g,  a-  `yF$@~%
       "L ~~$$      4$ya@@@      $gya@@$  4$F 4@F~ _F
        ~*ggB$       R@@g@'_    _`@@@gP    `  JPygwF
          ~~M@         `   `FN>P'   `         2=~`
             `L   4$3y                 __    yF
              ~y  %7@@               aE-~L  _F
               ~L  `~`        _      R$w*' yF
                `=_          a$$y        _*~
                  `=y_       `~PF      _=~
                     ~=ay_        __w=F`
                         ~~TYrrY^~~`

              cookiedclaw installer 🍪

COOKIE

# ─────────────────────────── helpers ─────────────────────────────────
log()  { printf '[install] %s\n' "$*" >&2; }
die()  { printf '[install] FATAL: %s\n' "$*" >&2; exit 1; }

# sha256 helper — Linux ships `sha256sum`, macOS ships `shasum -a 256`.
sha256_hex() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  else
    die "neither sha256sum nor shasum found — install one"
  fi
}

# ─────────────────────────── platform ────────────────────────────────
UNAME_S="$(uname -s)"
UNAME_M="$(uname -m)"
case "$UNAME_S-$UNAME_M" in
  Linux-x86_64)    PLATFORM="linux-x64"     ;;
  Linux-aarch64)   PLATFORM="linux-arm64"   ;;
  Linux-arm64)     PLATFORM="linux-arm64"   ;;
  Darwin-arm64)    PLATFORM="darwin-arm64"  ;;
  *)
    die "unsupported platform: $UNAME_S-$UNAME_M (need: Linux-x86_64, Linux-aarch64, or Darwin-arm64)"
    ;;
esac

log "platform: $PLATFORM"

command -v curl >/dev/null 2>&1 || die "curl is required but not installed"

# ─────────────────────────── paths ───────────────────────────────────
BIN_DIR="$HOME/.cookiedclaw/bin"
BIN="$BIN_DIR/cookiedclaw-gateway"
mkdir -p "$BIN_DIR"

# ─────────────────────────── delegate to update? ─────────────────────
# If a CLI-capable binary is already there, let its `update` subcommand
# do the work. Single source of truth for the swap/restart logic.
if [ -x "$BIN" ]; then
  CURRENT="$("$BIN" --version 2>/dev/null || true)"
  if printf '%s' "$CURRENT" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    log "existing install: v$CURRENT — delegating to 'cookiedclaw-gateway update'"
    exec "$BIN" update
  fi
  log "existing binary doesn't speak --version (pre-CLI). Upgrading in-place via this script."
fi

# ─────────────────────────── fresh / pre-CLI install ─────────────────
ASSET="cookiedclaw-gateway-$PLATFORM"
BASE="https://github.com/cookiedclaw/cookiedclaw/releases/latest/download"
BIN_URL="$BASE/$ASSET"
SHA_URL="$BASE/$ASSET.sha256"

NEW="$BIN.new"
NEW_SHA="$BIN.sha256.new"
BAK="$BIN.bak"
BAK_SHA="$BIN.sha256.bak"
SHA="$BIN.sha256"

log "downloading $ASSET …"
curl -fsSL --retry 3 --retry-delay 2 --max-time 300 -A "cookiedclaw-install.sh" -o "$NEW" "$BIN_URL"
curl -fsSL --retry 3 --retry-delay 2 --max-time 60  -A "cookiedclaw-install.sh" -o "$NEW_SHA" "$SHA_URL"

EXPECTED="$(awk '{print $1}' "$NEW_SHA")"
ACTUAL="$(sha256_hex "$NEW")"

if [ "$EXPECTED" != "$ACTUAL" ]; then
  rm -f "$NEW" "$NEW_SHA"
  die "sha256 mismatch — expected $EXPECTED, got $ACTUAL. Aborted."
fi
log "sha256 verified: ${ACTUAL:0:16}…"

chmod +x "$NEW"

# Atomic-ish swap. rename() is atomic on the same filesystem.
# .bak retained for one-step rollback (`mv ...{.bak,}` if needed).
if [ -f "$BIN" ];   then mv -f "$BIN" "$BAK"; fi
if [ -f "$SHA" ];   then mv -f "$SHA" "$BAK_SHA"; fi
mv -f "$NEW" "$BIN"
mv -f "$NEW_SHA" "$SHA"

# Verify the new binary speaks --version. If not, we just installed a
# pre-CLI build (e.g., latest release is still <v0.3.0); fall back to
# a generic "installed" message rather than printing "vunknown".
INSTALLED_VERSION="$("$BIN" --version 2>/dev/null || true)"
if printf '%s' "$INSTALLED_VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
  log "installed: v$INSTALLED_VERSION → $BIN"
  VERSION_LABEL="v$INSTALLED_VERSION"
else
  log "installed: $ASSET → $BIN"
  VERSION_LABEL="(pre-CLI release — see ~/.cookiedclaw/bin/cookiedclaw-gateway.sha256 for build identity)"
fi

# ─────────────────────────── restart systemd unit if running ─────────
WAS_UPGRADE=false
[ -f "$BAK" ] && WAS_UPGRADE=true

if [ "$WAS_UPGRADE" = "true" ] \
   && command -v systemctl >/dev/null 2>&1 \
   && systemctl --user is-active cookiedclaw-gateway >/dev/null 2>&1
then
  log "cookiedclaw-gateway.service is active — restarting…"
  if systemctl --user restart cookiedclaw-gateway; then
    log "restart done."
  else
    log "WARN: systemctl restart failed. Binary is on disk; restart manually with:"
    log "        systemctl --user restart cookiedclaw-gateway"
  fi
fi

# ─────────────────────────── final hand-off ──────────────────────────
echo

if [ "$WAS_UPGRADE" = "true" ]; then
  cat <<EOF
✓ cookiedclaw-gateway upgraded — $VERSION_LABEL.

  Rollback (if needed):  mv "$BIN.bak" "$BIN" && systemctl --user restart cookiedclaw-gateway
EOF
else
  cat <<EOF
✓ cookiedclaw-gateway installed at $BIN — $VERSION_LABEL.

NEXT — wire this directory up as your agent workspace:

  1. cd into the directory you want to use as the agent's home
     (somewhere dedicated, like ~/cookiedclaw/)
  2. Open Claude Code from there:  claude
  3. Run:  /cookiedclaw:setup

The setup wizard handles Telegram bot token, identity files, and the
systemd unit. After that you're one \`systemctl --user start cookiedclaw-gateway\`
away from a running daemon.

  Future upgrades:  cookiedclaw-gateway update
                     (or rerun this one-liner — same effect)

EOF
fi
