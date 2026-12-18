# shared-github-actions

> **After merging to `main`:** run the [Patch release](../../actions/workflows/tag-release.yml) workflow to tag the release and advance `v1`.

Reusable GitHub Actions shared across multiple repositories.

## Actions

### `setup-doppler`

Installs the `doppler-export` shell script on `$PATH`. Consumers then pipe its output into the next command.

```yaml
- uses: remotebrowser/shared-github-actions/setup-doppler@v1

- shell: bash
  env:
    DOPPLER_TOKEN: ${{ secrets.DOPPLER_TOKEN }}
  run: |
    mapfile -d '' args < <(doppler-export flyfleet github --format=json \
      | jq -j 'to_entries[] | .key + "=" + .value + "\u0000"')
    flyctl secrets set --app flyfleet --stage "${args[@]}"
```

Do not pipe the default `dotenv` output straight into `flyctl secrets import`. `import` strips the surrounding quotes but does not reverse the escaping, so any value holding a `"`, a `\` or a newline lands in the app with the backslashes still in it — a JSON service-account key arrives as `{\"type\": ...}` and fails to parse. `import` also truncates a value at an unquoted `#`, and stops reading (silently, without an error) at the first line over 64 KiB. Passing values over argv with `flyctl secrets set`, as above, has none of those problems. `deploy-fly` and `test-on-fly` already do this for you.

`doppler-export <project> [config] [--format=dotenv|shell|json]`:
- `dotenv` (default) — `KEY="VALUE"` per line, with `\`, `"`, `$`, backtick, LF and CR escaped so every secret stays on one line. For `>.env` and real dotenv parsers. Decode the escaping before handing a value to a program.
- `shell` — `export KEY='VALUE'` with single-quote escape. For `source <(doppler-export ... --format=shell)`.
- `json` — single JSON object. For bespoke `jq` piping, and the safest source when you need exact bytes.

**Stderr output:**
- One line per downloaded key name (for easy visual confirmation / piping to `grep`).
- `::add-mask::` directives for values whose key matches (case-insensitive) `KEY`, `TOKEN`, `PASSWORD`, `PASSWD`, or `PWD`. Keys without those substrings (e.g. `LOG_LEVEL`, `ENVIRONMENT`) are not masked so they remain readable in workflow logs.

**Security notes:**
- Never redirect stderr. `::add-mask::` directives go there, and suppressing them defeats GitHub log redaction.
- Values shorter than 4 characters are silently not masked by GitHub. The script warns on stderr and names such keys.
- Token comes from `DOPPLER_TOKEN` in the step's `env:`, not from `$GITHUB_ENV`.
- Refuses to run under `pull_request_target` unless `ALLOW_PULL_REQUEST_TARGET=1`.
- For multiline values (certs, SSH keys) prefer `--format=shell` or `--format=json`; dotenv encodes their newlines as `\n` to keep each secret on one line, and downstream parsers vary in whether they decode it.
- If you store a genuine secret in a key whose name doesn't match the heuristic (e.g. `API` without `_KEY`), rename it to include one of the recognized substrings — the script will not mask it otherwise.

### `deploy-fly`

Deploy a Fly app. Builds a single stream of secrets and applies it with one `flyctl secrets set --stage` (values are passed over argv, so quotes, backslashes and newlines reach the app byte-for-byte), then `flyctl deploy --strategy <auto> --env GIT_REV=<github.sha>`. Strategy defaults to `bluegreen` for stateless apps; if the app has any volumes attached, the action auto-detects this (`flyctl volumes list`) and switches to `rolling` since bluegreen can't run a parallel green fleet against an exclusive volume. The stream is, in order:

1. **Doppler** — every key from the configured Doppler project/config.
2. **`onepassword-secrets`** input (optional): `KEY=op://<vault>/<item>/[section/]<field>` lines, each read from 1Password.
3. **`extra-secrets`** input (optional) — additional `KEY=VALUE` lines from the workflow. Applied last, so a key here overrides the same key from Doppler or 1Password.

`GIT_REV` is passed as a plain Fly env var (not a secret) via `flyctl deploy --env`, so the running app can self-report its deployed commit and the Machines API exposes it in `config.env` for status dashboards.

```yaml
- uses: remotebrowser/shared-github-actions/deploy-fly@v1
  with:
    doppler-token: ${{ secrets.DOPPLER_TOKEN }}
    doppler-project: flyfleet
    doppler-config: github
    # fly-api-token is optional when Doppler holds a FLY_API_TOKEN secret.
    # Pass it explicitly to override the Doppler value.
    app-name: flyfleet
    extra-secrets: |   # optional
      FEATURE_FLAG_X=enabled
      DEPLOY_ENV=${{ github.ref_name }}
```

`fly-api-token` resolution order: explicit input wins, otherwise pulled from Doppler under the key `FLY_API_TOKEN`. An input that is an `op://` reference is read from 1Password first, and is not staged as an app secret. If both are set and disagree, the input is used and a `::warning::` is logged. If neither is available, the action fails before any `flyctl` call.

`extra-secrets` values are not auto-masked in workflow logs — pass them via `${{ secrets.* }}` if they're sensitive. Stale-secret cleanup runs only when `doppler-token` or `onepassword-secrets` is set, and operates against the full union of Doppler, 1Password and `extra-secrets` keys, so none of these are ever flagged as stale. (Apps that used the previous behavior — where `GIT_REV` was a Fly secret — will see the stale `GIT_REV` secret cleaned up on the next deploy and replaced by the env var.)

To read secrets from 1Password, set `onepassword-token` to a service account token and list each secret in `onepassword-secrets`. A value uses the secret reference syntax of `op read` and `op run`, so the same reference works in a local `.env` file run through `op run`. The action installs the 1Password CLI only when `onepassword-token` is set, reads each reference with `op read`, masks each line of the value in the logs, and stages it with its exact bytes. A line that is not `KEY=op://...` or a reference that `op read` cannot read fails the deploy before any secret is set. `fly-api-token` can be a reference too, so the GitHub environment holds only the 1Password token:

```yaml
- uses: remotebrowser/shared-github-actions/deploy-fly@v1
  with:
    app-name: flyfleet
    onepassword-token: ${{ secrets.OP_SERVICE_ACCOUNT_TOKEN }}
    fly-api-token: op://flyfleet-staging/FLY_API_TOKEN/credential
    onepassword-secrets: |
      DATABASE_URL=op://flyfleet-staging/DATABASE_URL/credential
      SIGNING_KEY=op://flyfleet-staging/SIGNING_KEY/credential
```

Each Fly secret of the app that is not in the stream is unset on the next deploy, as with Doppler, so keep every secret of the app in the list.

To pass build-time arguments to the image build, use `build-args` (one `KEY=VALUE` per line, blank and `#` comment lines ignored). Each line is forwarded as `--build-arg KEY=VALUE` to `flyctl deploy`:

```yaml
- uses: remotebrowser/shared-github-actions/deploy-fly@v1
  with:
    app-name: flyfleet
    build-args: |
      BROWSER_BACKEND=daytona
```

For build-time credentials that must NOT persist in the image (e.g. a read token for a private package registry), use `build-secrets` instead — same `KEY=VALUE` per line format, forwarded as `--build-secret KEY=VALUE` (a BuildKit secret the Dockerfile reads via `--mount=type=secret,id=KEY`). Both inputs support the `$NAME` / `${NAME}` reference to a fetched Doppler/1Password/`extra-secrets` value; a literal value is passed through as-is (mask it via `${{ secrets.* }}`):

```yaml
- uses: remotebrowser/shared-github-actions/deploy-fly@v1
  with:
    app-name: corelens-lab
    build-secrets: |
      github_token=${{ secrets.GITHUB_TOKEN }}
```

To set plain (non-secret) runtime environment variables on the app, use `env` (one `KEY=VALUE` per line, blank and `#` comment lines ignored). Each line is forwarded as `--env KEY=VALUE` to `flyctl deploy`, alongside the built-in `GIT_REV`. Values land in the app config (visible via `flyctl config` and the Machines API), so keep secrets in `extra-secrets`/`onepassword-secrets`/Doppler. A `GIT_REV=...` line here overrides the built-in one:

```yaml
- uses: remotebrowser/shared-github-actions/deploy-fly@v1
  with:
    app-name: flyfleet
    env: |
      DEPLOY_ENV=${{ github.ref_name }}
      LOG_LEVEL=info
```

To make the pushed image findable later, set `image-label`. Fly otherwise tags each release image `deployment-<ulid>`, which names nothing a caller can look up; a label derived from the commit publishes it as `registry.fly.io/<app>:<image-label>`, so the exact artifact a commit produced can be redeployed without a rebuild:

```yaml
- uses: remotebrowser/shared-github-actions/deploy-fly@v1
  with:
    app-name: flyfleet
    image-label: git-${{ github.sha }}
```

That is what `image` consumes. Set it to an existing image reference and the action deploys that instead of building anything, which is how a rollback runs at pull speed rather than build speed. It is the same release otherwise — secrets are still synced, the strategy is still chosen from the app's volume count, machines are still started — so there is one deploy procedure rather than a separate rollback one. `dockerfile`, `build-args`, `build-secrets` and `image-label` are build-only and skipped when it is set:

```yaml
- uses: remotebrowser/shared-github-actions/deploy-fly@v1
  with:
    app-name: flyfleet
    image: registry.fly.io/flyfleet:git-e6f01889abc
```

To keep the app warm after a deploy, set `auto-start-machines: true`. Once the deploy succeeds, the action lists the app's machines and proactively starts any that are `stopped` or `suspended`, so the first incoming request doesn't pay a cold start. Each machine is started independently and retried with backoff (5 tries, exponential); a machine that came up on its own between the list and start is treated as already started. It only starts machines that aren't running, and never edits `fly.toml` or the app's autostart/autostop config:

```yaml
- uses: remotebrowser/shared-github-actions/deploy-fly@v1
  with:
    app-name: flyfleet
    auto-start-machines: true
```

To deploy a batch job that runs on a schedule, set `schedule` to `hourly`, `daily`, `weekly` or `monthly`. `flyctl deploy` ignores a Machine that `flyctl machine run --schedule` made, and makes an unscheduled Machine in its place, so a scheduled app gets no `flyctl deploy` release. The action builds and pushes the image with `flyctl deploy --build-only --push` (tagged `image-label`, or `git-<sha>` when that is empty), stages the secrets as usual, and then:

- updates each Machine of the app that has a schedule with `flyctl machine update --skip-start`, so a deploy does not start a run;
- makes one with `flyctl machine run --restart no` when the app has none. A new Machine runs once at creation.

A Machine reads the staged secrets of the app when it is updated or made, so the next run gets the new secrets, and a secret that the stale cleanup unset is gone. The Machine settings come from `fly-toml`: `primary_region` (for a new Machine), the `size` and `memory` of the first `[[vm]]`, the command of its one `[processes]` entry, and `[env]`. The action splits the command on spaces, so a command with a quote or a backslash is refused; put such a command in the `CMD` of the image. `auto-start-machines` is ignored, because the schedule starts the Machine:

```yaml
- uses: remotebrowser/shared-github-actions/deploy-fly@v1
  with:
    app-name: nightly-report
    fly-toml: deploy/report.toml
    schedule: daily
    image-label: git-${{ github.sha }}
```

```toml
app = "nightly-report"
primary_region = "sjc"

[processes]
app = "python -m report.nightly"

[[vm]]
size = "shared-cpu-1x"
memory = "512mb"
```

See `deploy-fly/action.yml` for the full input list.

### `test-on-fly`

Deploy a throwaway Fly app, wait for a result marker file written by the container, pull logs back as an artifact, destroy the app. Secrets are staged the same way as `deploy-fly`: Doppler → `extra-secrets`, last write wins on duplicate keys. `GIT_REV` is passed as a plain env var via `flyctl deploy --env`. No stale-cleanup pass since the test app is freshly created.

```yaml
- uses: remotebrowser/shared-github-actions/test-on-fly@v1
  with:
    doppler-token: ${{ secrets.DOPPLER_TOKEN }}
    doppler-project: flyfleet
    doppler-config: github
    # fly-api-token optional — same resolution rules as deploy-fly.
    app-name-prefix: test-flyfleet-direct
    fly-toml: fly.test.toml
    dockerfile: Dockerfile.test
    extra-secrets: |   # optional
      MODE=direct
      CONTAINER_IMAGE=registry.fly.io/keep-chrome-live-ci:latest
```

A random hex suffix is appended to `app-name-prefix` to keep concurrent runs isolated. The deployed test container can read its commit SHA from the `GIT_REV` env var. `build-args` is also supported, with the same format and semantics as `deploy-fly`.

See `test-on-fly/action.yml` for the full input list.

### `container-health-check`

Build a Docker image, run it as a detached container, poll an HTTP endpoint until it returns the expected substring, dump the container logs, and remove the container. Optionally loads every key from a Doppler config and forwards them into the container — secrets stay in memory only (no `--env-file` on disk, no `$GITHUB_ENV` write).

Replaces the typical `docker build / docker run -e VAR1 -e VAR2 / curl loop / docker logs / docker rm` recipe with a single composite step.

```yaml
jobs:
  container:
    runs-on: ubuntu-22.04
    timeout-minutes: 5
    steps:
      - uses: actions/checkout@v4
      - uses: remotebrowser/shared-github-actions/container-health-check@v1
        with:
          doppler-token: ${{ secrets.DOPPLER_TOKEN }}
          doppler-project: flyfleet
          doppler-config: github
          image-name: flyfleet
          port-mapping: 8300:8300
          health-url: http://localhost:8300/health
          health-match: OK
```

When `doppler-token` is set, **every** Doppler key is forwarded to the container as `-e KEY` (value inherited from the step shell). Prune the Doppler config itself if any key shouldn't reach the container. Without `doppler-token`, the container runs with no extra env — use `extra-config` (below) to pass `-e KEY=VALUE` flags directly.

For anything else `docker run` accepts (`--network`, `-v`, extra `-e`, etc.) use the `extra-config` input. One flag per line, shell-split so quoted values work. Applied after the Doppler-derived `-e` flags, so an `-e KEY=...` here overrides the same key from Doppler:

```yaml
- uses: remotebrowser/shared-github-actions/container-health-check@v1
  with:
    image-name: getgather
    health-url: http://localhost:23456/health
    extra-config: |
      --network host
      -e CHROMEFLEET_URL=http://localhost:8300
```

To pass build-time arguments to the image, use `build-args` (one `KEY=VALUE` per line, blank and `#` comment lines ignored). Each line is forwarded as `--build-arg KEY=VALUE` to `docker build`. Useful for gating an optional feature behind a build arg, e.g. `BROWSER_BACKEND=daytona`:

```yaml
- uses: remotebrowser/shared-github-actions/container-health-check@v1
  with:
    image-name: mcp
    health-url: http://localhost:23456/health
    build-args: |
      BROWSER_BACKEND=daytona
```

For multiple endpoints on the same container, use `health-checks` (one JSON object per line). Checks run sequentially, each gets the full `health-timeout-seconds` budget. **Don't** add a follow-up `curl` step in the calling workflow — the container is removed in this action's `always()` step, so external polling after it returns will fail:

```yaml
- uses: remotebrowser/shared-github-actions/container-health-check@v1
  with:
    image-name: getgather
    health-checks: |
      {"url": "http://localhost:23456/health"}
      {"url": "http://localhost:23456/extended-health"}
    extra-config: |
      --network host
      -e CHROMEFLEET_URL=http://localhost:8300
```

`match` defaults to `OK` per check; pass `{"url": "...", "match": "ready"}` to override. `health-checks` wins over `health-url` when both are set.

Each poll uses `curl -fs "$url" | grep -q "$match"` once per second until success or `health-timeout-seconds` is hit. The container is `docker rm -f`'d on every outcome (success, health-check failure, build failure).

See `container-health-check/action.yml` for the full input list.

### `push-fly-image`

Tag a local Docker image and push it to `registry.fly.io/<app-name>:<tag>`. Wraps `flyctl auth docker` + `docker tag` + `docker push` so callers don't carry the auth setup themselves.

```yaml
- uses: remotebrowser/shared-github-actions/push-fly-image@v1
  with:
    image: ghcr.io/remotebrowser/chrome-live:latest
    app-name: keep-chrome-live
    fly-api-token: ${{ secrets.FLY_API_TOKEN }}
```

The `image` input must be in the local Docker daemon when the action runs. Built locally (`docker build`, [`container-health-check`](#container-health-check)) it already is. For images on a remote registry (e.g. GHCR), set `pull: true` and the action will `docker pull` it for you — caller is still responsible for authenticating to the source registry first if it's private. The action exposes the pushed URI as `outputs.image-uri` (`registry.fly.io/<app-name>:<tag>`) so downstream steps can reference the exact tag.

**Single-target by design.** To publish the same image to multiple Fly apps — even across different orgs — fan out via `strategy.matrix`, one row per target with its own `fly-api-token`. Each row gets fresh docker credentials, so per-org tokens stay isolated:

```yaml
publish-fly:
  needs: publish
  runs-on: ubuntu-22.04
  strategy:
    fail-fast: false
    matrix:
      target:
        - app: keep-chrome-live
          token_secret: FLY_API_TOKEN_KEEP_ORG       # org A
        - app: chrome-live-staging
          token_secret: FLY_API_TOKEN_KEEP_ORG       # same org, different app
        - app: chrome-live-mirror
          token_secret: FLY_API_TOKEN_PARTNER_ORG    # different org, different token
  steps:
    - uses: docker/login-action@v3
      with:
        registry: ghcr.io
        username: ${{ github.actor }}
        password: ${{ secrets.GITHUB_TOKEN }}
    - uses: remotebrowser/shared-github-actions/push-fly-image@v1
      with:
        image: ghcr.io/${{ github.repository }}:latest
        app-name: ${{ matrix.target.app }}
        fly-api-token: ${{ secrets[matrix.target.token_secret] }}
        pull: true   # docker pull --platform linux/amd64 first
```

`pull: true` makes the action `docker pull --platform linux/amd64 <image>` before tagging — saves the explicit pull step and also makes `act` on Apple Silicon work (the Fly registry is amd64-only, so the platform pin is always correct).

`${{ secrets[matrix.target.token_secret] }}` resolves the secret *name* from the matrix row to the actual secret *value* at step time — the YAML never holds a token. `fail-fast: false` keeps a failed push to one target from blocking the others.

For workflows that already use [`prepare-matrix`](#prepare-matrix), feed it `{app, token_secret}` entries and reference the output the same way.

See `push-fly-image/action.yml` for the full input list.

### `prepare-matrix`

Filter a JSON entry list down to user-selected items, or fall back to the full list when nothing is selected. Designed for a `prepare-matrix` job whose output feeds `strategy.matrix.include` (object array) or `strategy.matrix.<key>` (string array) via `fromJSON()`.

```yaml
jobs:
  prepare-matrix:
    runs-on: ubuntu-22.04
    outputs:
      matrix: ${{ steps.pm.outputs.matrix }}
    steps:
      - id: pm
        uses: remotebrowser/shared-github-actions/prepare-matrix@v1
        with:
          # One JSON value per line. Strings are quoted; objects use full JSON.
          # Add or remove an entry by adding/deleting a line — no commas, no brackets.
          entries: |
            { "env": "demo", "config": "fly", "app_name": "flyfleet"     }
            { "env": "dev",  "config": "dev", "app_name": "flyfleet-dev" }
          # Newline-separated list of selected keys. Each key is matched against
          # `key-field` of the entry (object array) or the entry value itself
          # (string array). Empty list → fall back to every entry, so on
          # push/pull_request triggers (where workflow_dispatch inputs are empty)
          # all entries run.
          selections: |
            ${{ inputs.demo && 'demo' || '' }}
            ${{ inputs.dev  && 'dev'  || '' }}
          key-field: env

  deploy:
    needs: prepare-matrix
    runs-on: ubuntu-22.04
    strategy:
      matrix:
        include: ${{ fromJSON(needs.prepare-matrix.outputs.matrix) }}
    steps:
      - run: echo "deploying ${{ matrix.app_name }} with config ${{ matrix.config }}"
```

For a string-array matrix, omit `key-field` and quote each entry:

```yaml
entries: |
  "direct"
  "pool"
selections: |
  ${{ inputs.direct && 'direct' || '' }}
  ${{ inputs.pool   && 'pool'   || '' }}
```

See `prepare-matrix/action.yml` for the full input list.

## Versioning

- Pin to `@v1` for auto-patch updates, or to a full commit SHA for strict supply-chain posture.
- Breaking changes bump to `v2` (and get a new moving `v2` tag).

After merging to `main`, run the **Patch release** workflow manually (`Actions → Patch release → Run workflow`) to create a new patch tag and advance the `v1` pointer.
