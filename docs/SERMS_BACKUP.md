# SERMS Backup — Full Weekly + Differential Daily

## Where things live (Azure vs GitHub)

| Piece | Lives in | What |
|---|---|---|
| Backup **data** | **Azure Blob** (`serms-backups` container, deterministic `capst…` account in `infra/modules/stores.bicep`) | `full/*.sql.gz`, `differential/*.sql.gz`, `manifest/*.txt` — private, never in Git |
| **Schedule/runner** | **GitHub Actions** (`.github/workflows/backup-serms.yml`) | Daily cron 18:00 UTC = 02:00 SGT; runs `scripts/backup-serms.sh`, then the runner is wiped |
| **Recipe** | This repo | Workflow + script + this doc only. No dumps, no secrets (Axiom A-02) |
| Source data | `shared-mysql` Container App (DB `serms`) | Dumped nightly via `az containerapp exec` (works despite internal ingress) |

Backs up: SERMS MySQL database only. **Not covered:** Supabase receipt files (bucket `cash_advances`) and Redis — back those up separately if needed.

## Backup types

| Type | When (02:00 SGT) | What it copies | Restore needs |
|---|---|---|---|
| **Full** | Sunday | Everything: `mysqldump --single-transaction --databases serms`, gzipped. Records starting binlog in `manifest/latest-full.txt` | Full only |
| **Differential** | Mon–Sat | All changes **since the last Full**: `mysqlbinlog --database=serms` over every completed binlog since the Full, as replayable SQL | Last Full + latest Differential |

`shared-mysql` runs with binary logging (`--log-bin=mysql-bin`, 7-day expiry — `enableMysqlBinlog` in `stores.bicep`), rotated daily by the script. Retention: Fulls 35 days, Differentials 10 days (pruned by the script). This is container MySQL, not Azure Database for MySQL, so managed PITR/Azure Backup does not apply.

## First activation (order matters)

> ⚠️ Redeploying `shared-mysql` with new binlog args creates a new revision. With `persistDatabases=false` (default, `apps.bicep`) its data is ephemeral and is **lost** on revision swap. Export a dump first if the DB has data you need.

1. (If MySQL has data + persistence off) Local export: see `docs/ACCOUNT_ROTATION_RUNBOOK.md` (`mysqldump … > backup.sql`). Optionally redeploy with `-PersistDatabases` via `scripts/deploy.ps1` so data survives restarts.
2. Deploy updated stores: `deploy-infra` workflow → `module=core`, or `az bicep build` (§ verification) + your normal deploy path.
3. GitHub → Actions → **backup-serms** → Run workflow → mode `full`. Confirms baseline + `manifest/latest-full.txt` exists in Blob.
4. Leave the daily schedule on. Verify blobs: `az storage blob list --account-name <capst…> --container-name serms-backups`.
5. **Test one restore** (below) into a scratch database before trusting it.

Manual run anytime (local, needs `az login`): `./scripts/backup-serms.sh full|differential|auto` or `--self-test`.

## Restore

```bash
# 1. Download latest full + latest differential (names from manifest/*.txt)
az storage blob download -n serms-backups --name full/serms-full-<ts>.sql.gz \
  --account-name <capst...> --file full.sql.gz
az storage blob download -n serms-backups --name differential/serms-diff-<ts>.sql.gz \
  --account-name <capst...> --file diff.sql.gz
gunzip full.sql.gz diff.sql.gz

# 2. Import into shared-mysql (full creates/uses the serms DB; differential replays on top)
az containerapp exec -n shared-mysql -g rg-capstone \
  --command "sh -c \"mysql -uroot -p\$MYSQL_ROOT_PASSWORD serms\"" < full.sql
az containerapp exec -n shared-mysql -g rg-capstone \
  --command "sh -c \"mysql -uroot -p\$MYSQL_ROOT_PASSWORD serms\"" < diff.sql
```

For a scratch test, create a throwaway database first and check table/row counts match before dropping it. Note: Full-only restore = step 1 + first import only (point-in-time = Sunday 02:00 SGT); Differential gets you to last night.

## Subscription rotation / expiry

Blob backups live in the same student subscription — they die with it. Before teardown/account rotation, download the latest Full + Differential locally (commands above, keep the `.gz` files). GitHub is **not** a backup target for dumps (expense data).

## Limits

- GitHub cron is approximate (can drift hours); SGT date decides Full vs Differential, so drift within the day is harmless.
- If `shared-mysql` is scaled to 0, the run fails loudly in Actions — DBs run `minReplicas: 1` by default (`apps.bicep` stores module).
- Differential ships as generated SQL text (reliable through `az containerapp exec`) instead of raw binlog files; revisit only if the DB grows large.
- The `mysql:8.0` image has no `mysqlbinlog`; the script fetches it once per container from the MySQL minimal tarball into `/tmp/mysqltools` (re-fetched after container restarts).
- Do not rotate the storage account primary key without redeploying `stores.bicep` — ACA environment storage caches the key from deploy time, and remounts fail with `Permission denied` until the template is redeployed (verified live).
