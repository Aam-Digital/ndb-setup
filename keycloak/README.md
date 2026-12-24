# Keycloak

The shared Keycloak server for all instances ([`docker-compose.yml`](docker-compose.yml)), plus the realm
and client templates the setup scripts create each instance's realm from
([`realm_config.json`](realm_config.json), [`client_config.json`](client_config.json)).

Changing `realm_config.json` only affects newly created realms. Existing realms are brought in line by
re-running [`create-keycloak-realm.sh`](../scripts/create-keycloak-realm.sh) for them, which repairs the
settings it knows about (see its header):

```bash
./scripts/for-each-instance.sh ./scripts/create-keycloak-realm.sh
```

## Service account of the setup scripts

The setup scripts authenticate as the client `ndb-setup` in the `master` realm, not as a person or the shared
`admin` user. Personal admin accounts require OTP, which a script cannot answer. Create the client once per
Keycloak server, in the Admin Console with realm `master` selected:

1. Clients → Create client: Client ID `ndb-setup`, "Client authentication" on. As authentication flow, enable
   only "Service accounts roles".
2. Client scopes → Add client scope → `kc-admin-api`, as "Default". Without it, Keycloak 26.8.2 and later
   answer every Admin API call with HTTP 401.
3. Service accounts roles → Assign role → the **realm role** `admin`. The scripts create realms and also repair
   existing ones, for which `create-realm` is not enough: it only covers realms the client created itself.
4. Credentials → copy the client secret and store it as `KEYCLOAK_SETUP_CLIENT_SECRET` in Bitwarden Secrets
   Manager, or in the server's `setup.env`.

The secret gives full access to every realm. Regenerating it under "Credentials" revokes the old one.

## Upgrading Keycloak (e.g. 23 → 26)

The upgrade is an in-place upgrade of the existing Keycloak Postgres DB, migrated automatically on the first
start of the new version. It is **irreversible** (no downgrade), so back up first:

1. Stop the Keycloak container.
2. Snapshot / `pg_dump` the Keycloak Postgres volume
   (rollback = restore the snapshot + pin the previous image tag).
3. Bump the image tag (here in `docker-compose.yml`, or `charts/aam-keycloak/values.yaml` for Helm) and
   start it — the DB migrates on boot.
4. Re-run `create-keycloak-realm.sh` for all instances (see above).

Keycloak 26 specifics:

- **`sub` claim:** restored automatically — the migration adds the `basic` client scope (which carries the
  `sub` mapper) to existing clients; fresh realms get the explicit `sub` mapper from `client_config.json`.
  Exception: if a realm *already* has a `basic` client scope, Keycloak skips this — add the Subject (`sub`)
  and `auth_time` protocol mappers manually. Realms created before Keycloak 25 have no `basic` scope.
- **`exact_username`:** custom User Profile attributes are outside the automatic migration, so upgraded
  realms lose the declaration of this attribute (the entity id linked to a user account; existing values are
  kept). Step 4 re-declares it — view-able by admin + user, edit-able by admins only, since a user changing
  their own linked id would be a permission-escalation loophole. Realms without an instance directory are
  not covered by step 4; add the attribute via the Admin Console there (Realm settings → User profile).
- **`kc-admin-api` (26.8.2 and later):** the Admin REST API only accepts tokens that carry this built-in
  client scope. The app uses that API with the user's token for user account management, so the `app`
  client needs it as a default client scope. The upgrade creates the scope in every realm but gives it only
  to Keycloak's own admin clients. Step 4 adds it to the `app` client. The `aam-backend` client gets it from
  the client definition of aam-services once the instance runs a release whose definition has it:
  `enable-backend.sh` then imports the definition again, because the client lacks one of its default client
  scopes. Until all realms are repaired, Keycloak can run with `--spi-admin--audience-check-enabled=false`,
  which turns the check off.
