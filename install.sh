#!/bin/sh
# agentkit installer for Linux and macOS (POSIX sh).
#
#   curl -fsSL <update url>/install.sh | sh
#
# Rendered by `cargo xtask assemble` from release/install.sh.in; ak_baked holds the values of one
# distribution and release. Behaviour: openspec/reference/contracts/self-update.md section 9.
# Input comes only from the environment (and ~/.netrc and git's credential helpers for a download
# that needs a sign-in): AGENTKIT_INSTALL_VERSION,
# AGENTKIT_INSTALL_URL, AGENTKIT_INSTALL_VERSION_URL, AGENTKIT_TOKEN_<HOST>, AGENTKIT_USER_<HOST>,
# AGENTKIT_NO_SETUP, AGENTKIT_HOME, AGENTKIT_GIT, CI. Everything else in the environment (for
# example AGENTKIT_NO_SERVICE) reaches `agentkit setup` unchanged.
# The whole script is functions; the last line calls main, so a truncated download runs nothing.

ak_baked() {
  AK_VERSION='0.1.4'
  AK_DISTRIBUTION='nepocute'
  AK_UPDATE_URL='https://raw.githubusercontent.com/NepoCute-example-org/agentkit/releases'
  AK_VERSION_URL='https://raw.githubusercontent.com/NepoCute-example-org/agentkit/releases/v{version}'
}

# --- output (stderr, ASCII markers, ux.md 8.1) ---------------------------------------------------

ak_init_colour() {
  AK_COLOUR=0
  if [ -t 2 ] && [ -z "${NO_COLOR:-}" ]; then
    AK_COLOUR=1
  fi
}

ak_say() {
  printf '%s\n' "$1" >&2
}

# ak_line <marker> <text>
ak_line() {
  if [ "$AK_COLOUR" = 1 ]; then
    case $1 in
      '+' | '~') _l_code=32 ;;
      '!') _l_code=33 ;;
      x) _l_code=31 ;;
      *) _l_code=2 ;;
    esac
    printf '\033[%sm%s\033[0m %s\n' "$_l_code" "$1" "$2" >&2
  else
    printf '%s %s\n' "$1" "$2" >&2
  fi
}

# Fail: one x line, the EXIT trap removes the temporary folder, exit 1.
ak_fail() {
  ak_line x "$1"
  exit 1
}

# Path for display, with the home folder as ~.
ak_tilde() {
  case $1 in
    "$HOME"/*) printf '%s/%s\n' '~' "${1#"$HOME"/}" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

# --- small helpers -----------------------------------------------------------------------------

ak_random() {
  od -A n -N 8 -t x1 /dev/urandom | tr -d ' \n'
}

ak_cleanup() {
  if [ -n "${AK_TMP:-}" ]; then
    rm -rf "$AK_TMP"
    AK_TMP=''
  fi
}

ak_is_version() {
  # grep matches per line, so a value with a line break is refused first.
  case $1 in
    *'
'*) return 1 ;;
  esac
  printf '%s\n' "$1" | grep -Eq '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
}

ak_json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

# First executable file named $1 in the absolute PATH entries (relative and empty ones skipped).
ak_which() {
  _w_rest=${PATH:-}
  while [ -n "$_w_rest" ]; do
    _w_dir=${_w_rest%%:*}
    case $_w_rest in
      *:*) _w_rest=${_w_rest#*:} ;;
      *) _w_rest='' ;;
    esac
    case $_w_dir in
      /*) ;;
      *) continue ;;
    esac
    if [ -f "$_w_dir/$1" ] && [ -x "$_w_dir/$1" ]; then
      printf '%s\n' "$_w_dir/$1"
      return 0
    fi
  done
  return 0
}

# Canonical path of $1, following symlinks.
ak_realpath() {
  _r_path=$1
  _r_hops=0
  while [ -L "$_r_path" ] && [ "$_r_hops" -lt 40 ]; do
    _r_link=$(readlink "$_r_path") || break
    case $_r_link in
      /*) _r_path=$_r_link ;;
      *) _r_path=${_r_path%/*}/$_r_link ;;
    esac
    _r_hops=$((_r_hops + 1))
  done
  if _r_dir=$(cd -P "${_r_path%/*}" 2>/dev/null && pwd -P); then
    printf '%s/%s\n' "$_r_dir" "${_r_path##*/}"
  else
    printf '%s\n' "$_r_path"
  fi
}

# ak_timeout <seconds> <command>...: runs the command with stdin null, killed after <seconds>.
ak_timeout() {
  _t_secs=$1
  shift
  "$@" </dev/null &
  _t_pid=$!
  (
    sleep "$_t_secs"
    kill "$_t_pid" 2>/dev/null
  ) >/dev/null 2>&1 </dev/null &
  _t_watch=$!
  _t_rc=0
  wait "$_t_pid" || _t_rc=$?
  kill "$_t_watch" 2>/dev/null || true
  return "$_t_rc"
}

# --- step 0: tools and inputs --------------------------------------------------------------------

ak_check_tools() {
  _c_missing=''
  for _c_tool in uname mktemp tar sed grep awk od; do
    if ! command -v "$_c_tool" >/dev/null 2>&1; then
      _c_missing="$_c_missing $_c_tool"
    fi
  done
  if command -v curl >/dev/null 2>&1; then
    AK_HTTP=curl
  elif command -v wget >/dev/null 2>&1 && wget --help 2>&1 | grep -q -- '--https-only'; then
    AK_HTTP=wget
  elif command -v wget >/dev/null 2>&1; then
    # BusyBox wget cannot be limited to HTTPS (SU-40).
    ak_fail "This wget cannot be limited to HTTPS: install curl, then rerun."
  else
    _c_missing="$_c_missing curl"
  fi
  if [ -n "$_c_missing" ]; then
    ak_fail "Missing tools:$_c_missing. Install them, then rerun."
  fi
}

ak_inputs() {
  if [ -z "${HOME:-}" ]; then
    ak_fail "HOME is not set."
  fi
  AK_URL=${AGENTKIT_INSTALL_URL:-$AK_UPDATE_URL}
  AK_VURL=${AGENTKIT_INSTALL_VERSION_URL:-$AK_VERSION_URL}
  case $AK_URL in
    https://?*) ;;
    *) ak_fail "AGENTKIT_INSTALL_URL must be an https:// URL: $AK_URL" ;;
  esac
  case $AK_VURL in
    https://?*) ;;
    *) ak_fail "AGENTKIT_INSTALL_VERSION_URL must be an https:// URL: $AK_VURL" ;;
  esac
  AK_URL=${AK_URL%/}
  AK_WANT=${AGENTKIT_INSTALL_VERSION:-}
  if [ -n "$AK_WANT" ] && ! ak_is_version "$AK_WANT"; then
    ak_fail "AGENTKIT_INSTALL_VERSION must be a version X.Y.Z: $AK_WANT"
  fi
  case ${AGENTKIT_HOME:-/} in
    /*) ;;
    *) ak_fail "AGENTKIT_HOME must be an absolute path: $AGENTKIT_HOME" ;;
  esac
  AK_UA="agentkit/$AK_VERSION ($AK_DISTRIBUTION)"
  AK_BIN="$HOME/.local/bin/agentkit"
}

# ak_version_base <version>: AK_VBASE = the version URL with {version} replaced (9.2).
ak_version_base() {
  _v_base=$AK_VURL
  _v_pat='{version}'
  case $_v_base in
    *"$_v_pat"*)
      _v_pre=${_v_base%%"$_v_pat"*}
      _v_post=${_v_base#*"$_v_pat"}
      _v_base=$_v_pre$1$_v_post
      ;;
  esac
  AK_VBASE=${_v_base%/}
}

# --- step 1: platform ----------------------------------------------------------------------------

ak_platform() {
  AK_OS=$(uname -s)
  AK_CPU=$(uname -m)
  case $AK_CPU in
    x86_64 | amd64) _p_cpu=x86_64 ;;
    aarch64 | arm64) _p_cpu=aarch64 ;;
    *) _p_cpu='' ;;
  esac
  case $AK_OS in
    Linux) _p_os=unknown-linux-musl ;;
    Darwin)
      _p_os=apple-darwin
      # An x86-64 shell under Rosetta on an arm64 Mac gets the native build (SU-24).
      if [ "$_p_cpu" = x86_64 ] && [ "$(sysctl -n sysctl.proc_translated 2>/dev/null || true)" = 1 ]; then
        _p_cpu=aarch64
      fi
      ;;
    *) _p_os='' ;;
  esac
  if [ -z "$_p_cpu" ] || [ -z "$_p_os" ]; then
    ak_fail "agentkit v1 has no build for $AK_OS $AK_CPU"
  fi
  AK_TARGET=$_p_cpu-$_p_os
}

# --- downloads (3.6, 9.10) -----------------------------------------------------------------------

# AK_HOST = host of URL $1; AK_HOSTENV = <HOST> of AGENTKIT_TOKEN_<HOST> (cli.md 6).
ak_host() {
  _h_auth=${1#https://}
  _h_auth=${_h_auth%%/*}
  _h_auth=${_h_auth%%\?*}
  _h_auth=${_h_auth%%#*}
  case $_h_auth in
    \[*)
      AK_HOST=${_h_auth%%]*}]
      _h_port=${_h_auth#"$AK_HOST"}
      _h_port=${_h_port#:}
      ;;
    *:*)
      AK_HOST=${_h_auth%%:*}
      _h_port=${_h_auth#*:}
      ;;
    *)
      AK_HOST=$_h_auth
      _h_port=''
      ;;
  esac
  _h_name=$AK_HOST
  if [ -n "$_h_port" ] && [ "$_h_port" != 443 ]; then
    _h_name=$AK_HOST:$_h_port
  fi
  AK_HOSTENV=$(printf '%s' "$_h_name" | tr 'abcdefghijklmnopqrstuvwxyz' 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' | sed 's/[^A-Z0-9]/_/g')
  # Host asked by `git credential fill`; raw.githubusercontent.com serves private files to the
  # github.com sign-in.
  AK_GITHOST=$_h_name
  if [ "$AK_GITHOST" = raw.githubusercontent.com ]; then
    AK_GITHOST=github.com
  fi
}

ak_netrc_has() {
  [ -f "$HOME/.netrc" ] || return 1
  awk -v h="$1" '{ for (i = 1; i <= NF; i++) { if (m && $i == h) f = 1; m = ($i == "machine") } } END { exit !f }' "$HOME/.netrc"
}

# AK_CRED_TOKEN = the password `git credential fill` gives for AK_GITHOST, asked once per host and
# run (9.10 step 2). No GIT_TERMINAL_PROMPT=0: the user's helper may show its sign-in.
ak_git_credential() {
  if [ "${AK_GIT_ASKED:-}" != "$AK_GITHOST" ]; then
    AK_GIT_ASKED=$AK_GITHOST
    AK_GIT_TOKEN=''
    ak_git_probe
    if [ -n "$AK_GIT_PATH" ]; then
      AK_GIT_TOKEN=$(printf 'protocol=https\nhost=%s\n\n' "$AK_GITHOST" | "$AK_GIT_PATH" credential fill 2>/dev/null | sed -n 's/^password=//p')
    fi
  fi
  AK_CRED_TOKEN=$AK_GIT_TOKEN
  [ -n "$AK_CRED_TOKEN" ]
}

# AK_CRED = token | netrc | '' for the host of the current download (9.10 step 2).
ak_credential() {
  AK_CRED=''
  AK_CRED_TOKEN=''
  AK_CRED_USER=''
  eval "AK_CRED_TOKEN=\${AGENTKIT_TOKEN_$AK_HOSTENV:-}"
  if [ -n "$AK_CRED_TOKEN" ]; then
    eval "AK_CRED_USER=\${AGENTKIT_USER_$AK_HOSTENV:-}"
    AK_CRED=token
  elif ak_netrc_has "$AK_HOST"; then
    AK_CRED=netrc
  elif ak_git_credential; then
    AK_CRED=token
  fi
}

# curl configuration with the credential; printf is a shell built-in, so the secret never
# appears in a process's argv (9.10 step 4).
ak_curl_config() {
  _k_token=$(ak_json_escape "$AK_CRED_TOKEN")
  if [ -n "$AK_CRED_USER" ]; then
    _k_user=$(ak_json_escape "$AK_CRED_USER")
    printf 'user = "%s:%s"\n' "$_k_user" "$_k_token"
  else
    printf 'header = "Authorization: Bearer %s"\n' "$_k_token"
  fi
}

# ak_request <url> <file> <manifest|artifact> <credential>: AK_STATUS = HTTP status, AK_RC = tool exit.
ak_request() {
  AK_RC=0
  if [ "$AK_HTTP" = wget ]; then
    # wget never sends a credential (9.10 step 6); -S prints the status lines.
    if [ "$3" = manifest ]; then
      set -- "$1" "$2" --header='Accept: application/json'
    else
      set -- "$1" "$2"
    fi
    _q_url=$1
    _q_file=$2
    shift 2
    wget --https-only -q -S --max-redirect=5 --timeout=10 --tries=3 -U "$AK_UA" "$@" \
      -O "$_q_file" "$_q_url" 2>"$AK_TMP/wget.log" || AK_RC=$?
    AK_STATUS=$(sed -n 's/^ *HTTP\/[0-9.]* \([0-9][0-9][0-9]\).*/\1/p' "$AK_TMP/wget.log" | tail -n 1)
    AK_STATUS=${AK_STATUS:-000}
    return 0
  fi
  # Size caps of 3.6: manifests 1 MiB, artefacts 64 MiB.
  if [ "$3" = manifest ]; then
    set -- "$1" "$2" "$4" --max-time 10 --max-filesize 1048576 -H 'Accept: application/json'
  else
    set -- "$1" "$2" "$4" --max-time 600 --speed-limit 1 --speed-time 10 --max-filesize 67108864
  fi
  _q_url=$1
  _q_file=$2
  _q_cred=$3
  shift 3
  case $_q_cred in
    token)
      AK_STATUS=$(ak_curl_config | curl --proto '=https' --tlsv1.2 -sSL --retry 3 --max-redirs 5 \
        --connect-timeout 10 -A "$AK_UA" "$@" --config - -o "$_q_file" -w '%{http_code}' "$_q_url") || AK_RC=$?
      ;;
    netrc)
      AK_STATUS=$(curl --proto '=https' --tlsv1.2 -sSL --retry 3 --max-redirs 5 \
        --connect-timeout 10 -A "$AK_UA" "$@" --netrc-optional -o "$_q_file" -w '%{http_code}' "$_q_url") || AK_RC=$?
      ;;
    *)
      AK_STATUS=$(curl --proto '=https' --tlsv1.2 -sSL --retry 3 --max-redirs 5 \
        --connect-timeout 10 -A "$AK_UA" "$@" -o "$_q_file" -w '%{http_code}' "$_q_url") || AK_RC=$?
      ;;
  esac
  AK_STATUS=${AK_STATUS:-000}
}

ak_ok() {
  [ "$AK_RC" = 0 ] && case $AK_STATUS in 2??) true ;; *) false ;; esac
}

ak_download_failed() {
  case $AK_STATUS in
    401 | 403) ak_fail "$AK_HOST refused the download (HTTP $AK_STATUS). Sign in to $AK_GITHOST with git once (for example git clone a private repository you can read there), or set AGENTKIT_TOKEN_$AK_HOSTENV (and AGENTKIT_USER_$AK_HOSTENV for a user name), or add $AK_HOST to ~/.netrc, then rerun." ;;
    404) ak_fail "$1 not found; if $AK_HOST needs credentials, sign in to $AK_GITHOST with git once (for example git clone a private repository you can read there), set AGENTKIT_TOKEN_$AK_HOSTENV or add the host to ~/.netrc" ;;
    000) ak_fail "Could not download $1 ($AK_HTTP exit $AK_RC)" ;;
    2??) ak_fail "Could not download $1 ($AK_HTTP exit $AK_RC)" ;;
    *) ak_fail "Could not download $1 (HTTP $AK_STATUS)" ;;
  esac
}

# ak_get <url> <file> <manifest|artifact>: anonymous first; on 401 or 404 one retry with the
# host's credential (9.10); fails the script on anything but success.
ak_get() {
  ak_host "$1"
  ak_request "$1" "$2" "$3" none
  if ak_ok; then
    return 0
  fi
  case $AK_STATUS in
    401 | 404)
      ak_credential
      if [ -n "$AK_CRED" ]; then
        if [ "$AK_HTTP" = wget ]; then
          ak_fail "install curl to download with credentials"
        fi
        ak_request "$1" "$2" "$3" "$AK_CRED"
        if ak_ok; then
          return 0
        fi
      fi
      ;;
  esac
  ak_download_failed "$1"
}

# --- step 2: manifest ----------------------------------------------------------------------------

ak_manifest() {
  _m_file=$AK_TMP/manifest.json
  if [ -n "$AK_WANT" ]; then
    ak_version_base "$AK_WANT"
    ak_get "$AK_VBASE/release.json" "$_m_file" manifest
  else
    ak_get "$AK_URL/latest.json" "$_m_file" manifest
  fi
  # The pipeline writes both manifests in the canonical layout (4.3, SU-4).
  AK_V=$(sed -n 's/^  "version": "\([0-9.]*\)",$/\1/p' "$_m_file")
  if ! ak_is_version "$AK_V"; then
    ak_fail "The release manifest has no valid version."
  fi
  if [ -n "$AK_WANT" ] && [ "$AK_V" != "$AK_WANT" ]; then
    ak_fail "release.json for $AK_WANT names version $AK_V."
  fi
  _m_lines=$(grep -c "^    \"$AK_TARGET\": {" "$_m_file" || true)
  if [ "$_m_lines" = 0 ]; then
    ak_fail "agentkit $AK_DISTRIBUTION has no build for $AK_OS $AK_CPU"
  fi
  if [ "$_m_lines" != 1 ]; then
    ak_fail "The release manifest lists $AK_TARGET more than once."
  fi
  _m_line=$(grep "^    \"$AK_TARGET\": {" "$_m_file")
  _m_url=$(printf '%s\n' "$_m_line" | sed -n 's/.*"url": "\([^"]*\)".*/\1/p')
  AK_SHA=$(printf '%s\n' "$_m_line" | sed -n 's/.*"sha256": "\([^"]*\)".*/\1/p')
  AK_SIZE=$(printf '%s\n' "$_m_line" | sed -n 's/.*"size": \([0-9]*\).*/\1/p')
  AK_FILE=${_m_url##*/}
  if [ "$AK_FILE" != "agentkit-$AK_V-$AK_TARGET.tar.gz" ]; then
    ak_fail "The release manifest names an unexpected file for $AK_TARGET: $_m_url"
  fi
  if ! printf '%s\n' "$AK_SHA" | grep -Eq '^[0-9a-f]{64}$'; then
    ak_fail "The release manifest has no valid sha256 for $AK_TARGET."
  fi
  case $AK_SIZE in
    '' | 0* | ?????????*) _m_size_ok=0 ;;
    *) if [ "$AK_SIZE" -le 67108864 ]; then _m_size_ok=1; else _m_size_ok=0; fi ;;
  esac
  if [ "$_m_size_ok" != 1 ]; then
    ak_fail "The release manifest has no valid size for $AK_TARGET."
  fi
}

# --- steps 3 to 6: already installed, download, verify, place ------------------------------------

# Returns 0 when BIN already is this version of this distribution (step 3).
ak_current() {
  if [ -L "$AK_BIN" ]; then
    ak_fail "$(ak_tilde "$AK_BIN") is a symlink to $(readlink "$AK_BIN" 2>/dev/null || echo '?'); remove it or update agentkit with the tool that installed it"
  fi
  if [ -d "$AK_BIN" ]; then
    ak_fail "$(ak_tilde "$AK_BIN") is a folder; remove it, then rerun."
  fi
  if [ -f "$AK_BIN" ] && [ -x "$AK_BIN" ]; then
    _n_line=$("$AK_BIN" --version 2>/dev/null </dev/null || true)
    if [ "$_n_line" = "agentkit $AK_V ($AK_TARGET; $AK_DISTRIBUTION)" ]; then
      ak_line '=' "agentkit $AK_V is already installed at $(ak_tilde "$AK_BIN")"
      return 0
    fi
  fi
  return 1
}

ak_download() {
  ak_version_base "$AK_V"
  ak_get "$AK_VBASE/$AK_FILE" "$AK_TMP/$AK_FILE" artifact
  _d_size=$(wc -c <"$AK_TMP/$AK_FILE" | tr -d ' ')
  if [ "$_d_size" != "$AK_SIZE" ]; then
    ak_fail "The download has $_d_size bytes; the release manifest says $AK_SIZE. Nothing was installed."
  fi
}

ak_verify() {
  _s_file=$AK_TMP/$AK_FILE
  if command -v sha256sum >/dev/null 2>&1; then
    _s_sum=$(sha256sum "$_s_file")
  elif command -v shasum >/dev/null 2>&1; then
    _s_sum=$(shasum -a 256 "$_s_file")
  elif command -v openssl >/dev/null 2>&1; then
    _s_sum=$(openssl dgst -sha256 "$_s_file" | sed 's/.*= *//')
  else
    ak_fail "No sha256 tool found (sha256sum, shasum or openssl). Nothing was installed."
  fi
  _s_sum=${_s_sum%% *}
  if [ "$_s_sum" != "$AK_SHA" ]; then
    ak_fail "The download does not match its checksum. Nothing was installed."
  fi
  _s_human=$(awk -v n="$AK_SIZE" 'BEGIN { if (n >= 1048576) printf "%.1f MiB", n / 1048576; else printf "%.1f KiB", n / 1024 }')
  ak_line + "Downloaded agentkit $AK_V ($AK_TARGET, $_s_human, checksum ok)"
}

ak_place() {
  _p_entry=agentkit-$AK_V-$AK_TARGET/agentkit
  if ! tar -xzf "$AK_TMP/$AK_FILE" -C "$AK_TMP" "$_p_entry" 2>/dev/null; then
    ak_fail "Could not extract $_p_entry from $AK_FILE. Nothing was installed."
  fi
  if [ ! -f "$AK_TMP/$_p_entry" ] || [ -L "$AK_TMP/$_p_entry" ]; then
    ak_fail "$AK_FILE holds no agentkit binary. Nothing was installed."
  fi
  _p_dir=${AK_BIN%/*}
  if ! (umask 022 && mkdir -p "$_p_dir"); then
    ak_fail "Could not create $(ak_tilde "$_p_dir")."
  fi
  _p_tmp=$_p_dir/.agentkit-tmp-$(ak_random)
  if ! cp "$AK_TMP/$_p_entry" "$_p_tmp" || ! chmod 0755 "$_p_tmp" || ! mv -f "$_p_tmp" "$AK_BIN"; then
    rm -f "$_p_tmp"
    ak_fail "Could not write $(ak_tilde "$AK_BIN")."
  fi
  ak_line + "Installed $(ak_tilde "$AK_BIN")"
}

# --- steps 7 and 8: PATH -------------------------------------------------------------------------

ak_shell_is() {
  case ${SHELL:-} in
    */"$1") return 0 ;;
  esac
  return 1
}

# ak_add_block <file> <sh|fish>: appends the marked PATH block unless the file has one (9.4).
ak_add_block() {
  if [ -f "$1" ] && grep -q '^# >>> agentkit >>>$' "$1"; then
    return 0
  fi
  if [ "$2" = fish ]; then
    # shellcheck disable=SC2016 # written literally; fish expands it
    _b_body='if not contains -- $HOME/.local/bin $PATH; set -gx PATH $HOME/.local/bin $PATH; end'
  else
    # shellcheck disable=SC2016 # written literally; the login shell expands it
    _b_body='export PATH="$HOME/.local/bin:$PATH"'
  fi
  # A file that does not end in a newline gets one first.
  _b_lead=''
  if [ -s "$1" ] && [ -n "$(tail -c 1 "$1")" ]; then
    _b_lead='
'
  fi
  if ! printf '%s# >>> agentkit >>>\n%s\n# <<< agentkit <<<\n' "$_b_lead" "$_b_body" >>"$1"; then
    ak_fail "Could not write $(ak_tilde "$1")."
  fi
  AK_PATH_ADDED=true
}

ak_path() {
  AK_PATH_ADDED=false
  _a_dir=${AK_BIN%/*}
  case ":$AK_ORIG_PATH:" in
    *":$_a_dir:"* | *":$_a_dir/:"*) return 0 ;;
  esac
  ak_add_block "$HOME/.profile" sh
  if [ -f "$HOME/.bash_profile" ]; then
    ak_add_block "$HOME/.bash_profile" sh
  fi
  if [ -f "$HOME/.bashrc" ] || ak_shell_is bash; then
    ak_add_block "$HOME/.bashrc" sh
  fi
  if command -v zsh >/dev/null 2>&1 || ak_shell_is zsh; then
    ak_add_block "${ZDOTDIR:-$HOME}/.zshenv" sh
  fi
  if command -v fish >/dev/null 2>&1; then
    if ! (umask 022 && mkdir -p "$HOME/.config/fish/conf.d"); then
      ak_fail "Could not create ~/.config/fish/conf.d."
    fi
    ak_add_block "$HOME/.config/fish/conf.d/agentkit.fish" fish
  fi
  # setup runs with BIN on PATH.
  PATH=$_a_dir:$AK_ORIG_PATH
  export PATH
  if [ "$AK_PATH_ADDED" = true ]; then
    ak_line '~' "Added $(ak_tilde "$_a_dir") to your PATH. Open a new terminal to use agentkit."
  fi
}

# Another agentkit earlier on PATH than BIN's folder (SU-37). When BIN's folder was not on PATH,
# the new block puts it first.
ak_other_copies() {
  _o_dir=${AK_BIN%/*}
  case ":$AK_ORIG_PATH:" in
    *":$_o_dir:"* | *":$_o_dir/:"*) ;;
    *) return 0 ;;
  esac
  _o_rest=$AK_ORIG_PATH
  while [ -n "$_o_rest" ]; do
    _o_entry=${_o_rest%%:*}
    case $_o_rest in
      *:*) _o_rest=${_o_rest#*:} ;;
      *) _o_rest='' ;;
    esac
    if [ "$_o_entry" = "$_o_dir" ] || [ "$_o_entry" = "$_o_dir/" ]; then
      return 0
    fi
    if [ -n "$_o_entry" ] && [ -f "$_o_entry/agentkit" ] && [ -x "$_o_entry/agentkit" ]; then
      ak_line '!' "Another agentkit is on your PATH at $_o_entry/agentkit; the one that comes first runs"
      return 0
    fi
  done
}

# --- step 9: receipt -----------------------------------------------------------------------------

ak_receipt() {
  if [ -n "${AGENTKIT_HOME:-}" ]; then
    _e_data=$AGENTKIT_HOME/data
  else
    case ${XDG_DATA_HOME:-} in
      /*) _e_data=$XDG_DATA_HOME/agentkit ;;
      *) _e_data=$HOME/.local/share/agentkit ;;
    esac
  fi
  _e_file=$_e_data/install.json
  _e_now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  _e_bin=$(ak_json_escape "$AK_BIN")
  _e_installed_at=$_e_now
  _e_updated_at=null
  _e_added=$AK_PATH_ADDED
  if [ -f "$_e_file" ]; then
    _e_old_bin=$(sed -n 's/.*"bin_path": *"\([^"]*\)".*/\1/p' "$_e_file" | head -n 1)
    if [ "$_e_old_bin" = "$_e_bin" ]; then
      _e_old=$(sed -n 's/.*"installed_at": *"\([^"]*\)".*/\1/p' "$_e_file" | head -n 1)
      _e_installed_at=${_e_old:-$_e_now}
      _e_old=$(sed -n 's/.*"installed_version": *"\([^"]*\)".*/\1/p' "$_e_file" | head -n 1)
      if [ "$_e_old" != "$AK_V" ]; then
        _e_updated_at="\"$_e_now\""
      else
        _e_old=$(sed -n 's/.*"updated_at": *"\([^"]*\)".*/\1/p' "$_e_file" | head -n 1)
        if [ -n "$_e_old" ]; then
          _e_updated_at="\"$_e_old\""
        fi
      fi
      if grep -q '"path_entry_added": *true' "$_e_file"; then
        _e_added=true
      fi
    fi
  fi
  if ! (umask 077 && mkdir -p "$_e_data"); then
    ak_fail "Could not create $(ak_tilde "$_e_data")."
  fi
  _e_tmp=$_e_data/.agentkit-tmp-$(ak_random)
  if ! (umask 077 && printf '{\n  "schema": 1,\n  "method": "script",\n  "bin_path": "%s",\n  "installed_version": "%s",\n  "installed_at": "%s",\n  "updated_at": %s,\n  "path_entry_added": %s\n}\n' \
    "$_e_bin" "$AK_V" "$_e_installed_at" "$_e_updated_at" "$_e_added" >"$_e_tmp") || ! mv -f "$_e_tmp" "$_e_file"; then
    rm -f "$_e_tmp"
    ak_fail "Could not write $(ak_tilde "$_e_file")."
  fi
}

# --- step 10: git (8.1, 8.3) ---------------------------------------------------------------------

# AK_GIT_STATE = found | missing | too_old, with AK_GIT_VERSION and AK_GIT_PATH.
ak_git_probe() {
  AK_GIT_STATE=missing
  AK_GIT_VERSION=''
  AK_GIT_PATH=''
  if [ -n "${AGENTKIT_GIT:-}" ]; then
    case $AGENTKIT_GIT in
      /*) _g_cand=$AGENTKIT_GIT ;;
      *) _g_cand=$(ak_which "$AGENTKIT_GIT") ;;
    esac
  else
    _g_cand=$(ak_which git)
  fi
  if [ -z "$_g_cand" ] || [ ! -f "$_g_cand" ] || [ ! -x "$_g_cand" ]; then
    return 0
  fi
  # The macOS stub opens an install dialog when no developer tools exist (SU-18).
  if [ "$AK_OS" = Darwin ] && [ "$(ak_realpath "$_g_cand")" = /usr/bin/git ]; then
    if ! _g_dev=$(ak_timeout 5 /usr/bin/xcode-select -p 2>/dev/null) || [ ! -f "$_g_dev/usr/bin/git" ]; then
      return 0
    fi
  fi
  if ! _g_out=$(ak_timeout 5 env LC_ALL=C "$_g_cand" --version 2>/dev/null); then
    return 0
  fi
  AK_GIT_VERSION=$(printf '%s\n' "$_g_out" | sed -n '1s/^git version \([0-9][0-9]*\.[0-9][0-9]*\(\.[0-9][0-9]*\)\{0,1\}\).*/\1/p')
  if [ -z "$AK_GIT_VERSION" ]; then
    return 0
  fi
  AK_GIT_PATH=$_g_cand
  _g_major=${AK_GIT_VERSION%%.*}
  _g_minor=${AK_GIT_VERSION#*.}
  _g_minor=${_g_minor%%.*}
  if [ "$_g_major" -lt 2 ] || { [ "$_g_major" -eq 2 ] && [ "$_g_minor" -lt 31 ]; }; then
    AK_GIT_STATE=too_old
  else
    AK_GIT_STATE=found
  fi
}

ak_git_hint() {
  if [ "$AK_OS" = Darwin ]; then
    printf '%s\n' 'xcode-select --install'
  elif command -v apt-get >/dev/null 2>&1; then
    printf '%s\n' 'sudo apt install git'
  elif command -v dnf >/dev/null 2>&1; then
    printf '%s\n' 'sudo dnf install git'
  elif command -v pacman >/dev/null 2>&1; then
    printf '%s\n' 'sudo pacman -S git'
  else
    printf '%s\n' 'install git with your package manager'
  fi
}

ak_git() {
  ak_git_probe
  case $AK_GIT_STATE in
    found)
      ak_line '=' "git: system git $AK_GIT_VERSION"
      ;;
    missing)
      ak_line '!' "git: no git >= 2.31 found. agentkit uses its built-in git: public repositories need nothing; for private HTTPS ones sign in with agentkit auth login <host>."
      ak_say "  Install git for agentkit init, release and publish: $(ak_git_hint)"
      ;;
    too_old)
      ak_line '!' "git: git $AK_GIT_VERSION at $AK_GIT_PATH is older than 2.31. agentkit uses its built-in git."
      ak_say "  Public repositories need nothing; for private HTTPS ones sign in with agentkit auth login <host>."
      ak_say "  Install git for agentkit init, release and publish: $(ak_git_hint)"
      ;;
  esac
}

# --- step 11: setup (9.5) ------------------------------------------------------------------------

ak_setup() {
  if [ "${AGENTKIT_NO_SETUP:-}" = 1 ]; then
    ak_line '=' "Skipped agentkit setup (AGENTKIT_NO_SETUP=1). Run it later: agentkit setup"
    return 0
  fi
  # The binary is installed: Ctrl+C now belongs to setup, and the script still exits 0 (SU-20).
  trap ':' INT TERM
  _u_rc=0
  if [ -t 2 ] && [ -z "${CI:-}" ] && (: </dev/tty) 2>/dev/null; then
    ak_say "Running agentkit setup"
    "$AK_BIN" setup </dev/tty || _u_rc=$?
  else
    ak_say "Running agentkit setup --yes"
    "$AK_BIN" setup --yes </dev/null || _u_rc=$?
  fi
  case $_u_rc in
    0 | 130) ;;
    *) ak_line '!' "agentkit setup did not finish (exit $_u_rc). Run it again: agentkit setup" ;;
  esac
}

# --- main ----------------------------------------------------------------------------------------

main() {
  set -eu
  ak_baked
  ak_init_colour
  AK_TMP=''
  AK_ORIG_PATH=${PATH:-}
  ak_say "agentkit installer ($AK_DISTRIBUTION distribution)"
  ak_check_tools
  ak_inputs
  ak_platform
  AK_TMP=$(mktemp -d) || ak_fail "Could not create a temporary folder."
  trap ak_cleanup EXIT
  trap 'ak_cleanup; exit 1' INT TERM
  ak_manifest
  if ! ak_current; then
    ak_download
    ak_verify
    ak_place
  fi
  ak_cleanup
  ak_path
  ak_other_copies
  ak_receipt
  ak_git
  ak_setup
  exit 0
}

main
