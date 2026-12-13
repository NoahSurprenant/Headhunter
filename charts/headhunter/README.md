# Headhunter Helm chart

Deploys Headhunter: the ASP.NET Core API (which also serves the Angular client) and, optionally, the
things around it:

- **SQL Server** (`mssql`): a StatefulSet with its data volume and a backup volume (or an NFS export).
  You can also bring your own server (`database.host`).
- **PostgreSQL** (`postgres`, with `database.provider: Postgres`): the same, in place of SQL Server. The migration
  Job then runs `/app/efbundle-postgres`, backs up with `pg_dump -Fc` onto the volume at
  `migrations.backup.pgDirectory`, and sql-exporter uses its PostgreSQL collectors (`pg_standard`, `pg_activity`,
  `pg_query_stats`, `pg_storage`). `ci/postgres-values.yaml`
  is a working example. To move data from SQL Server, run `/app/convert` (see the repository readme).
  With `postgres.cloudnative.enabled` the operator CloudNativePG (installed separately) runs it instead: a primary
  and a replica on separate nodes, with failover, the `postgres` Service always on the primary
  (`ci/postgres-cloudnative-values.yaml`). The data is not carried over from the Deployment: restore a `pg_dump`
  archive into the new primary.
- **A migration Job** (`migrations`): applies the image's EF Core migrations, after backing up the
  database. It works the same way as GrifballWebApp's chart.
- **sql-exporter** (`sqlExporter`): Prometheus metrics for SQL Server. Its collectors:
  - server-wide statistics;
  - writes and reads per server, database and file type, with their stall (latency per write and
    per read);
  - the plan cache's top statements and wait types.
- **NetworkPolicies** (`networkPolicy`), and a Kubernetes **Ingress** or Traefik **IngressRoute**.

Published to `oci://ghcr.io/noahsurprenant/charts/headhunter`, signed keyless with cosign by
`.github/workflows/helm-chart.yml`. Versions are `<Chart.yaml major.minor>.<workflow run number>`.

## Quick start

```sh
kubectl create namespace headhunter
kubectl create secret generic headhunter-secrets -n headhunter --from-literal=SA_PASSWORD='<a strong password>'
helm install headhunter oci://ghcr.io/noahsurprenant/charts/headhunter -n headhunter \
  -f charts/headhunter/ci/minimal-values.yaml
```

`ci/minimal-values.yaml` is the smallest working install. `ci/full-values.yaml` turns everything on,
the way the homelab runs it.

## PostgreSQL on CloudNativePG

`postgres.cloudnative.enabled: true` runs PostgreSQL through the [CloudNativePG](https://cloudnative-pg.io) operator
instead of the chart's single Deployment, for a replica and automatic failover. Example: `ci/postgres-cloudnative-values.yaml`.

**Needs:** the operator installed in the cluster first (its CRDs and controller; the chart doesn't install it), and
`database.provider: Postgres`. A PodMonitor (`cloudnative.podMonitor`) also needs the Prometheus Operator CRDs.

**How it works**

- The chart creates one CloudNativePG `Cluster` (`cloudnative.clusterName`, default `postgres-ha`) with
  `cloudnative.instances` instances (default 2: a primary and one replica). Each instance gets its own volume from
  `postgres.persistence` (size and storage class), created by the operator, and a node of its own (required pod
  anti-affinity), so losing a node loses one copy. The replica streams the primary's write-ahead log.
- If the primary's pod or node fails, the operator promotes the replica, and the old primary rejoins as a replica
  when it is back. Replication is asynchronous by default, so a failover can lose the last moments of writes;
  `cloudnative.synchronous` (for example `{ method: any, number: 1 }`) makes a commit wait for the replica, at the
  cost of writes stalling when it is down (add `dataDurability: preferred` to avoid that).
- The `postgres` Service (`postgres.service`) and the LoadBalancer select the current primary, so the app, the
  migration Job, the backups and the exporter connect unchanged. The instances carry the label `app: <postgres.name>`
  as the Deployment's pod did, so the NetworkPolicies and the backups' node affinity still apply to them.
- The administrator is `postgres` with the password the operator generates in the Secret `<clusterName>-superuser`
  (key `password`); the chart's pods read it from there unless `postgres.password.secretName` is set.
- The Deployment and its volume claim are not created. `resources`, `configuration`, `nodeSelector`,
  `tolerations`, `podLabels` and `podAnnotations` of `postgres` apply to the instances; `securityContext`,
  `image` and `extraEnv` do not (see `cloudnative.image` and `cloudnative.extraSpec`).
- The Cluster is never pruned by Argo CD or deleted by `helm uninstall` (it holds the database).
- NetworkPolicy: the instances may reach each other and the API server (their instance manager calls it); the
  operator's pods (`networkPolicy.postgres.operatorFrom`) may reach them on 5432 and 8000. Set
  `networkPolicy.postgres.apiServerTo` to the API server's address, and `metricsFrom` to your scraper for port 9187.

**Switching from the Deployment.** The data isn't carried over, and the new Cluster starts empty:

1. Take a `pg_dump -Fc` archive of the database (the chart's backup, or by hand) to a volume you can read afterwards.
2. Set `postgres.cloudnative.enabled: true`. The Deployment goes; its volume claim stays (it is never pruned),
   as a copy to go back to.
3. Restore the archive into the new primary (`pg_restore --no-owner -d <database> -j 4`, against the `postgres`
   Service), then run the migrations as usual.

**Not included:** archiving the write-ahead log for point-in-time recovery (the nightly `pg_dump` backups still
cover that role; `cloudnative.extraSpec` can add a `backup` section and a plugin).

## Migrations

Every step runs from the app image being deployed. The image carries:

- `/app/efbundle`, the EF Core migrations bundle;
- `/app/migrations.txt`, the list of migrations it contains;
- `sqlcmd`.

So the migrations always match the app. The Job's steps:

1. **wait-for-database:** waits until the database answers: SQL Server accepts a login and the database is `ONLINE`,
   or PostgreSQL answers a query. See **Waiting for the database** below.
1. **configure** (only with `mssql.configuration`): applies server settings with `sp_configure`, e.g.
   `max degree of parallelism`. It changes only the ones that differ, and logs each change.
2. **check-pending:** compares `/app/migrations.txt` with `__EFMigrationsHistory`. It **fails** if the
   database has migrations the image doesn't (an older image on a newer schema).
3. **backup** (`migrations.backup.enabled`): if anything is pending and the database exists, writes a
   `COPY_ONLY, COMPRESSION, CHECKSUM` backup to `<migrations.backup.directory>/<prefix>-<UTC time>.bak`.
   SQL Server writes it, to its backup volume. Old backups are not pruned. With PostgreSQL the step writes a `pg_dump -Fc`
   archive, `<database>_<date>_<time>.dump`, to `migrations.backup.pgDirectory`; `migrations.backup.scheduled` adds a
   nightly CronJob that writes the same, and `migrations.backup.retention` a CronJob that prunes them (newest
   `keepLast`, anything younger than `keepDays`, and with `onePerDay` only the newest of each day among the rest). Both are off by default and PostgreSQL only. Retention only knows the `<database>_<date>_<time>.dump` names: `headhunter-premigrate-*.dump` files from an
   earlier chart version stay until they are deleted by hand.
4. **migrate:** runs the bundle, or does nothing when nothing is pending. Then, with
   `database.recoveryModel`, it sets the database's recovery model if it differs.

The Job doesn't retry a failure (`backoffLimit: 0`): a step's own failure fails it at once. Its name carries a hash of
its pod spec and the release revision, so a new image or new settings make a new Job.

**Waiting for the database.** A database that isn't up yet isn't a failure. The wait has two clocks
(`files/wait-for-database.sh`, tested by `tests/wait-for-database/run.sh`):

- **Unreachable or still starting** (connection refused or timed out, host or network unreachable - its pod not
  scheduled yet, or scaled to zero - PostgreSQL "starting up" / "not yet accepting connections" / "in recovery mode" /
  "too many clients", SQL Server Msg 904/922/952/983, `RECOVERING` or "script upgrade mode" after an image update): it
  waits up to `activeDeadlineSeconds - workSeconds - 300` (82500 s, almost 23 hours, by default).
- **Errors waiting can't cure** (login or password authentication failed, `pg_hba.conf`, certificate errors, "does not
  exist", `SUSPECT`/`OFFLINE`/`RESTORING`, an external `database.host` that doesn't resolve, any error it doesn't
  recognise): it gives up, saying why, once one has lasted `waitSeconds` (300 s) in a row. The chart's own server's name
  not resolving only means its Service isn't there yet, so that is waited for.

It logs `Still waiting after <n>m: <why>` on the first failed try and then every 5 minutes, and ends itself with
`Giving up after ...: <why>` before the pod's deadline, so the failed pod and its log stay. The app's
`wait-for-migrations` and the scheduled backup wait with the same functions, `waitSeconds` in all.

**Time limits.** The steps after the wait (configure, check-pending, backup, migrate) have `migrations.workSeconds`
(3600 s) together, from when the database answers; it is also the migrations' command timeout. Each runs through
`files/migration-step.sh`, which stops a step still running then with `Stopped <step>: ... ran past
migrations.workSeconds` (exit 124) and passes a pod's TERM on to the step. `activeDeadlineSeconds` (86400) is each
pod's deadline, counted from when that pod starts on its node (not while it waits to be scheduled); the Job has none
of its own, so a pod that can't be scheduled waits, Pending, until someone looks. It must be at least
`workSeconds + 360`; a smaller one is refused at render time, and so is a `workSeconds` under 1 (unset after `helm
upgrade --reuse-values` from a chart without it: set it, or use `--reset-then-reuse-values`). To give the migrations
longer, raise `workSeconds`, not the deadline.

**Disruptions.** A pod stopped by a drain, preemption or eviction (`DisruptionTarget`) doesn't fail the Job
(`podFailurePolicy`): a new pod starts once it has gone, up to `migrations.disruptionRetries` (3) times, and waits and
checks again with its own deadline, so it has the whole wait and all of `workSeconds` again. A step cut short runs
again from the start: a backup writes a new file (each replacement that finds migrations pending adds one, at most
`disruptionRetries` more), and the bundle applies each migration in a transaction. A migration whose own memory use
gets its pod evicted (node pressure) is likely evicted again, so it fails the Job once the retries are used up. With
`backoffLimit` above 0, failed steps are retried too, sharing the limit.

**Ordering.** Under Argo CD the sync waves order the deploy: SQL Server (-2), then the Job (-1), then
everything else. A failed migration stops the sync, and the running app is left as it was. While the Job waits for the
database the sync stays Running at wave -1, and Argo CD doesn't auto-sync a newer revision until the Job ends or
someone terminates the operation (`argocd app terminate-op`). Terminating leaves the Job running; the next sync of a
changed spec makes a new Job beside it, and with pruning on removes the waiting one. With pruning off, delete the
waiting Job yourself after terminating, so two Jobs don't migrate at once. Under plain
Helm everything starts together. The app's `wait-for-migrations` init container (`app.waitForMigrations`)
holds it until the database has every migration in its image, without changing anything.

**Credentials.** The migrations connect as the administrator (`database.user`, default `sa`).
`database.connectionString` can give the app a different connection.

## Moving an existing install to the chart

Object names are fixed rather than prefixed with the release name. Each one that holds state or has an
immutable selector can be named to match an install that started as plain manifests:

| | Values |
|---|---|
| StatefulSet `mssql`, selector `app: mssql`, headless Service `mssql-headless` | `mssql.name`, `mssql.headlessServiceName` |
| Data claim `mssql-data-pvc` | `mssql.persistence.claimName` (or `existingClaim`), plus the same `size`, `storageClass`, `accessModes` |
| Backup claim and NFS PersistentVolume | `mssql.backup.claimName`, `mssql.backup.nfs.pvName`, `accessModes` |
| Deployment `headhunter`, selector `app: headhunter` | `app.name` |
| sql-exporter's selector `app.kubernetes.io/name: sql-exporter` | fixed |

**Data protection.** The claims and the PersistentVolume carry:

- `argocd.argoproj.io/sync-options: Prune=false,Delete=false`;
- `helm.sh/resource-policy: keep`.

So neither Argo CD nor `helm uninstall` deletes the database. The NFS PersistentVolume's reclaim
policy is `Retain` by default.

## Tests

- `helm unittest charts/headhunter`: unit tests (`tests/`).
- `sh charts/headhunter/tests/wait-for-database/run.sh`: the database wait's clocks and the steps' time limit (CI runs it
  under BusyBox too).
- `APP_IMAGE=headhunter:e2e charts/headhunter/e2e/run.sh`: end to end on a cluster. The script's
  header lists what it covers.
- Pull requests also lint and schema-check every `ci/*-values.yaml`, and run the end-to-end test on
  k3s.

## On demand

`onDemand.enabled` runs the release only while someone visits, through [Sablier](https://github.com/sablierapp/sablier):
a Traefik Middleware on the IngressRoute's route starts the app, SQL Server and sql-exporter (labelled into one
Sablier group, by default the release's namespace) on a request and stops them `sessionDuration` after the last one.
Their manifests carry no replica count, so Helm and Argo CD leave Sablier's alone. The migration Job pokes Sablier
before it waits for the database, so a deploy starts the group too (`onDemand.networkPolicy.sablierNamespace` limits
its egress to Sablier's namespace). It pokes again every minute while it waits, and a `keep-awake` sidecar (5m/16Mi,
limits 50m/32Mi, whatever `stepResources` says) keeps poking until the migration is done, so the database isn't
stopped under a slow start, a backup or a migration. Sablier needs a Role that may scale the Deployments and the SQL Server
StatefulSet by name. While stopped, SQL Server's LoadBalancer and sql-exporter's metrics are down;
`onDemand.ignoreUserAgent` keeps an uptime monitor from waking it. `ci/on-demand-values.yaml` is an example.
