# apptainer-postgres-prefect

A Prefect 3 server with a PostgreSQL backend, run with Apptainer (or
Singularity) instead of Docker. It is the counterpart of `docker-compose.yaml`
on the `prefect3` branch of
[docker-prefect-postgres-flint](https://github.com/tjgalvin/docker-prefect-postgres-flint/tree/prefect3),
for a login or interactive node of a SLURM cluster where there is no Docker
daemon and no root access.

One script, `prefect-postgres.sh`, pulls the two images, starts both services as
ordinary user processes, waits until they are healthy, and stops them again.
What differs from one cluster to the next goes in one file,
`prefect-postgres.conf`.

## Requirements

- `apptainer` or `singularity` in `PATH` (run `module load ...` first if your
  site needs it). On a node whose time zone is not UTC it has to be Apptainer
  1.1 or SingularityCE 3.10, or later; see "Time zone".
- `bash` and `setsid`, which every Linux node has
- Internet access for the first start, to pull the images from Docker Hub

## Quick start

```bash
cp prefect-postgres.conf.example prefect-postgres.conf
$EDITOR prefect-postgres.conf   # part 1: the settings to review for this cluster
./prefect-postgres.sh config    # shows what will be used

./prefect-postgres.sh start     # first run pulls the images and creates the database
./prefect-postgres.sh status
./prefect-postgres.sh stop
```

`start` prints the address of the server when it is up. Run it from a `tmux` or
`screen` session if your site kills background processes at logout.

| Command | What it does |
| --- | --- |
| `start` | Start PostgreSQL, apply database migrations, then start the Prefect server, in the background. Safe to repeat. |
| `stop` | Stop the Prefect server, then PostgreSQL. |
| `restart` | `stop`, then `start`. |
| `status` | Report whether both are running and answering. Exit code 0 if they are. |
| `run` | Start both and stay in the foreground, showing the logs. Ctrl-C or SIGTERM stops both cleanly. For `tmux`, `screen` or a batch job. |
| `logs [postgres\|prefect]` | Follow the log files. |
| `env` | Print the `export PREFECT_API_URL=...` line for clients. |
| `config` | Print every setting as it will be used, with defaults filled in. Starts nothing. |
| `psql [args]` | Open `psql` on the database. |
| `pull [--force]` | Download the images without starting anything. `--force` refreshes them. |

## Pointing flows at the server

The Prefect API listens on all interfaces of the node, so jobs on compute nodes
can reach it by the node's host name:

```bash
eval "$(/path/to/prefect-postgres.sh env)"
# same as: export PREFECT_API_URL=http://<login-node>:4200/api
```

`env` also works from a compute node, as long as it sees the same filesystem: it
reports the node the server was started on.

## Opening the dashboard

The dashboard is at `http://<login-node>:4200`. The page makes its API calls
from your browser to `PREFECT_SERVER_UI_API_URL`, which defaults to
`http://<login-node>:4200/api`, so your browser has to be able to reach the node
under that name.

If you go through an SSH tunnel instead, tell the server so before starting it:

```bash
# prefect-postgres.conf
PREFECT_SERVER_UI_API_URL=http://localhost:4200/api
```

```bash
ssh -L 4200:localhost:4200 <login-node>     # then browse to http://localhost:4200
```

## Configuration

The launcher works without any configuration, but a few values depend on the
cluster it runs on. They live in one file so that none is overlooked:

| File | In git | Purpose |
| --- | --- | --- |
| `prefect-postgres.conf.example` | yes | Template. Lists every setting with a comment and its default. |
| `prefect-postgres.conf` | no (ignored) | Your copy for this deployment. The launcher reads it if it exists. |

```bash
cp prefect-postgres.conf.example prefect-postgres.conf
```

The template has two parts. **Part 1, "Review for every deployment"**, holds
the settings in the first table below; go through each one. **Part 2, "Usually
left alone"**, holds the rest, commented out at their defaults.

How the file is read:

- It is plain bash and is sourced by the launcher, so `module load ...` and
  `export ...` lines work in it.
- A value set in the file wins over the same variable in the environment.
- An empty value (`NAME=`) means "use the default".
- `./prefect-postgres.sh config` prints the outcome: every setting as the
  launcher will use it, and which file it read.
- To keep the file somewhere else, or to keep several, set
  `PREFECT_STACK_CONFIG=/path/to/file` in the environment. A path given this way
  must exist.

Each setting can also be given as an environment variable of the same name,
for anything the file does not set.

### Settings to review for every deployment

| Variable | Default | What to decide |
| --- | --- | --- |
| `module load ...` line | none | Whatever puts `apptainer` or `singularity` in `PATH` on your cluster. |
| `CONTAINER_RUNTIME` | `apptainer`, else `singularity` | Container command to use, if the automatic choice is wrong. |
| `PREFECT_STACK_DIR` | directory of the script | Where images, database, logs and pid files are kept. Needs a few GB, on storage that is never purged: not scratch space. See "Keep it off purged storage". |
| `APPTAINER_CACHEDIR`, `APPTAINER_TMPDIR` | `~/.apptainer/cache`, `/tmp` | The runtime's own download cache and scratch space for pulling. Move them if home or `/tmp` is tight. The launcher creates them if missing, so these two may be on purged scratch space. |
| `POSTGRES_PORT` | `5432` | Port PostgreSQL listens on, on `127.0.0.1` only. Must be free on the node. |
| `PREFECT_SERVER_API_PORT` | `4200` | Port of the Prefect API and dashboard. Must be free on the node. |
| `PREFECT_SERVER_PUBLIC_HOST` | host name of the node | Host name flows on compute nodes use to reach the server. |
| `PREFECT_SERVER_UI_API_URL` | `http://<public host>:<port>/api` | URL your browser uses to reach the API. Must be a full URL starting with `http://` or `https://`. See "Opening the dashboard". |
| `UVICORN_WORKERS` | `6` | Number of server worker processes. Lower it on a node with tight per-user limits. |
| `POSTGRES_IMAGE` | `docker://postgres:18` | Image URI, or path of an existing `.sif`. See "PostgreSQL version". |
| `PREFECT_IMAGE` | `docker://prefecthq/prefect:3-latest` | Image URI, or path of an existing `.sif`. Pin a release to match your Prefect client. |
| `POSTGRES_SOCKET_DIR` | `run/postgresql` | Host directory for PostgreSQL's unix socket. Change only if the filesystem cannot hold sockets. |
| `PREFECT_SERVER_UI_STATIC_DIRECTORY` | `prefect/ui` | Where the server unpacks its dashboard files. Change only if the filesystem has no file locking. |

### Settings usually left alone

| Variable | Default | Meaning |
| --- | --- | --- |
| `POSTGRES_USER` | `prefect` | Database user. Only used when the database is first created. |
| `POSTGRES_DB` | `prefect` | Database name. Only used when the database is first created. |
| `POSTGRES_PASSWORD` | generated | Database password. See below. |
| `POSTGRES_MAX_CONNECTIONS` | workers × 15 + 10 (100) | PostgreSQL `max_connections`. |
| `PREFECT_SERVER_API_HOST` | `0.0.0.0` | Address the Prefect API binds to. |
| `UVICORN_LIMIT_MAX_REQUESTS` | `4096` | Requests a worker serves before it is replaced. `0` turns this off; it is ignored with one worker. |
| `PREFECT_SERVER_SERVICES_DB_VACUUM_ENABLED` | `events,flow_runs` | What the database clean-up service prunes. |
| `PREFECT_SERVER_SERVICES_DB_VACUUM_RETENTION_PERIOD` | `1209600` (14 days) | Age in seconds after which it prunes. |
| `START_TIMEOUT` / `STOP_TIMEOUT` | `300` / `60` | Seconds to wait for a service to come up / shut down. |
| `START_SETTLE` | `10` | Seconds the Prefect server has to stay up, after first answering, before `start` reports it as up. |
| `START_ATTEMPTS` | `3` | How many times `start` starts the Prefect server if it exits while starting. `1` means no retry. |

The containers do not inherit the environment of your shell. To pass any other
Prefect setting into them, export it with the runtime's prefix, for example
`export APPTAINERENV_PREFECT_SERVER_LOGGING_LEVEL=DEBUG` (or
`SINGULARITYENV_...`). Such a line can go in `prefect-postgres.conf` too.

### Database password

If `POSTGRES_PASSWORD` is not set, a random one is generated on the first start
and kept in `database/postgres.password`, readable only by you. Nothing else
needs it: only the Prefect server talks to the database.

PostgreSQL stores the password when the database is created. Changing
`POSTGRES_PASSWORD` later does not change it, and the server will then fail to
log in. For the same reason the launcher generates a password only for a new
database: if the file is lost later, `start` refuses rather than writing a new
one. See "If files have gone missing".

If you do set `POSTGRES_PASSWORD` in `prefect-postgres.conf`, make the file
readable only by you (`chmod 600`).

### PostgreSQL version

The default image is `postgres:18`, the current release series with a long
support window (until November 2030). The compose file this is modelled on uses
`postgres:14`, which reached end of life in November 2026. Prefect needs
PostgreSQL 14.9 or newer.

A PostgreSQL data directory only works with the major version that created it,
so keep `POSTGRES_IMAGE` on one major version (`postgres:18`, not
`postgres:latest`) for the life of the database. Minor updates within it are
safe: `pull --force`, then `restart`.

#### Changing the PostgreSQL version

`start` refuses to run an existing database with an image of another major
version, and says which version the database needs. Then either:

- **Keep the database as it is.** Set `POSTGRES_IMAGE` back to the version it
  was created with, for example `docker://postgres:14`.
- **Start afresh.** Stop the services, move `database/` out of the way (or
  delete it), and `start` again. Everything the server holds is lost: run
  history, deployments, work pools, blocks and variables. Your flow code is not
  stored there.
- **Carry the data over.** Dump it with the old version and restore it into
  the new one (`pg_dump` / `pg_restore`), or use `pg_upgrade`. The launcher does
  not automate this; see the
  [PostgreSQL upgrade documentation](https://www.postgresql.org/docs/current/upgrading.html).

## What is stored where

Everything is under `PREFECT_STACK_DIR`:

| Path | Content |
| --- | --- |
| `images/` | The pulled `.sif` images. |
| `database/data/` | The PostgreSQL data directory. This is the state worth keeping. |
| `database/postgres.password` | The generated database password. |
| `prefect/` | The Prefect server's home directory and its copy of the dashboard files. |
| `logs/` | `postgres.log` and `prefect.log`. They are appended to and never rotated. |
| `run/` | Pid files and the PostgreSQL socket. |

To start again from an empty database, stop the services and delete
`database/`.

### Keep it off purged storage

Scratch space on most clusters is purged: files that have not been used for
some weeks are deleted. Do not put `PREFECT_STACK_DIR` there, nor the directory
with the launcher and `prefect-postgres.conf`. Use project or software space
that is never purged.

A purge does not wait for the services to stop, and a stack that runs for
months has files nothing touches in that time:

- **Database files.** PostgreSQL only reads the tables that are being used. A
  purge can delete the files of the others, and a database with files missing
  cannot be repaired, only restored from a copy.
- **Pid files and the password file.** They are read only when you run the
  launcher. Without the pid files, `status` reports running services as
  stopped.
- **The images.** A missing image is pulled again on the next start, which
  with a tag such as `3-latest` can be a newer version than before.

Only the container runtime's own directories, `APPTAINER_CACHEDIR` and
`APPTAINER_TMPDIR`, are fine on scratch space. The launcher creates them again
if they are missing.

### If files have gone missing

Before it starts PostgreSQL on a `database/` directory that already has
content, `start` checks for two files and refuses to go on without them:

- **"... has files in it but no PG_VERSION".** `database/data/` is not a
  complete database. If this was the very first start and it was interrupted,
  or if the database holds nothing you need, stop the services, delete
  `database/` and `start` again. Otherwise files were deleted from a database
  that was in use, and more than this one are probably gone: restore
  `database/` from a copy if you have one.
- **"a database exists ... but .../postgres.password is missing".** The
  launcher does not generate a new password here, because a new password does
  not open an existing database. Restore the file, or set `POSTGRES_PASSWORD`
  to the password the database was created with. If the password is lost, the
  data is not: as the owner of the files you can set a new password with
  PostgreSQL's
  [single-user mode](https://www.postgresql.org/docs/current/app-postgres.html#APP-POSTGRES-SINGLE-USER),
  which the launcher does not automate.

## How the server is run

As in the compose file, the server is `uvicorn` started directly on Prefect's
application, with several workers:

```
uvicorn --factory prefect.server.api.server:create_app --host 0.0.0.0 --port 4200 --workers 6 --limit-max-requests 4096
```

Started this way, each worker also runs Prefect's background services
(scheduler, clean-up and so on) in its own process, and no Redis is involved.
`prefect server start --workers N` would refuse this arrangement and insist on
Redis.

## Time zone

Both containers run on UTC, as they do under Docker, whatever the time zone of
the node. The launcher has to arrange that, because of what the container
runtime does with `/etc/localtime`:

- By default Apptainer and Singularity bind-mount the node's `/etc/localtime`
  into every container.
- In both images `/etc/localtime` is a symlink to
  `/usr/share/zoneinfo/Etc/UTC`. The mount follows the symlink, so the node's
  zone file ends up on top of the image's UTC zone file.
- Inside the container the zone named `UTC` is then the node's zone. The
  Prefect server asks for "now in UTC" by that name, and stamps what it writes
  with the node's wall-clock time labelled as UTC.

On a node that is not on UTC, every time the server generates itself is then
wrong by the node's UTC offset: when a flow run was created, when it started
and ended, and the times of its states. Times sent by clients, such as the
timestamp of a log line, are right. On a node at UTC+8, a new run does not
appear in the dashboard's "past 7 days" view until eight hours after it
started, and run durations can come out negative.

What the launcher does about it:

- It starts every container with `--no-mount /etc/localtime`, which drops that
  one default mount. This needs SingularityCE 3.10 or Apptainer 1.1, or later.
  Older releases accept the option but ignore it, with no more than a warning.
- So the option is not taken on trust. Before it starts a service, `start`
  checks inside that service's container that the zone named `UTC` is at
  offset zero, and refuses to start the service if it is not.

Times the two services write to `logs/` are in UTC as a result. The launcher's
own marker lines in those files (`===== ... starting ...`) are in the node's
local time.

### A deployment started before this was fixed

A server started with an earlier version of the launcher, on a node that is
not on UTC, has the problem. The fix takes effect when both services are
started again (`restart`): a running container keeps the mounts it was started
with.

- **Rows written before the restart keep their shifted times.** Nothing
  corrects them, and the launcher has no migration for it. Runs recorded
  before the restart stay where they are in the dashboard, off by the node's
  UTC offset.
- **A run that is in progress across the restart** gets a shifted start and a
  correct end, so its duration is wrong by the offset and can be negative.
- **The times in `logs/` change to UTC.** Until the restart the services wrote
  them in the node's local time.

## Differences from the Docker Compose setup

- **No container network.** Both services use the node's network directly, so
  the ports must be free on the node. On a shared login node somebody else may
  already hold 5432 or 4200; change `POSTGRES_PORT` and
  `PREFECT_SERVER_API_PORT` if so.
- **PostgreSQL listens on `127.0.0.1` only**, and every connection needs the
  password, including loopback. Loopback on a login node is shared with all
  other users, which is also why the password is generated rather than
  `prefect`.
- **Migrations run once, before the server.** `start` runs
  `prefect server database upgrade` in a single process and then starts the
  workers with `PREFECT_SERVER_DATABASE_MIGRATE_ON_START=false`. Otherwise all
  workers would try to migrate a new database at the same moment.
- **`PREFECT_SERVER_UI_API_URL`** points at the node the server runs on rather
  than at a fixed host name.
- **PostgreSQL 18 rather than 14.** See "PostgreSQL version".
- **The node's time zone has to be kept out of the containers.** Docker does
  not mount it; Apptainer and Singularity do. See "Time zone".
- **Nothing restarts the services once they are up.** There is no equivalent
  of `restart: unless-stopped`; after a crash or a reboot of the node, run
  `start` again. Only while starting does the launcher retry: if the Prefect
  server exits before it has stayed up for `START_SETTLE` seconds, `start`
  starts it again, up to `START_ATTEMPTS` times in total.

## Things to know on a login node

- **The Prefect API has no authentication.** Anyone who can reach the node on
  the API port can read and change everything in it, as with the Docker setup.
- **Start and stop on the same node.** Pid files record the host. If the
  services were started on `login1`, running `start` or `stop` on `login2`
  refuses to act, because two PostgreSQL servers on one data directory corrupt
  it.
- **Storage.** The images take several hundred MB and the database grows with
  use, so a small home quota may not be enough for `PREFECT_STACK_DIR`. Use
  project or software space, not scratch space that is purged: see "Keep it
  off purged storage". Apptainer's own download cache defaults to
  `~/.apptainer`; set `APPTAINER_CACHEDIR` (or `SINGULARITY_CACHEDIR`) to move
  it.
- **Resource limits.** Six server workers and their database connections are a
  noticeable load for a shared node. If the node limits processes or memory per
  user, lower `UVICORN_WORKERS`.
- **Proxies.** If `http_proxy` is set in your jobs, add the login node to
  `no_proxy`, or Prefect clients will send API requests to the proxy.

## Troubleshooting

- **A service fails to start.** `start` prints the end of its log; the full
  logs are in `logs/`.
- **"prefect server exited during startup ...; trying again", usually on the
  first start with a new database.** Every server worker writes Prefect's
  built-in block types into the database when it starts, and on an empty
  database the workers can collide. One of them then fails with "current
  transaction is aborted" in `logs/prefect.log`, and uvicorn stops the whole
  server. The launcher starts it again; the attempt after one worker got
  through succeeds, because Prefect remembers the step in
  `prefect/memo_store.toml`. If all attempts fail this way, start once with
  `UVICORN_WORKERS=1`, then set it back and `restart`.
- **"port ... is already in use".** Another process on the node holds the port.
  Pick a different one.
- **The dashboard loads but shows no data or cannot connect.** Your browser
  cannot reach `PREFECT_SERVER_UI_API_URL`. See "Opening the dashboard".
- **"the database ... was created by PostgreSQL N, but POSTGRES_IMAGE ... is
  PostgreSQL M".** The image changed major version under an existing database.
  See "Changing the PostgreSQL version".
- **"... has files in it but no PG_VERSION", or "a database exists ... but
  .../postgres.password is missing".** Files were deleted from `database/`,
  typically by a purge of unused files, or the first start was interrupted.
  See "If files have gone missing".
- **"inside the ... container the time zone named UTC is at offset ..., not
  +0000".** The container runtime mounted the node's time zone over the
  image's UTC zone, and is too old to be told not to. Use SingularityCE 3.10
  or Apptainer 1.1, or later. Clusters often provide several versions as
  modules; the `module load` line for the one to use goes in
  `prefect-postgres.conf`. See "Time zone".
- **Flow runs show up hours late in the dashboard, or have negative
  durations.** The server was started before the launcher kept the node's
  time zone out of the containers. See "Time zone".
- **A setting does not seem to take effect.** Run `./prefect-postgres.sh config`
  to see the values in use and the config file that was read. A value in the
  file wins over the environment.
- **Pulling fails with a rate-limit error.** Docker Hub limits anonymous pulls
  per IP address, and a login node shares its address with every user. Log in
  with `apptainer remote login --username <user> docker://docker.io` and retry.
- **PostgreSQL cannot create its socket.** Some filesystems do not support unix
  sockets. Set `POSTGRES_SOCKET_DIR` to a directory on node-local storage that
  only you can write to.
- **The server fails with "FileSystem does not appear to support flock".** The
  server locks a file while unpacking its dashboard files, and some parallel
  filesystems are mounted without that. Set
  `PREFECT_SERVER_UI_STATIC_DIRECTORY` to a directory on node-local storage that
  only you can write to.
- **Prefect client and server versions.** The client in your flow environment
  should not be newer than the server. Pin `PREFECT_IMAGE` to a matching tag if
  `3-latest` does not suit.
