#!/usr/bin/env bash
# Renders mongooseim.toml from the template using environment variables, then hands over to the
# image's own /start.sh (which picks up /member/mongooseim.toml).
set -euo pipefail

TEMPLATE=/templates/mongooseim.toml.tmpl
OUT=/member/mongooseim.toml

VARS=(XMPP_DOMAIN POSTGRES_HOST POSTGRES_DB POSTGRES_USER POSTGRES_PASSWORD
      MONGOOSEIM_ADMIN_USER MONGOOSEIM_ADMIN_PASSWORD XMPP_ROOM_OWNER)

# Escape characters that are special in a sed replacement (we use | as the delimiter).
escape() { printf '%s' "$1" | sed -e 's/[\\|&]/\\&/g'; }

args=()
for v in "${VARS[@]}"; do
  if [ -z "${!v:-}" ]; then
    echo "entrypoint: required environment variable $v is not set" >&2
    exit 1
  fi
  # Values land inside TOML basic strings ("..."), where " and \ are special, and must not be
  # re-substituted or confused with placeholders. Reject rather than escape: simpler and safer.
  case "${!v}" in
    *\"* | *\\* | *[[:cntrl:]]* | *'{{'* | *'}}'*)
      echo "entrypoint: $v contains a forbidden character (\", \\, {{, }} or a control character)" >&2
      exit 1 ;;
  esac
  args+=(-e "s|{{$v}}|$(escape "${!v}")|g")
done

# Optional settings (ADR-035), checked against fixed patterns, so nothing odd reaches the TOML.
MIM_LOGLEVEL=${MIM_LOGLEVEL:-warning}
case "$MIM_LOGLEVEL" in
  error | warning | notice | info) ;;
  *) echo "entrypoint: MIM_LOGLEVEL must be error, warning, notice or info" >&2; exit 1 ;;
esac
MIM_MAX_USERS=${MIM_MAX_USERS:-}
if [ -z "$MIM_MAX_USERS" ]; then
  max_users='"infinity"'
elif [[ "$MIM_MAX_USERS" =~ ^[1-9][0-9]{0,8}$ ]]; then
  max_users=$MIM_MAX_USERS
else
  echo "entrypoint: MIM_MAX_USERS must be a whole number from 1 to 999999999, or empty" >&2
  exit 1
fi
args+=(-e "s|{{MIM_LOGLEVEL}}|$MIM_LOGLEVEL|g" -e "s|{{MIM_MAX_USERS}}|$max_users|g")

mkdir -p /member
sed "${args[@]}" "$TEMPLATE" > "$OUT"

# The image's vm.args uses the public cookie "mongooseim", and its start script never applies CLUSTER_COOKIE.
# A random cookie per start (single node; mongooseimctl reads the same file) means no other container on the
# network can connect to the Erlang node (ADR-035).
cookie=$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')
# Read first: after a restart the image's vm.args can be a link to /member/vm.args itself.
vm_args=$(cat /usr/lib/mongooseim/etc/vm.args)
printf '%s\n' "$vm_args" | sed -E "s/^-setcookie .*/-setcookie ${cookie}/" > /member/vm.args.new
mv /member/vm.args.new /member/vm.args
if ! grep -q "^-setcookie ${cookie}$" /member/vm.args; then
  echo "entrypoint: could not set the Erlang cookie" >&2
  exit 1
fi

# Check non-comment lines only (comments may mention {{PLACEHOLDERS}}).
if grep -nv '^[[:space:]]*#' "$OUT" | grep -q '{{'; then
  # Print placeholder names only — never whole lines, which could contain secrets.
  echo "entrypoint: unreplaced placeholders remain in $OUT:" >&2
  grep -v '^[[:space:]]*#' "$OUT" | grep -o '{{[A-Za-z_]*}}' | sort -u >&2
  exit 1
fi

exec /start.sh
