#!/bin/bash
usage() {
  cat <<'EOF'
Configure CouchDB for an instance: write couchdb.ini, start the database, create the required databases and
apply the _security for the instance's mode.

Usage:
  ./create-couchdb.sh <instance> [--with-permissions] [--skip-restart]

  --with-permissions  replication-backend enforces access, so CouchDB stays internal: _security is admin-only
                      and couchdb.ini has no JWT signing key. CouchDB itself still accepts anonymous requests
                      (no server-wide login requirement), so Fauxton at /db/couchdb/_utils/ works via its own
                      login, same as database-only mode.
                      Without the flag, the mode is detected from COMPOSE_PROFILES in the instance .env (the
                      flag is only needed while setting up an instance whose profile is not switched yet).
                      In database-only mode (CouchDB exposed directly) "user_app" gets access and JWT auth
                      is configured.

Reads everything it needs from the instance .env, no secrets.

Safe to re-run on a live instance, and doubles as the repair of CouchDB's security config: a running CouchDB
is reused (restarted only if couchdb.ini changed), and the config and _security are re-applied for the
current mode. In both modes, any other database without members in its _security (open to any client, e.g.
one created by CouchDB 2.x such as _global_changes) gets the "_admin" role as members, and as admins if
those are empty too. Admins or members that are set, and _users, are left as they are. For all instances with
replication-backend:
  ./for-each-instance.sh --only replication-backend ./create-couchdb.sh
For all instances:
  ./for-each-instance.sh ./create-couchdb.sh
EOF
  exit "${1:-1}"
}

##############################
# setup
##############################

source "$(dirname "${BASH_SOURCE[0]}")/lib/init.sh"
source "$scriptDir/lib/couchdb.sh"

##############################
# parse flags
##############################

# --skip-restart (and $skipRestart), stripped from "$@" so the positional args stay intact
source "$scriptDir/lib/skip-restart.sh"

withPermissions=false
positionalArgs=()
for arg in "$@"; do
  case "$arg" in
    --with-permissions) withPermissions=true ;;
    *) positionalArgs+=("$arg") ;;
  esac
done
set -- "${positionalArgs[@]+"${positionalArgs[@]}"}"

##############################
# input
##############################

requireInstance "${1:-}"

replicationBackendEnabledCheck && withPermissions=true
if [ "$withPermissions" = true ]; then
  echo "Configuring CouchDB for '$org' (with-permissions: replication-backend enforces access)"
else
  echo "Configuring CouchDB for '$org' (database-only: CouchDB exposed directly)"
fi

couchDbUser=$(getVar "$path/.env" COUCHDB_USER)
couchDbPassword=$(getVar "$path/.env" COUCHDB_PASSWORD)

if [ -z "$couchDbUser" ] || [ -z "$couchDbPassword" ]; then
  echo "ERROR: COUCHDB_USER / COUCHDB_PASSWORD missing in $path/.env. Abort."
  exit 1
fi

##############################
# couchdb.ini (JWT signing key)
##############################

# Regenerate from the pristine template each run (the template is static apart from the key placeholders),
# which keeps the substitution idempotent and update-safe even if the key rotated.
#
# [jwt_keys] / jwt_authentication_handler are only meaningful in database-only mode, where the browser
# talks to CouchDB directly and CouchDB must validate the user's Keycloak JWT itself. With replication-backend
# in front (--with-permissions), every client here uses basic auth - CouchDB's own JWT auth is dead config in
# that mode, and a realm role literally named "_admin" would make it a live server-admin bypass (Keycloak's
# realm-role mapper copies realm roles verbatim onto the _couchdb.roles claim CouchDB checks for that). So
# with-permissions uses a template with no [jwt_keys]/[jwt_auth] section and no jwt_authentication_handler.
newIni=$(mktemp)
trap 'rm -f "$newIni"' EXIT
if [ "$withPermissions" = true ]; then
  cp "$ndbSetupDir/couchdb-with-permissions.ini" "$newIni"
else
  kid=$(getVar "$path/.env" KEYCLOAK_JWT_KID)
  publicKey=$(getVar "$path/.env" REPLICATION_BACKEND_PUBLIC_KEY)
  if [ -z "$kid" ] || [ -z "$publicKey" ]; then
    echo "ERROR: KEYCLOAK_JWT_KID / REPLICATION_BACKEND_PUBLIC_KEY missing in $path/.env."
    echo "  Run create-keycloak-realm.sh first. Abort."
    exit 1
  fi
  cp "$ndbSetupDir/couchdb.ini" "$newIni"
  # '|' delimiter avoids clashing with '/' in a base64 key; escape sed-special chars in the value
  escapedKey=$(printf '%s' "$publicKey" | sed 's/[\\&|]/\\&/g')
  sed -i "s|<KID>|$kid|g" "$newIni"
  sed -i "s|<PUBLIC_KEY>|$escapedKey|g" "$newIni"
fi

# Written in place (not replaced), so the bind-mounted file keeps its owner.
iniChanged=false
if ! cmp -s "$newIni" "$path/couchdb.ini"; then
  cat "$newIni" > "$path/couchdb.ini"
  iniChanged=true
  if [ "$withPermissions" = true ]; then
    echo "  ~ wrote couchdb.ini (with-permissions: no JWT signing key)"
  else
    echo "  ~ wrote couchdb.ini (with JWT signing key)"
  fi
else
  echo "  couchdb.ini already up to date"
fi

##############################
# start database + create databases
##############################

echo "Starting CouchDB for '$org'..."
couchdbInitStart || exit 1

# A reused, already-running CouchDB only reads couchdb.ini on startup.
if [ "$DB_REUSED_RUNNING" = true ] && [ "$iniChanged" = true ]; then
  if ! skipRestartNote "docker compose restart couchdb" "$path"; then
    echo "  ~ restarting the running CouchDB to apply couchdb.ini"
    couchdbRestart || exit 1
  fi
fi

# create the required databases (201 = created, 412 = already exists; anything else is a real failure)
for db in _users app report-calculation notification-webhook app-attachments; do
  status=$(couchdbCurl -X PUT "$DB_LOCAL_URL/$db" -o /dev/null -w "%{http_code}")
  if [ "$status" != "201" ] && [ "$status" != "412" ]; then
    echo "ERROR: failed to create database '$db' (HTTP $status). Abort."
    couchdbInitStop
    exit 1
  fi
  echo "  ensured database '$db'"
done

# For a database-only instance CouchDB is exposed directly, so restrict app / app-attachments to the
# "user_app" role. With the replication-backend (--with-permissions) CouchDB is internal and the backend
# enforces access, so _security must be reset to admin-only there instead - explicitly, in both directions,
# not just "skip applying the permissive one". Nothing else clears a permissive _security document once
# written, so a mode switch (e.g. an instance moving from database-only to --with-permissions) would
# otherwise leave the "user_app" grant in place - a direct bypass of replication-backend's permission
# checks, since any client CouchDB itself accepts (via that role) could then reach the database directly.
# replication-backend's own startup checks assert this same invariant.
#
# "admin-only" has to be spelled ["_admin"], not []: CouchDB reads an empty members list as "public", so
# empty arrays would open the database to unauthenticated read/write - reachable via /db/couchdb/.
#
# In the database-only case "user_app" is granted as admin AND member.
# Admin lets the app create Mango indices, required for online-only mode.
adminOnlySecurity='{"admins": { "names": [], "roles": ["_admin"] }, "members": { "names": [], "roles": ["_admin"] } }'
if [ "$withPermissions" = false ]; then
  echo "Applying document-level security (user_app role as admin and member)..."
  couchdbCurl -X PUT "$DB_LOCAL_URL/app/_security" \
    -d '{"admins": { "names": [], "roles": ["user_app"] }, "members": { "names": [], "roles": ["user_app"] } }' >/dev/null
  couchdbCurl -X PUT "$DB_LOCAL_URL/app-attachments/_security" \
    -d '{"admins": { "names": [], "roles": ["user_app"] }, "members": { "names": [], "roles": ["user_app"] } }' >/dev/null
else
  echo "Resetting document-level security to admin-only (replication-backend enforces access)..."
  couchdbCurl -X PUT "$DB_LOCAL_URL/app/_security" -d "$adminOnlySecurity" >/dev/null
  couchdbCurl -X PUT "$DB_LOCAL_URL/app-attachments/_security" -d "$adminOnlySecurity" >/dev/null

  # couchdb.ini no longer has [jwt_keys], but keys once set via the _config API live in CouchDB's own
  # local.ini and survive the rewrite - remove those too.
  for key in $(couchdbCurl "$DB_LOCAL_URL/_node/_local/_config/jwt_keys" | jq -r 'if type == "object" and (has("error") | not) then keys[] else empty end'); do
    echo "  ~ removing runtime-configured jwt_keys/$key"
    couchdbCurl -X DELETE "$DB_LOCAL_URL/_node/_local/_config/jwt_keys/$(jq -rn --arg k "$key" '$k|@uri')" >/dev/null
  done
fi

# CouchDB 3 writes its admin-only default _security ([couchdb] default_security) into a database only when it
# initialises it. A database from CouchDB 2.x (e.g. _global_changes, which 2.x created during setup) keeps an
# empty _security. CouchDB reads empty members as open to any client, anonymous ones included, whatever the
# admins are. So every database without members gets the "_admin" role as its members, in both modes, and the
# same as its admins if those are empty too. Left alone:
# - admins that are set: they may be a deliberate grant. replication-backend's startup check still flags a
#   database that is not admin-only, for a person to review. So are databases whose members are set.
# - _users: CouchDB refuses writes to its _security and protects it itself.
# - app / app-attachments in database-only mode: they get "user_app" above. If that unchecked PUT failed,
#   locking them to admins here would shut every user out.
echo "Restricting databases without members to admins..."
securityFailed=false
if ! allDbs=$(couchdbCurl -f "$DB_LOCAL_URL/_all_dbs") ||
  ! allDbs=$(jq -r 'if type == "array" then .[] else error end' <<<"$allDbs" 2>/dev/null); then
  echo "ERROR: could not list the databases to check their _security."
  securityFailed=true
  allDbs=""
fi
restrictedCount=0
while IFS= read -r db; do
  [ -z "$db" ] || [ "$db" = "_users" ] && continue
  if [ "$withPermissions" = false ] && { [ "$db" = "app" ] || [ "$db" = "app-attachments" ]; }; then
    continue
  fi
  dbPath=$(jq -rn --arg d "$db" '$d|@uri')
  # prints the fixed _security, or nothing if its members are set
  if ! security=$(couchdbCurl -f "$DB_LOCAL_URL/$dbPath/_security") ||
    ! newSecurity=$(jq -r 'def isEmpty: (. // []) | length == 0;
        def adminOnly: {names: [], roles: ["_admin"]};
        if type != "object" then error
        elif (.members.names | isEmpty) and (.members.roles | isEmpty) then
          .members = adminOnly
          | if (.admins.names | isEmpty) and (.admins.roles | isEmpty) then .admins = adminOnly else . end
          | tojson
        else empty end' <<<"$security" 2>/dev/null); then
    echo "ERROR: could not read the _security of database '$db'."
    securityFailed=true
    continue
  fi
  [ -n "$newSecurity" ] || continue
  if ! couchdbCurl -f -X PUT "$DB_LOCAL_URL/$dbPath/_security" -d "$newSecurity" >/dev/null; then
    echo "ERROR: could not restrict database '$db' to admins."
    securityFailed=true
    continue
  fi
  echo "  ~ restricted database '$db' to admins (it had no members, so it was open to any client)"
  restrictedCount=$((restrictedCount + 1))
done <<<"$allDbs"
if [ "$securityFailed" = false ] && [ "$restrictedCount" -eq 0 ]; then
  echo "  none found"
fi

# Remove the temporary init container so the instance starts from a clean, healthchecked state.
# Data in ./couchdb/data is preserved. Bring the instance up afterwards with `docker compose up -d`.
# (A CouchDB that was already running is left running.)
couchdbInitStop

if [ "$securityFailed" = true ]; then
  echo "ERROR: CouchDB for '$org' is configured, but the _security of some databases could not be checked or fixed (see above)."
  exit 1
fi
echo "CouchDB configured for '$org'."
if [ "$withPermissions" = true ] && [ "$DB_REUSED_RUNNING" = true ]; then
  echo "  replication-backend only checks this at startup - restart it to clear earlier CRITICAL warnings:"
  echo "    (cd $path && docker compose restart replication-backend)"
fi
