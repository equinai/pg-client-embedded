# pg-client-embedded

PostgreSQL client tools packaged as per-platform npm packages. They are the companion to [`@embedded-postgres/*`](https://github.com/leinelissen/embedded-postgres), which ships only `initdb`, `pg_ctl` and `postgres`:

- **dump / restore:** `pg_dump`, `pg_restore`, `pg_dumpall`, `psql`
- **major upgrade:** `pg_upgrade`, `pg_controldata`, `pg_resetwal`, `vacuumdb` — with the server's `postgres` / `pg_ctl` / `initdb`, the full set `pg_upgrade` checks for in each bin dir (`check_bin_dir()` in `src/bin/pg_upgrade/exec.c`). Since `pg_upgrade` takes one bin dir per cluster, symlink the server package's three binaries beside these tools (see `scripts/upgrade-smoke-test.sh`).

The tools are built from the official PostgreSQL release tarball, **the same version as the embedded server**. Your dump/restore client then comes from one pinned Postgres release, and nothing is needed on the PATH.

## Packages

| Package | OS | CPU |
|---|---|---|
| `@equin/pg-client-darwin-arm64` | macOS 13+ | ARM64 (Apple Silicon) |
| `@equin/pg-client-darwin-x64` | macOS 13+ | x64 (Intel) |
| `@equin/pg-client-linux-arm64` | Linux (glibc 2.35+) | ARM64 |
| `@equin/pg-client-linux-x64` | Linux (glibc 2.35+) | x64 |

Add all four as `optionalDependencies`. bun/npm installs only the one matching the platform. The binaries are at:

```
node_modules/@equin/pg-client-<platform>/native/bin/<tool>
```

The packages have no install scripts.

## Versions

The package version is the PostgreSQL version: `18.3.0` = PostgreSQL 18.3, which matches `@embedded-postgres/*@18.3.0-beta.*`.

## Build details

- **Linked in:** libpq, plus zlib on Linux. On macOS zlib is the system `libz`. The only other dependency is the C library.
- **Left out:** no OpenSSL, GSSAPI, LDAP, ICU or readline. These tools talk to a local cluster over a Unix socket or localhost.
- **zlib is included**, so compressed `-Fc` archives work both ways. lz4 and zstd are left out.
- **CI proves every build before publishing:** the linked-library check in `scripts/build.sh`, then `scripts/smoke-test.sh`. The smoke test runs a real dump → restore round trip against the matching `@embedded-postgres` server, and checks every tool's version equals the server's. `scripts/upgrade-smoke-test.sh` then runs `pg_upgrade` from the previous major (its newest published `@embedded-postgres` server and `@equin/pg-client`) to this build: a live `--check`, the upgrade (`--clone` on macOS, `--copy` on Linux), the dumps before and after compared, and the old cluster restarted on its own major. The upgrade tools ship from 18.7.1 and 19.0.1 on (`UPGRADE_FROM_MIN_MAJOR` in the workflow); builds of major 18 have no previous major to upgrade from and skip it with a notice.

## Publishing a new release

**Automatic, nothing to do.** The *Build and Publish* workflow runs daily. Its `resolve` job publishes the two newest PostgreSQL majors `@embedded-postgres` has released (`KEPT_MAJORS`: the newest, and the previous one a project still on it pins and upgrades from). For each, it takes the newest `@embedded-postgres/linux-x64` release of that major (by version, e.g. `18.4.0-beta.17`), derives the PostgreSQL release from it (`18.4`) and the package version (`18.4.0`). Each version not on npm yet is built, smoke-tested on all 4 platforms against that server, published and tagged (`v18.4.0`) by `release.yml`, called once per version, so one major's build never holds back another's publish. If every version is already published, the run stops after `resolve`. A previous major's release is published under the `pg<major>` dist-tag, since npm never moves `latest` backwards. Nothing in the repo pins a version: `scripts/build.sh` takes `PG_VERSION` from the environment (required) and fetches the release's checksum beside the tarball.

**Manual:** run the workflow (Actions → Build and Publish → Run workflow) with a version, e.g. `18.4.1` for a rebuild of PostgreSQL 18.4 or `17.10.0` for an older major. The PostgreSQL release is its `major.minor`, the server is the newest `@embedded-postgres` release of it (the run fails if there is none). Pushing a tag `v<version>` does the same.

A version already on npm is never published again: the run (and each package within it) is a no-op, so a failed run can simply be re-run. Pushes to `main` and pull requests resolve the newest server of each published major and build + smoke-test them, but never publish.

GitHub disables scheduled workflows on a repository with no activity for 60 days; re-enable it with `gh workflow enable "Build and Publish" -R equinai/pg-client-embedded`.

Publishing needs an `NPM_TOKEN` repo secret with publish access to the `@equin` npm scope.

To build locally: `PG_VERSION=18.4 bash scripts/build.sh`.
