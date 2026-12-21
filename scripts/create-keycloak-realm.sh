#!/bin/bash
usage() {
  cat <<'EOF'
Create (or reuse) the Keycloak realm and the "app" client of an instance, and write the realm's signing key
into the instance .env (for the JWT auth of CouchDB / replication-backend).

Usage:
  ./create-keycloak-realm.sh <instance> [locale] [baseConfig] [--skip-restart]

  locale      default language of the realm; only used (and asked for) when the realm is created
  baseConfig  use baseConfigs/<baseConfig>/realm_config.json instead of the default realm template, if it
              exists; only used when the realm is created

Config (setup.env / environment, or Bitwarden when BWS_ACCESS_TOKEN is set):
  KEYCLOAK_HOST, KEYCLOAK_USER, KEYCLOAK_PASSWORD; SMTP_SERVER, SMTP_PASSWORD (only to create the realm)

Re-running it on an existing instance reuses the realm and repairs what older realm templates lack:
  - the realm-management roles of the "account_manager" role (view-realm, manage-users, manage-realm), needed
    by the app's "Roles & Permissions" admin UI (users have to log out and back in)
  - the admin-only "exact_username" User Profile attribute, which realms upgraded in place to Keycloak 26
    lose (see keycloak/README.md)
  - the "kc-admin-api" default client scope of the "app" client, without which Keycloak 26.8.2 and later
    reject the app's user account management (logged-in users may have to log in again)
  - the "app" client's login security: redirect URIs / web origins still "*" are limited to the instance's
    own domain, PKCE S256 is required and the password grant is turned off. An instance also served under
    other domains needs them added to the "app" client again by hand.
  - the email OTP step of the 2FA flow gets `skipSetup=true`. Run this on every realm before deploying a
    keycloak-aam image with the upstream email OTP plugin, which then switches the step to
    "email-authenticator-no-enrollment" on startup; without it users who never enrolled cannot log in.
  - the role "aam-all-roles" (every role of the app as a child, including roles created since the last run)
    and the default client scope "aam-roles" of the "app" client, which maps it into the app's tokens. This
    is what keeps the roles in the token once "Full scope allowed" of the "app" client is turned off (it is
    removed in Keycloak 27); while the switch is on it changes nothing.
It refuses to create a new realm for an instance that was already set up, or to repoint an instance that uses
another Keycloak. For all instances:
  ./for-each-instance.sh ./create-keycloak-realm.sh
This only visits realms that have an instance folder. Before upgrading to the email OTP plugin, also run the
last two repairs on the other realms of the Keycloak server, from this scripts/ folder:
  bash -c 'source lib/init.sh; source lib/keycloak.sh; repairAllRealms'
which exits with an error if any realm failed. The email OTP flag by hand: admin console > flow > cog next to
the email OTP step > key "skipSetup" = "true".
EOF
  exit "${1:-1}"
}

# The app container generates its own keycloak.json at start from KEYCLOAK_URL / KEYCLOAK_REALM (see
# docker-compose.yml), so this script doesn't write that file.

##############################
# setup
##############################

source "$(dirname "${BASH_SOURCE[0]}")/lib/init.sh"
source "$scriptDir/lib/keycloak.sh"
# --skip-restart is accepted (and ignored: this script changes no running service), stripped from
# "$@" so the positional args stay intact
source "$scriptDir/lib/skip-restart.sh"

##############################
# input
##############################

requireInstance "${1:-}"
# the realm is named after INSTANCE_NAME, don't guess it from the folder name
if [ -z "$(getVar "$path/.env" INSTANCE_NAME)" ]; then
  echo "ERROR: INSTANCE_NAME not set in $path/.env. Abort."
  exit 1
fi
# the domain the instance is served under; instances created before INSTANCE_DOMAIN existed use DOMAIN
instanceDomain=$(getVar "$path/.env" INSTANCE_DOMAIN | tr -d "\"'")
url=$org.${instanceDomain:-$DOMAIN}

locale="${2:-}"
baseConfig="${3:-}"

requireConfig KEYCLOAK_HOST
requireConfig KEYCLOAK_USER
requireConfig KEYCLOAK_PASSWORD

requireCentralKeycloak "$path/.env" || exit 1

##############################
# script
##############################

[ "$(getVar "$path/.env" KEYCLOAK_URL)" == "$KEYCLOAK_HOST" ] || upsertEnv KEYCLOAK_URL "$KEYCLOAK_HOST" "$path/.env"

if ! getKeycloakToken; then
  echo "ERROR: could not authenticate against Keycloak. Abort."
  exit 1
fi

# Whether this instance was already set up against a realm. KEYCLOAK_JWT_KID is only in .env since mid-2026,
# so older instances are recognised by their public key or their CouchDB data.
instanceWasSetUp() {
  ! isPlaceholderValue "$(getVar "$path/.env" KEYCLOAK_JWT_KID)" \
    || ! isPlaceholderValue "$(getVar "$path/.env" REPLICATION_BACKEND_PUBLIC_KEY)" \
    || [ -n "$(ls -A "$path/couchdb/data" 2>/dev/null)" ]
}

# create the realm (idempotent: skip if it already exists). Only a 404 means "missing": a timeout or an
# error status must not lead to creating a realm.
realmStatus=$(getKeycloakRealmStatus "$org")
if [ "$realmStatus" = "200" ]; then
  echo "Keycloak realm '$org' already exists, skipping creation."
elif [ "$realmStatus" != "404" ]; then
  echo "ERROR: could not check Keycloak realm '$org' (HTTP $realmStatus). Abort."
  exit 1
elif instanceWasSetUp; then
  # a fresh, empty realm would lock out every user
  echo "ERROR: Keycloak realm '$org' not found, but this instance was already set up with a realm"
  echo "  (KEYCLOAK_JWT_KID / REPLICATION_BACKEND_PUBLIC_KEY in .env, or CouchDB data). Not creating a new,"
  echo "  empty realm. Check that INSTANCE_NAME matches the realm name. Abort."
  exit 1
else
  echo "Creating Keycloak realm '$org'..."
  if [ -z "$locale" ]; then
    echo "Which should be the default language for Keycloak ('en', 'de', ...)?"
    read -r locale
  fi
  requireConfig SMTP_SERVER
  requireConfig SMTP_PASSWORD

  # take the custom baseConfig realm file or otherwise the default from keycloak folder
  keycloakRealmFile="$ndbSetupDir/keycloak/realm_config.json"
  if [ -n "$baseConfig" ] && [ -f "$ndbSetupDir/baseConfigs/$baseConfig/realm_config.json" ]; then
    keycloakRealmFile="$ndbSetupDir/baseConfigs/$baseConfig/realm_config.json"
  fi
  # add and replace some customized values
  keycloakRealmJson=$(jq \
    --arg realm "$org" \
    --arg locale "$locale" \
    --arg host "$SMTP_SERVER" \
    --arg password "$SMTP_PASSWORD" \
    '.realm = $realm
     | .defaultLocale = $locale
     | .displayName = "Aam Digital - " + $realm
     | .smtpServer.from = "accounts@aam-digital.com"
     | .smtpServer.host = $host
     | .smtpServer.port = "587"
     | .smtpServer.user = "accounts@aam-digital.com"
     | .smtpServer.password = $password' \
    "$keycloakRealmFile")

  if ! kcCreate "" "$keycloakRealmJson" >/dev/null; then
    echo "ERROR: failed to create Keycloak realm '$org'. Abort."
    exit 1
  fi
fi

# create the "app" client (idempotent: reuse existing)
if client=$(getKeycloakClientUuid "$org" app); then
  echo "Keycloak 'app' client already exists ($client), skipping creation."
else
  echo "Creating Keycloak 'app' client..."
  if ! client=$(kcCreate "$org/clients" "$(jq --arg url "https://$url" '.baseUrl = $url | .redirectUris = [$url + "/*"]' "$ndbSetupDir/keycloak/client_config.json")"); then
    echo "ERROR: failed to create Keycloak 'app' client. Abort."
    exit 1
  fi
fi

# persist the realm signing key so create-couchdb.sh can configure JWT auth without any Keycloak access
if ! getKeycloakRealmKey "$org"; then
  echo "ERROR: could not read realm signing key. Abort."
  exit 1
fi
# also adds them to instances set up before they were kept in .env
[ "$(getVar "$path/.env" REPLICATION_BACKEND_PUBLIC_KEY)" == "$publicKey" ] || upsertEnv REPLICATION_BACKEND_PUBLIC_KEY "$publicKey" "$path/.env"
[ "$(getVar "$path/.env" KEYCLOAK_JWT_KID)" == "$kid" ] || upsertEnv KEYCLOAK_JWT_KID "$kid" "$path/.env"

# Repairs for realms created from an older realm template (fresh realms already have all of them).
repairFailed=false
ensureAccountManagerRealmManagementRoles "$org" || repairFailed=true
ensureExactUsernameUserProfileAttribute "$org" || repairFailed=true
ensureAppClientAdminApiScope "$org" "$client" || repairFailed=true
ensureAppClientRedirectRestrictions "$org" "$client" "$url" || repairFailed=true
ensureEmailOtpSkipSetup "$org" || repairFailed=true
ensureAppRolesClientScope "$org" "$client" || repairFailed=true

if [ "$repairFailed" = true ]; then
  echo "Keycloak realm '$org' is configured, but a repair failed (see above)."
  exit 1
fi
echo "Keycloak realm '$org' is configured."
