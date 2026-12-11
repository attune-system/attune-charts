# Attune chart

This chart installs the Attune platform, including these components:

- API, executor, notifier, supervisor, and web Deployments
- Action-worker and sensor-worker pools
- Optional bundled PostgreSQL and RabbitMQ StatefulSets
- Migration, bootstrap-user, and pack-initialization Jobs
- Shared claims or RWX-free object storage for packs, runtime environments, and artifacts

The chart defaults target a small single-node k3s cluster. All platform
Deployments use one replica, and shared claims use `ReadWriteOnce`.

Chart `0.11.12` targets Attune `0.11.6` and core pack `1.0.13`, using the
independently versioned `core-1.0.13` init-packs image. Defaults pin the published
AMD64/ARM64 image indexes from release commit
`e7a6f01ff13bed8eac1837d42d0cee6ecb55e0e0`, including the compatible injected
agent and init-user helper. [Published provenance](../../docs/published-images-0.11.6.json)
records index/child/config digests, source labels and the canonical core archive
digest for this release.
Digests override tags;
changing `global.imageTag` alone does not replace pinned binaries. Clear or replace
the corresponding digest for an explicit image override. Keep API and agent code
aligned. See [worker compatibility](#native-core-107-worker-compatibility).

Pack publication requires an existing registrar-authorized deployment token in
the Secret selected by `corePack.deploymentTokenSecret` and
`corePack.deploymentTokenKey`. The chart does not create or grant that token.
Do not enable the separate managed-runtime gate merely to permit publication.

Attune uses native PostgreSQL partitions and cache maintenance, not TimescaleDB.

The bundled services use digest-pinned PostgreSQL `18.6-alpine` and RabbitMQ
`4.3.6-management-alpine` images. Value overrides can replace either pin.
PostgreSQL 16 data requires a logical backup and restore into PostgreSQL 18.
The chart does not run `pg_upgrade` or copy database files.

### Upgrading encrypted data to Attune 0.10.1

Existing installations with encrypted data from before `0.10.1` require the
[offline encryption conversion procedure](https://github.com/attune-system/attune/blob/v0.10.1/docs/deployment/encryption-fingerprint-remediation.md#offline-upgrade-procedure).
This is not an unattended rolling upgrade. Back up the database and matching
file/object storage, rehearse conversion on a restored copy, and stop all service
and external writers. Apply the release's forward migration and run the explicit
`attune-encryption-convert` tool before starting the new workloads.

The chart does not stop all writers or run this conversion for you. Keep the
existing master secret unchanged during conversion; changing it is not a
substitute for conversion. Follow the procedure's verification and temporary
database-role requirements. After conversion, reverting only the image tag is
unsafe; recovery requires matching data, storage, and binaries. Fresh installations
do not need conversion.

### TimescaleDB upgrade boundary

This release supports fresh native PostgreSQL installations, not conversion
of populated TimescaleDB installations. A read-only `pre-upgrade` Job rejects
the TimescaleDB extension on bundled, CloudNativePG, and external databases.
It runs before database provisioning, migrations, and workload changes.
Failed connections and PostgreSQL versions older than 16 also stop the upgrade.

Do not use `--no-hooks`, drop the extension to bypass this check, or reuse a
TimescaleDB data PVC with the stock image. Preserve existing databases and
backups until a separate conversion procedure has been designed and tested.
Generate new CNPG manifests in a new output directory. The generator refuses
directories containing `timescaledb.yaml`, even with `--force`.

The only valid PostgreSQL major-upgrade value pairs are `refuse+complete` and
`startFresh+cutover`. Fresh installs use `refuse+complete` and do not render the
major preflight hook. Keep `refuse+complete` for later PostgreSQL 18 upgrades.

### Upgrade bundled PostgreSQL 16 to 18

This procedure applies only to a native PostgreSQL StatefulSet bundled with
this chart. It does not convert a pre-0.8.0 Attune TimescaleDB schema. It requires
downtime for both stages and the restore between them.

Before the cutover:

- Verify that the current database is PostgreSQL 16 and that the old bundled
  StatefulSet runtime uses `PGDATA=/var/lib/postgresql/data/pgdata`. The new
  guard mounts the PVC root at `/var/lib/postgresql`, where it sees the same
  version marker at `/var/lib/postgresql/pgdata/PG_VERSION`.
- Create a logical backup, include the application role needed by restored
  object ownership, and test the complete restore procedure on PostgreSQL 18.
- Take a storage snapshot or equivalent backup of the PostgreSQL PVC.
- Verify the administrator Secret mappings and access to the runtime Secret.
- Confirm that the cluster can pull the pinned PostgreSQL image and has enough
  free PVC capacity for a second database directory.
- Finish any `sharedVolume` to `object` storage cutover first. The chart rejects
  both cutovers in one Helm upgrade.
- Drain RabbitMQ and save any broker definitions you intend to recreate. The
  cutover starts RabbitMQ 4 with a fresh store; queued messages and definitions
  in the RabbitMQ 3 store are discarded.

Use the same complete values file on both commands. Do not use
`--reuse-values`. It can retain `startFresh+cutover` after the first stage and
leave Attune scaled down.

Start the cutover:

```bash
helm upgrade attune attune/attune \
  --namespace attune \
  --values values.yaml \
  --set database.postgresql.majorUpgradePolicy=startFresh \
  --set database.postgresql.majorUpgradeStage=cutover \
  --set rabbitmq.majorUpgradePolicy=startFresh \
  --wait \
  --timeout 20m
```

The pre-upgrade Job accepts the old PostgreSQL 16 server or an already-started
PostgreSQL 18 server. Helm then scales every Attune Deployment to zero, blocks
the ordinary PostgreSQL Service, and starts PostgreSQL 18 in
`/var/lib/postgresql/18/docker`. RabbitMQ starts version 4 against its fresh
`mnesia-v4` directory. The chart suppresses database provisioning, migrations,
bootstrap Jobs, and storage migration Jobs during this stage.

Keep Attune down. Restore the tested logical backup through
`<release>-attune-postgresql-maintenance`. The restore procedure must recreate
or preserve the configured application role and object ownership. Verify the
restored row counts, extensions, schema ownership, and application role access
before continuing.

Complete the cutover:

```bash
helm upgrade attune attune/attune \
  --namespace attune \
  --values values.yaml \
  --set database.postgresql.majorUpgradePolicy=refuse \
  --set database.postgresql.majorUpgradeStage=complete \
  --set rabbitmq.majorUpgradePolicy=refuse \
  --wait \
  --wait-for-jobs \
  --timeout 20m
```

The second preflight proves PostgreSQL 18 through the maintenance Service before
any mutating hook runs. Bundled database provisioning, migrations, `init-user`,
`init-packs`, and storage migration Jobs also use that Service. The ordinary
application Service becomes routable only after Helm applies the complete
stage.

If either stage fails, keep ingress and producers stopped, inspect the failed
Job or PostgreSQL Pod, fix the cause, and retry the same command. Do not switch
stages to bypass a failure. Do not use Helm automatic rollback across this
cutover. After writes reach PostgreSQL 18, rollback requires stopping writes and
restoring the PostgreSQL 16 database and PVC snapshot as one tested operation.
The chart keeps the old PostgreSQL 16 directory, but that directory is not a
rollback guarantee.

RabbitMQ major-version handling is separate. This PostgreSQL procedure does not
migrate RabbitMQ definitions or queued messages. The chart does not install or
generate a RabbitMQ operator.

## Install on k3s

Create the runtime Secret before installing the chart. Keep this Secret out of
the Helm values stored by Rancher. The required keys are listed under
[Use pre-created Kubernetes Secrets](#use-pre-created-kubernetes-secrets).

Set only Secret names and non-secret settings in your values file:

```yaml
security:
  existingSecret: attune-runtime

web:
  config:
    apiUrl: ""
    wsUrl: ""
  ingress:
    enabled: false
```

Attune `0.6.0` starts with the known bootstrap password `TestPass123!`. Keep
ingress disabled for the first login.

When upgrading from chart `0.5.4` or older, copy the chart-managed
`<release>-attune-secrets` Secret to a separately named Secret before the
upgrade, then set `security.existingSecret` to the new name. Chart `0.6.0` no
longer renders the old Secret, so Helm removes that managed resource during the
upgrade.

Keep `apiUrl` and `wsUrl` empty when one public host fronts the chart. The web
client derives `wss://<current-host>/ws`, and the web nginx forwards `/ws` to
the internal notifier Service on port `8081`. Set `web.config.wsUrl` only when
the notifier is deliberately exposed through another public origin.

The CLI uses the same public origin for watched commands. Override it with
`--notifier-url` or `ATTUNE_NOTIFIER_WS_URL`; both values are WebSocket base
URLs, so use `wss://attune.example.com` rather than appending `/ws`.

The web nginx and nginx-ingress defaults disable proxy buffering and allow one
hour of inactivity for API streams. Preserve the
`nginx.ingress.kubernetes.io/proxy-*` annotations when adding custom ingress
annotations. PostgreSQL leases limit execution-log streams to 100 across all
API Pods and 5 per signed identity by default. Each API Pod renews its leases
every 10 seconds. PostgreSQL recovers leases from a crashed Pod after 45
seconds. `leaseSeconds` must exceed twice `heartbeatSeconds`, which gives a
scheduled renewal a full heartbeat interval before the API's conservative
local lease-loss deadline. Configure these values with
`api.executionLogStreams`.

### Supply the deployment credential

For an existing database, provide an already issued integration token whose
identity is authorized to publish the core pack. The setup generator accepts it
through `ATTUNE_SETUP_BOOTSTRAP_TOKEN` and puts it in a separate
`<release>-deployment` Secret. It never creates a token or grants permissions.
The token is not included in Helm values or `credentials.state`, and is not
injected into ordinary application Pods. Re-supply it when regenerating manifests
if you want that Secret included in `secrets.yaml` again.

For a fresh database, no valid token exists before the administrator is created.
Keep ingress disabled and use this staged procedure:

1. Apply the generated namespace, Secrets and database manifests. Start the Helm
   installation below in one terminal. The API and web can become ready before
   pack publication; the publication Job waits for the deployment Secret.
2. In another terminal, port-forward `service/attune-attune-web` on port 8080.
   Sign in as the initial administrator, change the bootstrap password, and issue
   an integration token with the registrar authority required to publish core.
   Save the token, without a trailing newline, in a private mode-0600 file outside
   the repository. Do not put the token in a command argument or shell history.
3. Create the credential Secret from that file. With the generator's default
   release name, run:

   ```bash
   kubectl --namespace attune create secret generic attune-deployment \
     --from-file=ATTUNE_BOOTSTRAP_TOKEN=/private/path/deployment-token
   ```

4. If the publication deadline elapsed while provisioning the token, retry with
   `helm upgrade` using the same values and
   `--set corePack.requiredOnUpgrade=true --wait --wait-for-jobs --timeout 20m`.
   This reruns authenticated publication and requires the target core release
   and content readiness. Inspect both Jobs before enabling ingress.

For hand-written values, select this dedicated Secret with
`corePack.deploymentTokenSecret: attune-deployment`. Retain the token for future
reconciliation or revoke it explicitly and supply a replacement before upgrades.

Install the release:

```bash
helm upgrade --install attune attune/attune \
  --namespace attune \
  --create-namespace \
  --values values.yaml \
  --wait \
  --wait-for-jobs \
  --timeout 20m
```

Forward the web Service locally, sign in at `http://127.0.0.1:8080`, and change
the bootstrap password:

```bash
kubectl --namespace attune port-forward service/attune-attune-web 8080:80
```

Then enable ingress in `values.yaml`, configure `hosts` and `tls`, and run the
Helm upgrade command again. The TLS Secret must exist in the release namespace
before the upgrade. Do not expose Attune before changing the bootstrap
password.

```yaml
web:
  ingress:
    enabled: true
    className: traefik
    hosts:
      - host: attune.example.com
        paths:
          - path: /
            pathType: Prefix
    tls:
      - secretName: attune-example-com-tls
        hosts:
          - attune.example.com
```

Fresh installations run database and user initialization as normal resources.
Core publication is a post-install hook, followed by a content-readiness hook.
Ordinary workloads wait for platform readiness, never for core publication.
Upgrades run
the PostgreSQL provisioner, migrations, and user initialization as ordered
`pre-upgrade` hooks. In both storage modes, required core reconciliation uses a
`post-upgrade` hook followed by content readiness. Optional reconciliation uses
a normal Job with no blocking content hook, so failure leaves the old release
active and is visible in the Job status without failing Helm. The RabbitMQ provisioner
remains a normal release Job. New application Pods wait for it to reconcile the
password while the rolling update retains old ready replicas.

The PostgreSQL provisioner creates a restricted login, transfers ownership of
the Attune database and schema to it, and pre-creates extensions that require
administrator privileges. The RabbitMQ provisioner creates a user without
administrator tags and grants it access to the `/` vhost. Both provisioners
reconcile ownership and permissions when they run again. The RabbitMQ
provisioner also reconciles the service password from the runtime Secret.

Attune `0.6.0` creates the bootstrap identity with the development password
`TestPass123!`. Change that password after the first login. The current
`init-user` image does not honor a custom `bootstrap.testUser.password` value.

## Run in restricted namespaces

Secure workload contexts are enabled by default under `workloadSecurity`. Every
rendered Pod uses `runAsNonRoot: true` and `RuntimeDefault` seccomp. Every
container and init container disables privilege escalation and drops all Linux
capabilities. The chart supplies image-specific non-root identities for Attune,
helper, PostgreSQL, RabbitMQ, web, and default worker images. The web container
adds back only `NET_BIND_SERVICE` and uses ephemeral writable directories for
nginx state and its generated runtime configuration.

These defaults satisfy Kubernetes Pod Security Admission's `restricted`
profile. Keep them enabled for shared, compliant clusters:

```yaml
workloadSecurity:
  enabled: true
```

Custom worker runtime images may use another non-root UID/GID. Override only
that pool while retaining the shared restricted fields:

```yaml
actionWorkers:
  - name: custom
    image: company/custom-runtime:1.0.0
    runtimes: [python, shell]
    podSecurityContext:
      fsGroup: 2000
    containerSecurityContext:
      runAsUser: 2000
      runAsGroup: 2000
```

The configured user must exist in, or be supported numerically by, the runtime
image, and must be able to write its local pack, runtime-environment, and
artifact staging volumes. Disable `workloadSecurity.enabled` only when the
cluster cannot accept these contexts and another admission/security mechanism
provides equivalent controls.

## Configure the login disclosure and branding

```yaml
security:
  loginDisclosure: |-
    Authorized use only.
    Follow your organization's acceptable use policy.
branding:
  logoUrl: https://assets.example.com/attune/logo.svg
  iconUrl: https://assets.example.com/attune/icon.svg
  faviconUrl: /branding/favicon.png
  workflowWatermarkUrl: /branding/workflow-watermark.svg
```

These values are optional and become startup settings in the Attune ConfigMap.
The public, plain-text disclosure appears before web and CLI sign-in. Use
public HTTPS URLs or absolute paths on the Attune web origin for the images.
`logoUrl` is used on the sign-in page and expanded sidebar, `iconUrl` in the
compact sidebar, and `faviconUrl` in the browser tab. The compact sidebar falls
back to `logoUrl` when supplied. A custom logo or compact icon hides the built-in
workflow watermark. Set `workflowWatermarkUrl` to display a custom watermark.
After a Helm upgrade, reload the web app to load the updated settings.

## Configure OIDC and Active Directory

Rancher exposes both identity providers in the generated chart form under
`security`. OIDC uses browser redirects with PKCE. Active Directory uses
Attune's LDAP login support and accepts either direct-bind or search-and-bind
configuration.

Configure OIDC with the public callback URL registered at your provider:

```yaml
security:
  oidc:
    enabled: true
    discoveryUrl: https://sso.example.com/.well-known/openid-configuration
    clientId: attune
    providerName: sso
    providerLabel: Company SSO
    redirectUri: https://attune.example.com/auth/callback
    postLogoutRedirectUri: https://attune.example.com/login
    scopes:
      - groups
    deviceClient:
      clientId: attune-native
  identitySecret:
    existingSecret: attune-identity
```

For Active Directory search-and-bind, use a read-only directory account:

```yaml
security:
  activeDirectory:
    enabled: true
    url: ldaps://ad.example.com:636
    userSearchBase: "ou=users,dc=example,dc=com"
    userFilter: "(sAMAccountName={login})"
    searchBindDn: "cn=attune-readonly,ou=service-accounts,dc=example,dc=com"
    providerName: ad
    providerLabel: Active Directory
  identitySecret:
    existingSecret: attune-identity
```

For direct bind, set `activeDirectory.bindDnTemplate` and leave
`userSearchBase` and `searchBindDn` empty. Use
`startTls: true` with an `ldap://` URL only when the directory requires
STARTTLS. Keep `dangerSkipTlsVerify` disabled outside local testing.

The API imports the Secret selected by `security.identitySecret.existingSecret`.
It can contain
`ATTUNE__SECURITY__OIDC__CLIENT_SECRET`,
`ATTUNE__SECURITY__OIDC__DEVICE_CLIENT__CLIENT_SECRET`, and
`ATTUNE__SECURITY__LDAP__SEARCH_BIND_PASSWORD`. Omit the identity
Secret for public OIDC clients and Active Directory direct bind. The chart
writes non-secret identity settings to the mounted ConfigMap.

CLI SSO uses RFC 8628 device authorization. Enable the device grant at your
provider. For Okta, create a public Native application with client authentication
set to `none`, and set `security.oidc.deviceClient.clientId` to its client ID.
Keep the existing web client ID and callback URI. Configure the native app's
group claims to match the web app, with the same issuer and subject identifiers.

Leave `deviceClient.clientId` empty to reuse the web registration. An explicit
native client never inherits the web secret. The chart renders its secret as
`null`; a confidential device client's API-only identity Secret can override it.
Attune supports `none` and `client_secret_basic` client authentication.

Requesting the `groups` scope requires a group claim in the ID token or
subject-verified UserInfo response. Set `security.oidc.requireGroups: true` when
your provider supplies groups without that scope. Missing or malformed required
groups reject login before identity or role changes. A verified empty list clears
OIDC-managed roles. The CLI and API must both run application version 0.7.4 or later.

## Choose data backends

The database and RabbitMQ choices are independent. Use any combination from
these tables.

| Database mode | Chart settings | Prerequisite |
| --- | --- | --- |
| CloudNativePG | `database.postgresql.enabled: false` and `database.host: <cluster>-rw` | A ready CNPG `Cluster` with the required extensions |
| Bundled | `database.postgresql.enabled: true` and `database.postgresql.provisioning.enabled: true` | A PostgreSQL administrator Secret |
| External | `database.postgresql.enabled: false` and an external `database.host` | A provisioned database, role, schema, and extensions |

Every long-running database client has an explicit pool budget under its
service values. The API and executor default to 10 connections per Pod. The
supervisor, notifier, action-worker Pods, sensor-worker Pods, and storage
migration Jobs default to 5.

Calculate the steady-state ceiling as
`api replicas * api budget + executor replicas * executor budget + supervisor replicas * supervisor budget + notifier replicas * notifier budget + sum(action worker replicas * pool budget) + sum(sensor worker replicas * pool budget)`.
The default deployment is therefore `10 + 10 + 5 + 5 + 5 + 5 = 40` pooled
connections. Kubernetes' default 25% rolling surge rounds each one-replica
Deployment up by one Pod, so simultaneous rollouts can temporarily double that
ceiling to 80. `database.connectionReserve` keeps another 20 connections for
migration hooks, provisioning, monitoring, and operator access. The bundled
PostgreSQL instance sets `max_connections` from
`database.postgresql.maxConnections`, which defaults to 100. The chart rejects
a bundled database capacity below its calculated rolling ceiling plus reserve.
It cannot validate an external database's actual `max_connections`; provision
at least 100 connections for the unmodified defaults and recalculate after
changing replicas, worker pools, rollout strategy, or pool budgets.

| RabbitMQ mode | Chart settings | Prerequisite |
| --- | --- | --- |
| Bundled | `rabbitmq.enabled: true` and `rabbitmq.provisioning.enabled: true` | A RabbitMQ administrator Secret |
| External | `rabbitmq.enabled: false` and an external `rabbitmq.host` | A provisioned user with access to the selected vhost |

Attune requires PostgreSQL 16 or later. TimescaleDB is not required. RabbitMQ
must be version 3.12 or later.

The repository includes `scripts/generate-attune-setup.sh`. Clone the chart
repository before running it. The script generates `values.yaml`, Kubernetes
Secrets, and an optional CloudNativePG manifest:

```bash
# CloudNativePG PostgreSQL and bundled RabbitMQ
./scripts/generate-attune-setup.sh

# Standalone PostgreSQL and bundled RabbitMQ
./scripts/generate-attune-setup.sh --database-mode bundled
```

CloudNativePG mode uses three instances by default. It pins
`ghcr.io/cloudnative-pg/postgresql:18.6-standard-trixie` through an `ImageCatalog`
and creates the `pgcrypto` and `uuid-ossp`
extensions. Install the CloudNativePG operator before applying the generated
`postgresql.yaml`. The image's PostgreSQL identity is UID `26`, GID `102`.

CloudNativePG `v1.30.1` is the recommended operator version for the generated
resources. The repository does not install the operator. It also does not
install or generate a RabbitMQ operator; RabbitMQ remains a chart-managed
StatefulSet unless you configure an external service.

The generated PostgreSQL 18 `ImageCatalog` is for new clusters. Do not apply it
as an in-place major-version change to a PostgreSQL 16 CloudNativePG cluster.
Use CloudNativePG's major-upgrade or logical backup-and-restore procedure.

The generator places the CloudNativePG `Cluster`, `ImageCatalog`, and bootstrap
Secret in the Attune release namespace. Its generated `<cluster>-rw` hostname
works in that layout. To separate the database manually, place all three CNPG
resources in the database namespace. Keep the runtime Secret in the Attune
release namespace, and set `database.host`, `DB_HOST`, and the host in
`ATTUNE__DATABASE__URL` to `<cluster>-rw.<database-namespace>.svc`. Keep
`DB_USER`, `DB_PASSWORD`, `DB_NAME`, and `DB_SCHEMA` consistent with the CNPG
bootstrap configuration.

For external services, provide existing passwords through the environment:

```bash
ATTUNE_SETUP_DATABASE_PASSWORD='database-password' \
ATTUNE_SETUP_RABBITMQ_PASSWORD='rabbitmq-password' \
  ./scripts/generate-attune-setup.sh \
    --database-mode external \
    --database-host db.example.com \
    --rabbitmq-mode external \
    --rabbitmq-host mq.example.com \
    --rabbitmq-vhost /attune
```

Run `./scripts/generate-attune-setup.sh --help` for all options. The generator
stores credentials in an ignored `credentials.state` file. `--force` preserves
those credentials while regenerating manifests. Use `--rotate-secrets` only for
a coordinated credential rotation. The state file does not store generator
options. Repeat every original option on a `--force` run. For example:

```bash
./scripts/generate-attune-setup.sh \
  --database-mode bundled \
  --namespace production \
  --release attune-prod \
  --storage-class longhorn \
  --output-dir production-setup \
  --force
```

For generated ingress values, change the bootstrap password through a local
port-forward first. Then rerun the generator with the original options plus
`--ingress-host`, `--ingress-tls-secret`,
`--confirm-bootstrap-password-changed`, and `--force`.

## Use pre-created Kubernetes Secrets

Create the Secrets required by the selected backend modes before installing the
chart:

- An Attune runtime Secret in the release namespace containing the application
  environment variables.
- An optional identity Secret in the release namespace for OIDC and Active
  Directory credentials.
- For bundled PostgreSQL, an administrator Secret in the release namespace
  with `username` and `password` keys.
- For bundled RabbitMQ, an administrator Secret in the release namespace with
  `username` and `password` keys.
- For CloudNativePG, a `kubernetes.io/basic-auth` bootstrap Secret matching
  `bootstrap.initdb.owner` in the same namespace as the CNPG `Cluster`.

External PostgreSQL and RabbitMQ modes do not use administrator Secrets in this
chart.

The provisioners currently support the PostgreSQL and RabbitMQ StatefulSets
bundled with this chart. Provision accounts in external services before
installing and leave the corresponding `provisioning.enabled` value `false`.

Configure their names and key mappings:

```yaml
security:
  existingSecret: attune-service-secrets

database:
  postgresql:
    admin:
      existingSecret: attune-postgresql-admin
      usernameKey: username
      passwordKey: password
    provisioning:
      enabled: true

rabbitmq:
  admin:
    existingSecret: attune-rabbitmq-admin
    usernameKey: username
    passwordKey: password
  provisioning:
    enabled: true
```

The runtime Secret must contain these keys:

```text
ATTUNE__SECURITY__JWT_SECRET
ATTUNE__SECURITY__ENCRYPTION_KEY
ATTUNE__DATABASE__URL
ATTUNE__MESSAGE_QUEUE__URL
ATTUNE_MQ_URL
DB_HOST
DB_PORT
DB_USER
DB_PASSWORD
DB_NAME
DB_SCHEMA
RABBITMQ_USER
RABBITMQ_PASSWORD
TEST_LOGIN
TEST_DISPLAY_NAME
TEST_PASSWORD
DEFAULT_ADMIN_LOGIN
DEFAULT_ADMIN_PERMISSION_SET_REF
SOURCE_PACKS_DIR
TARGET_PACKS_DIR
RUNTIME_ENVS_DIR
ARTIFACTS_DIR
LOADER_SCRIPT
```

For PostgreSQL TLS, add `PGSSLMODE` to the runtime Secret and use the same
`sslmode` in `ATTUNE__DATABASE__URL`. The generator supports `disable`, `allow`,
`prefer`, and `require`. Mode `require` encrypts traffic but does not verify the
server certificate. The chart cannot mount the CA file that libpq needs for
`verify-ca` or `verify-full`, so those modes are not currently supported.

For RabbitMQ TLS, use an `amqps://` URL in both message-queue keys. Encode the
vhost as the URL path. For example, vhost `/attune` becomes `/%2Fattune`. The
RabbitMQ CA must also exist in each consuming container's trust store.

Set `security.existingSecret` to the runtime Secret name. The chart never copies
these values into the Helm release. When the bundled PostgreSQL or RabbitMQ
instance uses a different administrator account, set its `admin.existingSecret`
and key names separately.

Worker pools use individual Secret references. Action workers receive the
database URL, broker URL, JWT signing secret, and encryption key. Sensor workers
receive the first three. Their schema and broker readiness containers select
only the keys those checks require.

Pack-controlled child processes start with a cleared environment and a minimal
base selection. Each action or sensor pool can opt in to additional service
environment names through `passthroughEnv`, which defaults to an empty list:

```yaml
actionWorkers:
  - name: python
    image: python:3.12-slim
    runtimes: [python, shell]
    passthroughEnv: [HTTPS_PROXY, SSL_CERT_FILE]
    env:
      - name: HTTPS_PROXY
        value: http://proxy.example.internal:3128
      - name: SSL_CERT_FILE
        value: /etc/ssl/certs/ca-certificates.crt
```

`env` supplies values to the service. `passthroughEnv` selects values exposed to
actions, sensors, and dependency installers. Names must be exact, unique variable
names. The reserved `ATTUNE_` namespace cannot pass through. Runtime context and
scoped API tokens come from the service's execution or sensor context instead.
Sensors emit events through the scoped HTTP API, without child broker credentials.

Run `python3 scripts/test-worker-environments.py` to verify worker Secret selection
and passthrough rendering. The script requires Helm and PyYAML.

### HTTP MCP

MCP remains disabled by default. With `mcp.enabled: true`, the pinned Attune
0.11.6 image serves `/mcp` using **each request's** `Authorization: Bearer <token>`.
Clients obtain their own Attune API token; MCP validates it through `/auth/me`
and forwards the same caller token for API operations. No bootstrap identity,
shared login, credential store, login fallback, or token refresh is configured.
`/health` remains unauthenticated for Kubernetes probes.

```yaml
mcp:
  enabled: true
  http:
    hosts: ["mcp.example.com"]
    origins: ["https://console.example.com"]
```

`mcp.http.hosts` lists exact HTTP Host authorities, including the port if the
client sends one. Empty defaults to `<MCP Service name>:<mcp.service.port>`.
Explicit entries replace that default; include every intended authority when
using an ingress or port forwarding (for example `localhost:8090`). Forwarded
headers do not replace Host validation. `mcp.http.origins` lists exact browser
Origins; empty denies any request carrying Origin. Requests without Origin still
require an allowed Host and a caller token. Wildcards are unsupported. Terminate
TLS at the ingress/proxy and preserve the Authorization header.

Chart 0.11.3 removes `mcp.auth` and rejects supplied obsolete settings, including
values retained with `helm upgrade --reuse-values`. Remove that subtree from
your release values before upgrading. The old chart injected startup login
credentials, which the pinned 0.11.1 HTTP binary rejects, and omitted its required
Host configuration. This chart corrects both without changing image digests.
The pinned agent image lacks CA roots. A non-root `prepare-ca-bundle` init
container copies only the public `/etc/ssl/certs/ca-certificates.crt` bundle from
the chart-selected `images.api` into a dedicated 2 MiB EmptyDir; MCP mounts it
read-only. No host paths, credentials, or network download are used. Custom
`images.api` overrides must provide `/bin/sh`, `cp`, `chmod`, and a nonempty public
bundle at that path, readable by the configured Attune UID. Missing bundles stop
Pod initialization. The copy also remains valid when a future MCP image includes
its own roots; the chart-selected API bundle defines the MCP trust roots.
Custom MCP images must support `ATTUNE_MCP_HTTP_HOSTS`,
`ATTUNE_MCP_HTTP_ORIGINS`, and per-request HTTP Bearer authentication; older
shared-login binaries are unsupported.

Run `python3 scripts/test-mcp-http.py` for render contracts and
`python3 scripts/test-mcp-http.py --integration` for controlled startup and HTTP
checks against the exact chart-selected image. The integration uses synthetic
caller tokens and a local API fixture, not a live platform or production data.

`DB_USER` and `RABBITMQ_USER` must differ from their administrator usernames.
The connection URLs must use the same service credentials. URL-encode passwords
when placing them in a URL. Keep both service usernames stable after the first
installation. The PostgreSQL provisioner refuses to take ownership from a
different role once schema objects exist.

The provisioners create missing accounts and reconcile privileges. PostgreSQL
does not change passwords on existing accounts, so change that password in the
database before updating the Kubernetes Secret. RabbitMQ reconciles the service
password from the runtime Secret on each install or upgrade. The release
revision annotation rolls all credential-consuming Pods.
Do not rotate an administrator Secret by changing only its Kubernetes value:
PostgreSQL and RabbitMQ use those values only when initializing empty data
volumes.

## Use another storage class

Set `storageClassName` for every persistent store when the cluster has no
default storage class:

```yaml
database:
  postgresql:
    persistence:
      storageClassName: local-path

rabbitmq:
  persistence:
    storageClassName: local-path

sharedStorage:
  packs:
    storageClassName: local-path
  runtimeEnvs:
    storageClassName: local-path
  artifacts:
    storageClassName: local-path
```

For a multi-node cluster, use a storage class that supports your chosen access
mode and pod placement. `ReadWriteOnce` volumes can be mounted by several pods
only when those pods run on the same node.

The API, executor, supervisor, workers, and initialization Jobs share the three
`sharedStorage` claims. Configure all three as RWX when those workloads can run
on different nodes. Bundled PostgreSQL and RabbitMQ remain RWO:

```yaml
database:
  postgresql:
    persistence:
      accessModes: [ReadWriteOnce]
      storageClassName: longhorn

rabbitmq:
  persistence:
    accessModes: [ReadWriteOnce]
    storageClassName: longhorn

sharedStorage:
  packs:
    accessModes: [ReadWriteMany]
    storageClassName: longhorn
  runtimeEnvs:
    accessModes: [ReadWriteMany]
    storageClassName: longhorn
  artifacts:
    accessModes: [ReadWriteMany]
    storageClassName: longhorn
```

Longhorn RWX also requires the NFS client package on every schedulable node.
Kubernetes cannot change a bound PVC from RWO to RWX. Back up and copy each
shared volume into a new RWX claim, verify the copy, and retain the old volume
until the migrated workload has been tested. Deleting a PVC can delete its
backing volume when the reclaim policy is `Delete`.

## Use RWX-free object storage

Set one storage mode for the release. The chart configures Attune to use an
existing S3 bucket or GCS bucket. It does not create buckets, KMS keys, IAM
roles, workload-identity bindings, or other cloud resources.

```yaml
storage:
  mode: object
  object:
    provider: s3
    bucket: company-attune
    prefix: production
    region: us-east-1
    kmsKey: arn:aws:kms:us-east-1:123456789012:key/example

serviceAccounts:
  api:
    annotations:
      eks.amazonaws.com/role-arn: arn:aws:iam::123456789012:role/attune-api
  supervisor:
    annotations:
      eks.amazonaws.com/role-arn: arn:aws:iam::123456789012:role/attune-supervisor
```

GCS does not use `region` or `kmsKey`. Put its Workload Identity annotation on
the same two service accounts. Workers authenticate to the Attune API and do
not receive bucket identity. Object mode creates no shared pack, runtime, or
artifact claims. It uses size-limited `emptyDir` volumes for local pack and
runtime caches and artifact staging. Runtime log buffering is in memory, not in
an `emptyDir`.

When `kmsKey` selects an AWS customer-managed KMS key, grant each service
account that accesses encrypted objects, including the API and supervisor,
`kms:Encrypt`, `kms:Decrypt`, `kms:GenerateDataKey`, and `kms:DescribeKey` on
that key. The IAM policy and the KMS key policy must both allow the roles, and
the key must be in the S3 bucket's region.

Object-mode Pods set only `fsGroup: 1000` and `fsGroupChangePolicy:
OnRootMismatch` by default. Kubernetes gives that group write access to local
volumes and adds it as a supplementary group without changing the UID supplied
by an action-worker or sensor-worker image. Override these fields under
`storage.local.podSecurityContext` if UID 1000 is not the installation's shared
write group.

For caches that should survive container restarts within the same Pod, opt into
Kubernetes generic ephemeral volumes:

```yaml
storage:
  mode: object
  local:
    mode: genericEphemeralVolume
    packs:
      sizeLimit: 2Gi
      storageClassName: fast-rwo
    runtimeEnvs:
      sizeLimit: 10Gi
      storageClassName: fast-rwo
```

The chart puts an inline `volumeClaimTemplate` on each action-worker and
sensor-worker Pod for both caches. Kubernetes dynamically provisions each claim
as `ReadWriteOnce`, schedules the Pod with its claims, and deletes them with the
Pod. Claims are never shared between Pods. A replacement Pod gets empty caches
and rebuilds them from object storage. The API and artifact staging continue to
use bounded `emptyDir` volumes. This mode requires a storage class that supports
dynamic provisioning and Kubernetes 1.23 or newer.

Set the per-stream loss window under `artifacts`:

```yaml
artifacts:
  logSegmentMaxBytes: 65536
  flushIntervalMs: 500
```

Each action stdout stream, action stderr stream, and managed-sensor stream can
hold at most `logSegmentMaxBytes` accepted but uncommitted bytes. Reaching the
byte limit applies backpressure until the commit finishes. Partial segments
start committing within `flushIntervalMs` under normal runtime scheduling. The
storage request has no finite duration bound, so data remains uncommitted until
that request completes or fails. A forced Pod termination can lose the accepted
bytes whose commit has not completed. A graceful action shutdown waits for both
streams to flush and seal.

The chart leaves application `resources` empty, so include this buffer in your
own memory requests. Add
`4 * max_concurrent_tasks * logSegmentMaxBytes` to each action-worker Pod's
normal request. The factor of four covers stdout and stderr plus a peak
segment-sized handoff allocation beside each stream buffer. The default worker
concurrency of 10 and default segment size need 2.5 MiB. Add twice the segment
size per concurrently active managed-sensor stream. Leave headroom for request
bodies and allocator overhead. The executor's workflow logger commits each
entry directly and does not hold this in-memory segment buffer.

The API checks object storage before it starts listening for traffic. For S3,
enable bucket versioning and grant the API service account
`s3:GetBucketVersioning`, `s3:PutObject`, `s3:GetObject`,
`s3:GetObjectVersion`, `s3:DeleteObject`, `s3:DeleteObjectVersion`, and
`s3:AbortMultipartUpload` for the configured bucket and prefix. A disabled or
suspended bucket is rejected. For GCS, grant `storage.objects.create`,
`storage.objects.get`, and `storage.objects.delete`; reads must accept a
specific generation and deletes must accept a generation-match precondition.
The configured prefix must allow temporary `.attune-preflight/` and
`.attune-upload/` objects. Startup fails with the provider and bucket name when
any required operation is unavailable.

### Migrate from shared volumes

The chart treats `sharedVolume` to `object` as an explicit one-time cutover. On
an actual Helm upgrade, it checks the live release ConfigMap and the three
legacy PVC names. If the previous release was not using object storage and any
legacy claim exists, rendering fails unless
`storage.object.migrateFromSharedVolume` is `true`. A fresh object-mode install
creates no shared claims and does not run this migration.

Use this operator flow:

1. Back up the Attune database, all three shared PVCs, and the target object
   bucket. Test that the backups can be restored.
2. Block ingress and other API clients. Stop producers, then scale the Attune
   Deployments to zero with `kubectl --namespace attune scale deployment
   --selector app.kubernetes.io/instance=attune --replicas=0`. Wait until no
   Attune application or worker Pods remain. Keep PostgreSQL and RabbitMQ up.
3. Put the complete object storage and workload-identity configuration in the
   values file. Leave `migrateFromSharedVolume: false` in that file.
4. Run the cutover once by adding
   `--set storage.object.migrateFromSharedVolume=true` to the normal `helm
   upgrade` command. Use `--wait --wait-for-jobs`; do not use automatic
   rollback. The pre-upgrade hooks use the target API and supervisor images,
   target config, runtime Secret, and separate service accounts with the target
   workload-identity annotations. Helm
    first checks that every pack already has an active object-backed release
    and current unrevoked runtime admission, using a PostgreSQL 18 read-only
    preflight. Readmit legacy packs through the compatible ordinary API before
    cutover; this hook never freezes or activates them. It mounts no legacy PVC.
    The following `attune-supervisor migrate-storage` hook mounts the legacy packs
    and artifacts claims. Either prerequisite or migration failure stops the upgrade.

   ```bash
   helm upgrade attune attune/attune \
     --namespace attune \
     --values object-values.yaml \
     --set storage.object.migrateFromSharedVolume=true \
     --wait \
     --wait-for-jobs \
     --timeout 60m
   ```
5. If a hook fails, keep writes stopped, inspect the failed Job, correct the
   cause, and retry the same Helm command. Both application commands must be
   idempotent. The deployed ConfigMap remains in shared-volume mode until the
   pre-upgrade migration succeeds.
6. After Helm succeeds, verify pack releases, object digests, artifacts, and
   runtime logs before restoring clients and producers. Future upgrades must
   use `migrateFromSharedVolume: false`. The chart also reads the deployed
   object-storage config, so retained PVCs do not trigger or replay the
   migration on later object-mode upgrades.

The chart leaves the three shared PVCs unmounted and annotates them with
`helm.sh/resource-policy: keep`. Helm also keeps them on uninstall. Delete the
retained claims manually only after the migration and restore procedure have
been tested and the retention period has passed.

Rollback has a hard data boundary. Shared volumes cannot represent writes that
Attune accepts into object storage after cutover. Do not claim or attempt an
automatic rollback to `sharedVolume`. Stop writes first, then use a tested
reverse migration or restore the pre-cutover database and PVC backups as one
consistent set.

### Native core 1.0.7 worker compatibility

Chart `0.11.11` selects Attune `0.11.6` and its published core `1.0.13`.
Core `1.0.13` removes the `message` parameter from `core.noop` and `core.sleep`.
Both actions run silently.
The rollout requirements below still apply; the measured `0.11.0` / core `1.0.7`
acceptance results are historical and do not establish live `1.0.13` acceptance.

Attune `0.11.0` includes native directory selection and all coordinated security
fixes through its release commit. Defaults now select the actual published
compatible injected agent, rather than the incompatible stock `0.10.4` agent.
Stock `0.10.4` advertises `native` but cannot execute directory entrypoints;
runtime advertisement is not evidence of directory support. Image metadata and
static payload checks do not replace live acceptance for the selected bytes.

In this chart, `images.agent` selects the `init-agent` image that copies the worker
executable into every action/sensor pool. Set its repository and actual measured
OCI `digest` to compatible code. Changing only `actionWorkers[].image` changes the
runtime container, not the injected worker executable. Verify all eligible pools
and any external workers use compatible code, with compatible API contracts and
retained old-core execution behavior. A successful render or health check does not
establish binary compatibility. Fresh installs also require this real image
selection before publication; old-core staging is not a substitute for it.

Upgrade in two stages using the existing configuration, without changing storage,
runtime, sensor or IAM settings:

1. Keep the currently admitted OLD core release: preserve its `corePack.version`,
   `corePack.digest`, `images.initPacks.tag` and `images.initPacks.digest`. Roll out
   the pinned `0.11.6` injected agent and coordinated service images. Wait for all worker rollouts to complete, old Pods
   to terminate, and old/external workers to drain or be removed from dispatch.
   Verify old-core execution on the new code before proceeding.
2. Retain those compatible worker pins, then select core `1.0.13` and its actual
   compatible init-packs artifact, using measured image/archive digests when
   available. Verify native execution and the removal/preservation inventories.

Chart `0.11.0` support validated here covers fresh installations and staged
**forward upgrades** from `0.10.4`/core `1.0.5` to `0.11.0`/core `1.0.7` in both
storage modes. Acceptance includes retirement, retained IDs/history/old archive,
failure preservation and idempotence. This is AMD64 execution evidence; ARM
execution, RWX and proxy/TLS need their own validation.

**Original core `1.0.5` restoration is unsupported.** Released `0.11.0` exposes
no supported retained-release reactivation or rollback operation. Retained
history and archive pins preserve historical bindings; they do not reactivate
an older release. Re-upload through the original `0.10.4` helper is rejected at
`permission_sets/admin.yaml` `/grants`: “System administration requires explicit
external authority.” Stronger registrar privileges or external approvals do not
make the unchanged legacy Pack-scope definition valid.

The failed restoration preserved the new release/policy in both modes;
object-mode new-core execution and forward recovery to the pinned `1.0.7` Helm
configuration succeeded. These are safety and forward-recovery results, not a
successful legacy restore. Keep compatible services/agent and current core pins;
do not remove digest pins, add grants or acknowledgements, or loosen authority
checks to bypass this boundary. Helm rollback does not reverse admitted pack
state. Full backup-based disaster recovery requires separate coordination and
was not validated here; no application/database downgrade is established. See
[acceptance scope](../../docs/acceptance-image-pins.md#measured-acceptance-and-rollback-boundary).

This sequence matters in both storage modes. Optional upgrade publication is an
ordinary Job that can run concurrently with worker rollout; `--wait` or
`--wait-for-jobs` does not make that Job start after workers drain. Required
publication (`corePack.requiredOnUpgrade=true`) runs at post-upgrade hook weight
0, with content readiness at weight 10. Helm `--wait` can wait for ordinary
resource readiness before post hooks, but neither the adapter nor hook ordering
checks worker binary versions, dispatch eligibility or completed drainage. Without
`--wait`, post hooks can also precede worker readiness. Fresh publication uses
post-install weight 0, then content readiness weight 10. The adapter only waits
for the revision-specific API's `/health/ready`; it never waits for workers.
Do not rely on a single combined worker/core upgrade to establish compatibility.

Fresh installs run core pack bootstrap as a blocking `post-install` hook. On an
upgrade in either storage mode, bootstrap is an ordinary Job. A failed admission
is recorded as a failed Job and must keep the prior admitted core release through
the ordinary API's atomic activation. Helm normally does not wait for ordinary
Jobs; `--wait-for-jobs` can surface their failure. Set
`corePack.requiredOnUpgrade=true` only when a platform release cannot run with
the previous core release; that selects a blocking `post-upgrade` hook after the
target API is available. Neither mode uses a pre-upgrade SQL loader or copies
declarations over the active pack volume.

The chart pins the desired immutable release with `corePack.version` and the
optional `corePack.digest`. Bootstrap reads the active release before writing and
skips upload only when runtime admission also matches. Both modes wait for
`/health/ready` through a Service that selects only API Pods carrying the target
Helm release revision. It uses the existing deployment integration credential
from the selected Secret, not a temporary identity or the administrator password.
The chart adapter requires `/health/ready.pack_publication` with integer
`protocol_version: 1`, integer `client_version: 1`,
`revision: authenticated-pack-publication-1`, `authorization: registrar`, and
exactly `immutable_release` and `atomic_deployment` components. The bundled
client must export the API-only `publish_core` helper and matching version,
revision and component constants. The adapter then verifies `/health/bootstrap`
for the required version, release ID, digest and policy revision, including the
optional digest pin.
Old API Pods and old publishers cannot satisfy these gates. Choose coordinated
API/worker/init-packs images; historical default image tags are not asserted
compatible. `BOOTSTRAP_ADMISSION_ENABLED=false` gates the broader managed-runtime
contract, not authenticated publication. No chart flag enables that gate, removes
registrar checks or creates a deployment credential.

`corePack.digest` pins the measured canonical published core archive
`28b64914b4c25af98efec28d9350b97d48d575948cec9119354ddd3cc1777a0b`.
It includes both architectures' native action binaries and is separate from the
OCI index digest and the Python publisher's source-upload tarball hash. The
[provenance record](../../docs/published-images-0.11.6.json) binds it to the
published `0.11.6` source. Overrides must use the actual canonical archive for
the selected candidate, not a pre-release local producer checksum.

Before installation, record the source revision and measured OCI manifest digest
for each coordinated platform image, including migrations, init-user and injected
agent. Verify the live publication contract above and the init-packs image's
`/scripts/bootstrap_core_pack.py` exports `BOOTSTRAP_CLIENT_VERSION=1`,
`BOOTSTRAP_REVISION=authenticated-pack-publication-1`, `BOOTSTRAP_COMPONENTS`
equal to the two components, and callable `publish_core`. The image must provide
Python 3 and PyYAML for publication only, core `1.0.13` metadata, and musl-linked
AMD64/ARM64 binaries for exactly four native actions: `core.echo`, `core.sleep`,
`core.noop` and `core.http_request` (eight ELF payloads total). All four must run
directly in native full worker pools without curl, Python or shell action-runtime
prerequisites; the chart adds no action interpreters. Upstream release checks
cover native HTTP; published-source chart acceptance remains separate from
source tests, and ordinary HTTP success does not establish TLS deployment readiness.
Record the canonical release-archive checksum separately from its image digest.
Supply an existing registrar-authorized integration token in the selected Secret.

Core `1.0.13` / timer `0.7.10` are shipped in the published `0.11.6` release.
The selected `init-packs:core-1.0.13` index and both architecture-specific configs
were measured from public GHCR and identify the release commit. No release
publication is required by this chart update. See the
[published-source acceptance contract](../../docs/acceptance-image-pins.md).

Entrypoints are `actions/bin/{echo,sleep,noop,http_request}/{linux-amd64,linux-arm64}`.
Official init-packs must contain all eight executable static musl ELFs, correct
machines and no `PT_INTERP`/`DT_NEEDED`; API-mode validation checks these before
upload with no source fallback. Python publication and files-manifest v1 remain
unchanged. The default `corePack.digest` is the measured canonical archive from
the selected published image; never substitute an OCI digest, source checksum or
an earlier local producer's core checksum.

Historical local `BUILT_NOT_DEPLOYED` acceptance receipts prove their exact source
and bytes only. The earlier b8 and mixed-source fresh results cannot establish
acceptance of these published `0.11.6` images. Likewise, image architecture
metadata is not ARM execution, RWX or proxy/TLS/provider-failure validation.

The chart delegates the deployment payload to the image's `publish_core(base,
pack_dir)` helper; it does not set metadata removal policy itself. The bundled
helper must explicitly send scalar multipart `absent_metadata_policy=remove`
when activating core `1.0.13`. This policy applies across the pack and has no
component selector. The coordinated candidate and publisher must retire core
action callables other than `echo`, `sleep`, `noop` and `http_request` while
preserving unrelated metadata, runtimes, sensors, IAM sets and dashboards.
Use post-PR54 application main `1a83c7cb5a4e855b7cb331e85464337bfd0abd9a`
as the preservation baseline. PR54 deliberately adds `identities:manage` to
`core.admin` and platformadmin (permission catalog 4, epoch 1); this explicit
security-policy change is an exception when comparing with older baselines,
not permission for broader IAM changes. Its admin-only core `1.0.6` source
release does not establish official artifact publication. PR41 integrates that
policy into four-action core `1.0.7` with timer `0.7.5`. All unrelated component
definitions remain byte-identical to the preservation baseline, including
`core.key_creator` despite removal of its SSH action; preserve their projection
IDs, lifecycle and historical release pins. Scalar Remove retires the seven omitted action refs and also
`install_packs`'s own `workflow_definition` child. This owning-workflow retirement
is the explicit exception to preserving non-action projections; it does not
permit broader unrelated metadata removal. Upstream regression evidence must
compare retained unrelated projection IDs/lifecycle, verify retirement of that
owning workflow child, preserve the pinned old release, and reject new
lookup/execution of removed actions. This
preservation does not narrow the scalar policy. Capture the actual API request,
before/after inventories and failure preservation evidence in owned acceptance
tests. The chart's version/digest health checks alone cannot prove this removal
contract. Optional utility actions are deferred to a separate pack.

Use owned acceptance infrastructure to prove fresh publication, idempotent rerun,
denial and failed-upgrade preservation of prior release/policy/configuration in
both storage modes, plus the independent content-readiness wait. Published release images are available; missing deployment authority still
requires a legitimate operator credential. Offline
renders do not satisfy either requirement. See
[central acceptance image inputs](../../docs/acceptance-image-pins.md).

The adapter is supplied by ConfigMap and only uses private temporary storage.
Shared-volume API/workers retain their PVCs; bootstrap no longer mounts or mutates
those active volumes. API activation must use the unified planner, preserve old
configuration before mutation and bind original authored release defaults.
Trigger/schema activation requires exclusive graph admission before owner locks
and distinct incompatible-rollout acknowledgement, never ordinary force.

API, executor, action-worker, and sensor-worker Pods start from platform
readiness through the ordinary internal API Service, so that Service remains
routable while content health is false. API readiness uses `/health/ready`;
liveness uses `/health/live`. Bootstrap Jobs and workload waits have a
300-second readiness deadline. Publication does not wait for worker hosts. A
credential-free content-ready hook at weight 10 runs after publication hooks
at weight 0 and waits for `/health/content`. This preserves platform-before-content
ordering without a filesystem completion marker. Per-service storage modes are
rejected by the values schema.

Run `python3 scripts/test-bootstrap-admission.py` for offline publisher fixtures
and Helm renders covering both modes, install, optional upgrade and required upgrade.

Run a disruption test against a dedicated three-node test release. The command
hooks must generate pack, runtime, artifact, and log activity and verify mixed
releases, object digests, log segment sequences, and pending-upload age.

```bash
ATTUNE_ALLOW_DISRUPTION=true \
ATTUNE_DISRUPTION_WORKLOAD_COMMAND='./test/generate-object-load.sh' \
ATTUNE_DISRUPTION_VERIFY_COMMAND='./test/verify-object-invariants.sh' \
  ./scripts/test-object-mode-disruption.sh \
    --namespace attune-object-test \
    --release attune \
    --duration-seconds 86400 \
    --output object-mode-disruption.tsv
```

## Use external infrastructure

When you disable the bundled database or RabbitMQ, put its connection URL in the
runtime Secret and set the host field in Helm values. Init containers and
bootstrap Jobs use the host fields for readiness checks.

```yaml
database:
  host: postgres.example.com
  postgresql:
    enabled: false

rabbitmq:
  host: rabbitmq.example.com
  port: 5671
  enabled: false
```

Set both `database.postgresql.provisioning.enabled` and
`rabbitmq.provisioning.enabled` to `false` for external services. The chart does
not create users, schemas, extensions, or vhosts in external systems. The
database user must own the selected database and have an owner-writable schema.
Install `pgcrypto` and `uuid-ossp` before installing Attune. The
RabbitMQ user needs configure, write, and read access to its vhost. External
services must meet the minimum versions listed under
[Choose data backends](#choose-data-backends).

## Configure TLS

Add the TLS Secret after your certificate controller creates it:

```yaml
web:
  ingress:
    tls:
      - hosts:
          - attune.example.com
        secretName: attune-example-com-tls
```


## Configure action and sensor manager pools

Attune 0.11.2 supports API-managed action and sensor pools. Both modes use
`--api-manager`, HTTPS API enrollment, and Bubblewrap in the manager runtime
image. Use `managerPools.pools` to choose a mode for each pool:

```yaml
managerPools:
  apiUrl: https://attune.example.com
  pools:
    - role: action
      name: build
      mode: apiOnly
      image: registry.example.com/build-runtime:1
      enrollmentSecret: attune-build-enrollment
      enrollmentDigest: "<lowercase SHA-256 of the pool credential>"
    - role: sensor
      name: observe
      mode: managedPostgres
      image: registry.example.com/sensor-runtime:1
      enrollmentSecret: attune-observe-enrollment
      enrollmentDigest: "<lowercase SHA-256 of the pool credential>"
```

`apiOnly` is the default for each entry and sends all platform operations through
Attune's API. `managedPostgres` adds a Pod-bound PostgreSQL login for scoped
session inspection and withdrawal. Action execution, sensors, and file transfers
continue to use the API in both modes. Only `managedPostgres` pools enable the
Supervisor credential reconciler and require the shared `managerDatabase`
settings shown in [the mixed-mode fixture](ci/manager-database-values.yaml).

Supply each pool's existing Secret with its enrollment credential at `key` and
set the matching `enrollmentDigest`. Use separate credentials per pool. Action
pools also require a stable `log-key` for encrypted log custody and a storage
class that supports the per-Pod RWO spool. Set `spoolStorageClass` if the cluster
default is unsuitable. Pack and runtime caches use `storage.local` on both modes,
including per-Pod RWO ephemeral claims when configured. These credential and
custody paths are separate from the workload's packs, runtimes, and scratch.

Choose a runtime image that includes Bubblewrap and trusts the API's HTTPS
endpoint. Set a node-approved `containerSecurityContext.seccompProfile` where
necessary for unprivileged namespaces. Sensor pools default to the API origin's
secure `/ws` endpoint for rule notifications. Use `notifierWsUrl` for a separate
secure route.

Set each pool's `egress` to its complete list of Kubernetes NetworkPolicy rules
if the chart should own that policy. Allow DNS, the internal API Service health
check, the configured HTTPS API, any sensor notifier route, and the destinations
required by workloads. Reserve PostgreSQL egress for pools explicitly using
`managedPostgres`. When `egress` is omitted, supply the corresponding policy
through the cluster. Verify that other policies do not grant wider access.

Existing `actionWorkers` and `sensorWorkers` can run alongside the manager pools
for migration. Drain and remove those pools, then set both lists to `[]` when all
work should go through managed agents. For rollout checks, see the [API-only
manager cutover guide](https://github.com/attune-system/attune/blob/v0.11.6/docs/deployment/api-only-managers.md#first-party-chart-and-installer-cutover).

### Provision managed PostgreSQL credentials

- Set `managerDatabase.postgresUrl` to a credential-free PostgreSQL URL with
  `sslmode=verify-full`. Require SCRAM for the manager roles. Set `caSecret`
  to mount `ca.crt` under `/var/run/attune-postgres` if the database uses a
  custom CA. Set `loginPrefix` to a role prefix unique within the PostgreSQL
  cluster and `apiDatabaseRole` to the API's existing PostgreSQL role.
- Supply `adminSecret` with the `pg_service.conf` key defining the
  `attune-manager-provision` service. The Job waits for the database credential
  migration, then provisions roles and guarded operations using that service.
  All provisioning connections enforce `sslmode=verify-full`. Use a database
  hostname that matches its certificate and configure `sslrootcert` in the
  service file if the administrator connection needs a custom trust root.
  The administrator must be able to install grants and change function ownership.
- Supply a separate `supervisorSecret` with `password` and `url` keys. The Job
  creates the `<loginPrefix>_supervisor` login from the password when absent.
  The Supervisor mounts only the verified TLS connection URL. Rotate this
  installation credential in PostgreSQL and the Secret together, then restart
  the Supervisor to load it.
- Keep Pod and ServiceAccount creation in the namespace under trusted operators.
  The API uses TokenReview and namespaced Pod reads. The Supervisor uses Pod
  reads. The chart projects an audience-specific token only for the database
  pools. Those pool ServiceAccounts have no Kubernetes API grants.

The connection budget allows two PostgreSQL connections per managed PostgreSQL
replica during rotation, and one reconciler connection per Supervisor replica.
The managed PostgreSQL readiness probe checks the local credential health
signal. API-backed work can continue during a database probe failure.

To retire a pool or switch it to API-only, first set its `replicas` to zero
while it is still in `managedPostgres` mode. After the Supervisor retires its
existing logins and drains their sessions, remove the pool or switch its mode.
When retiring the last managed PostgreSQL pool, verify there are no active
managed logins, then have the DBA disable the dedicated `<loginPrefix>_supervisor`
login and terminate its remaining sessions before removing the chart's database
provisioning configuration or rolling back to a chart without managed mode.
Helm resource removal leaves PostgreSQL roles and grants in place.

### Operator-staged recorded admission

Set `recordedAdmission.enabled` to run an offline-provisioned installation
with a dedicated database login per process. For a fresh Cloud SQL database,
use the [managed PostgreSQL bootstrap](https://github.com/attune-system/attune/blob/main/docs/deployment/managed-postgresql-bootstrap.md).
It provisions the recorded transport and reader, and verifies the ledger
after the offline migrator runs the canonical migrations. Existing
installations use the [ownership and cutover runbook](https://github.com/attune-system/attune/blob/main/docs/deployment/recorded-rule-admission-rollout.md).
The profile supports fresh Helm installs and quiesced upgrades. It uses
offline database provisioning and migrations. Leave PostgreSQL credential
provisioning disabled and perform any manager-pool or storage cutover separately.

```yaml
security:
  existingSecret: attune-infrastructure
database:
  host: attune-db.example.com
  postgresql:
    enabled: false
corePack:
  deploymentTokenSecret: attune-core-registrar
api:
  replicaCount: 2
executor:
  nodeSelector:
    kubernetes.io/hostname: executor-node
recordedAdmission:
  enabled: true
  quiesced: true
  generation: ""
  sharedSecret: attune-runtime-common
  caSecret: attune-postgres-ca
  readinessSecret: attune-recorded-reader
  initialUserSecret: attune-initial-admin
  api: [cohort-api-a, cohort-api-b]
  executor: [cohort-executor]
  notifier: [cohort-notifier]
  supervisor: [cohort-supervisor]
  actionWorkers:
    full: [cohort-worker]
  sensorWorkers:
    default: [cohort-sensor]
```

The lists assign distinct existing immutable Secrets to the configured process
slots. Use the declared worker and sensor pool names as keys. Every slot
requires `database-url` for its dedicated PostgreSQL login. Each API, executor,
notifier and action worker Secret also requires `identity.json` with the staged
`snapshot`, `instance`, and `boot`. The entrypoint receives a read-only,
service-owned 0600 copy. Only the init container mounts the Secret projection.
Use the database certificate hostname and append
`sslmode=verify-full&sslrootcert=/var/run/attune-postgres/ca.pem` to each
database URL. The chart projects `ca.pem` from `caSecret`.
The common runtime Secret must contain only shared runtime settings such as MQ,
signing, encryption and storage settings. Keep database, DBA, migration and
rollout operator credentials out of it. Existing worker sandbox and node options
are rendered on the corresponding StatefulSets. For Bubblewrap on nodes with
installed profiles, set the pool's `bubblewrapProfiles.appArmor` and
`bubblewrapProfiles.seccomp`, its node selector, and
`ATTUNE_WORKLOAD_SANDBOX=bubblewrap`. The chart sets private pod users and the
required proc mount. Set `sensorWorkers[].apiUrl`
to preserve a sensor's existing HTTPS ingress override.

Create `readinessSecret` with key `pg_service.conf` and a section named
`[attune-recorded]`. Supply the certificate hostname, port, database, and
readiness login credentials in that section. Use the dedicated reader granted
`current_recorded_consumer_evidence(uuid)` by the PostgreSQL bootstrap. The
API readiness sidecar and Helm hook verify the CA and hostname, match the
active generation and the expected number of identities per role, and
require a current observation for every expected identity. The ordinary API
Service removes Pods when the sidecar's check fails. The blocking Helm hook
rechecks after core publication and content readiness. A missing Secret or
key blocks the affected Pod. Missing or expired evidence keeps the API Pod
unready and fails Helm at the deployment deadline.

The internal bootstrap API Service selects Pods from the configured recorded
generation and publishes endpoints before those Pods are ready. The executor,
direct action workers, and bootstrap Jobs use it and check `/health/ready`
for platform startup. It keeps the same name and selector when a Helm upgrade
retains the cohort. Its full API listener remains protected by normal Attune
authentication and authorization, but Kubernetes readiness does not restrict
this Service. The recorded profile therefore installs an ingress NetworkPolicy
for API Pods that permits the labeled bootstrap clients and the web and MCP
proxies from the same Helm release. Use a CNI that enforces NetworkPolicy. If
an approved in-cluster client runs outside the release, add a separate,
narrowly scoped ingress policy for that client's Pod or namespace selector.
Do not route general clients to the bootstrap Service.

Keep web ingress on the chart's web Service. That Service serves the UI and
proxies API and WebSocket traffic to the ordinary readiness-filtered Services.
Do not point ingress directly at either the ordinary API Service or the
bootstrap API Service.

#### First install

1. Keep ingress disabled while setting up the installation. Install with
   `quiesced: true` if you need Helm to create infrastructure before starting
   the service cohort. For a cutover, drain the original Deployments and wait
   for their Pods to exit before enabling this profile.
2. Stage and bind the complete reporter roster offline, prepare all service
   Secrets, and activate the receipt. Set `recordedAdmission.generation` to
   the activated UUID and set `quiesced: false`. Run
   `helm upgrade --install RELEASE CHART -n NAMESPACE -f values.yaml --wait --wait-for-jobs --timeout 20m`.
3. For a fresh database, set `initialUserSecret` if the initial administrator
   needs to be created. Supply `DB_USER` and `DB_PASSWORD` for the dedicated
   bootstrap login and `TEST_LOGIN`, `TEST_DISPLAY_NAME`, and `TEST_PASSWORD`
   for the initial Attune administrator. The Job uses the configured database
   hostname and verifies TLS against the same CA. Use the existing
   [deployment credential procedure](#supply-the-deployment-credential) to
   sign in through a local port-forward and create the registrar Secret while
   Helm is waiting on pack publication. Remove `initialUserSecret` from
   subsequent upgrades, including the ingress upgrade, and retire its database
   login after bootstrapping. Retain the registrar Secret for the blocking
   core publication checks on active upgrades.
4. Confirm the recorded readiness hook passes before enabling ingress. An
   ingress-only Helm upgrade can keep the existing generation and Pods.
   If the install times out while you create the registrar token, keep
   ingress disabled and use the full restart procedure below to retry.

When upgrading an ordinary release from a chart that predates
`recordedAdmission`, prefer a complete values file merged with the new chart
defaults. Chart 0.11.12 also treats an absent profile as disabled so that a
plain `--reuse-values` upgrade keeps the ordinary deployment topology.

#### Restart the recorded cohort

1. Pause admission and drain in-flight work. Set `quiesced: true` and upgrade
   with `--wait`. Confirm all Pods with `attune.dev/recorded-profile=true` in
   this release have terminated before changing their Secrets.
2. Create fresh reporter logins and immutable Secrets. Stage a new generation
   with fresh boot IDs for every reporting slot, bind the complete roster,
   and activate the new receipt while the cohort is stopped.
3. Set the new generation and Secret names, clear `quiesced`, and upgrade
   with `--wait --wait-for-jobs`. Confirm the recorded readiness hook succeeds
   before reopening admission. Retire the old credentials only after their
   sessions and references are gone.

The one-Pod StatefulSets use OnDelete updates. Use this procedure for any
restart, eviction recovery, or change to the cohort's pod templates. The
old identity cannot reclaim a consumed boot. Use graceful termination and
recover forward with a fresh generation if startup fails.
