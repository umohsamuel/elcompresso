# How the server works: a tutorial

This is the guide to how **elcompresso**, **kakcil** and **distributed-sockets** are deployed
to the EC2 server, what changed from the old setup, and how to do everyday things.

---

## 1. The big picture

```
 you: git push
        │
        ▼
 GitHub Actions (per repo)                       EC2 server (56.228.137.166)
 ┌─────────────────────────┐     SSH as        ┌──────────────────────────────────────────┐
 │ 1. run tests            │   "deploy" user   │ appctl                                   │
 │ 2. docker build         │ ───────────────►  │  1. docker load the image                │
 │ 3. send image + infra/  │  (locked to one   │  2. copy infra/ to /opt/apps/<app>       │
 └─────────────────────────┘   command only)   │  3. pull secrets from Infisical ──────┐  │
                                               │  4. docker compose up (waits healthy) │  │
                                               │  5. install nginx site + TLS cert     │  │
                                               │  6. check https://domain/health       │  │
                                               │  7. failed? put back the last image   │  │
                                               │     and the last secrets              │  │
                                               └───────────────────────────────────────┼──┘
                                                                                       │
                                            Infisical (you edit secrets here) ◄────────┘
                                            read only during a deploy or redeploy
```

Three ideas carry the whole design:

1. **Each repo's `infra/` folder is the source of truth** for how that app runs: containers,
   nginx, domain, health check. Change a file there, push, and the server applies it. You
   never hand-edit things on the server.
2. **Secrets live only in Infisical.** GitHub knows nothing about your app's secrets. The
   server fetches them itself, and only when you deploy, so a secret change goes live at a
   moment you chose, with the same health check and rollback as a code change.
3. **The server does the deploying** (`appctl`). CI just builds an image and hands it over,
   so the GitHub workflows are about 50 lines and identical across repos.

### Why not Kubernetes?

K8s schedules containers across *many* machines, restarts them on other nodes when one dies,
autoscales, and so on. You have **one** 2 GB machine running three small apps. The k8s control
plane alone (even k3s) would take a big share of that RAM, and you'd be learning manifests,
ingress controllers and cert-manager to get what nginx + Docker Compose already give you.
The `infra/` folder is the same idea your devops colleague uses (infra-as-code living next to
the app). It's just compose files instead of k8s manifests.

You'd outgrow this when you need more than one server for the *same* app (high availability,
or more load than one box handles). At that point look at ECS, Fly.io, or k8s.

---

## 2. What changed from the old setup

| Before | Now |
| --- | --- |
| Every app secret was a GitHub secret; changing one meant updating GitHub **and** re-running the whole pipeline | Secrets are in Infisical. Change one there, then click **Run workflow → secrets only** (no rebuild, under a minute). Nothing in GitHub to edit. |
| Adding a new env var meant editing the workflow (kakcil wrote `.env` line by line from 25 secrets) | Add it in Infisical. Done. Every key in the project reaches the container. |
| Each workflow was 100–200 lines of SSH/scp/nginx/certbot logic, all different | Each workflow is the same ~50 lines: build, upload, `deploy`. The logic lives once, in `appctl`. |
| The admin SSH key (full root) sat in GitHub secrets | Each repo has its own deploy key that can only deploy **its own app**, nothing else (not even `ls`). |
| nginx config was installed once, then "managed by certbot" on the server and drifted from the repo | `infra/nginx.conf` is re-applied on every deploy (tested with `nginx -t` first) |
| A failed deploy left the app down | `appctl` waits for health checks and rolls back to the previous image automatically |
| `deploy/` folders | `infra/` folders |

---

## 3. Where things are

### Each project: an `infra/` folder in its root

```
elcompresso/infra/   kakcil/infra/   distributed-sockets/infra/
```

```
infra/
  deploy.env      domain, health check paths, Infisical project ID (not secret)
  compose.yaml    the containers (image tag is filled in by appctl)
  nginx.conf      the nginx site for the app's domain, TLS included
  .env.example    which secrets go in Infisical (documentation, never deployed)
  ...             anything else compose needs (limits.env, rabbitmq.conf, Dockerfile)
```

### The server itself: `elcompresso/infra/server/`

The setup shared by all three apps lives in one place, elcompresso's infra folder (it's not
part of elcompresso's deploy; the workflow leaves it out):

```
elcompresso/infra/
  server/
    bootstrap.sh            one-time setup of a fresh Ubuntu server (safe to re-run)
    appctl                  the deploy tool, installed as /usr/local/sbin/appctl
    nginx/00-default.conf   port 80: Let's Encrypt checks + redirect to https
    nginx/ssl.conf          shared TLS settings
    postgres/               shared Postgres for the apps (setup.sh, pg-newdb, pg-import, pg-backup)
  tutorial.md               this file
```

### On the server

```
/opt/apps/<app>/              copy of the repo's infra/ (replaced on every deploy)
/opt/apps/<app>/.env          secrets from Infisical (root-only, rewritten on each deploy)
/opt/apps/<app>/.state/       current / previous image tags (for rollback)
/etc/infisical/identity.env   the server's Infisical login (root-only)
/etc/nginx/sites-enabled/     00-default.conf + one <app>.conf per app
/etc/letsencrypt/live/<domain>/   TLS certificates (auto-renewed by certbot's timer)
/etc/appdb/<db>.url           each app database's connection string (root-only)
/etc/appdb/<db>.pgenv         the same as PGHOST, PGUSER, ... lines (root-only)
/var/backups/postgres/<db>/   nightly database dumps, 14 days kept
```

### Ports (all on 127.0.0.1, only nginx is public)

| App | Port(s) | Domain |
| --- | --- | --- |
| distributed-sockets | 9001, 9002 | sockets-api.umohsg.com |
| elcompresso | 9003 | elcompresso-api.umohsg.com |
| kakcil | 9004 | kakcil-api.umohsg.com |

Next free port: **9005**.

---

## 4. First-time setup checklist

Already done for you:

- [x] Server bootstrapped (`server/bootstrap.sh`): nginx, certbot, Infisical CLI, 2 GB swap,
      Docker log rotation, `appctl`, `deploy` user
- [x] One deploy key per repo, added to the server with `appctl add-ci-key`, private half
      stored as the `DEPLOY_SSH_KEY` GitHub secret (and the local copy deleted)
- [x] GitHub variables `DEPLOY_HOST` and `DEPLOY_KNOWN_HOSTS` set in all three repos
- [x] `infra/` folders and new workflows committed in all three repos

Your part:

### 4.1 AWS: open ports 80 and 443 ✅ done

EC2 console → your instance → **Security** tab → click the security group →
**Edit inbound rules** → add:

- HTTP, TCP 80, source `0.0.0.0/0`
- HTTPS, TCP 443, source `0.0.0.0/0`

### 4.2 AWS: give the server a fixed IP (Elastic IP) ✅ done: `56.228.137.166`

Without one, the public IP changes on every stop/start and DNS + GitHub break. GitHub's
`DEPLOY_HOST`/`DEPLOY_KNOWN_HOSTS` already point at `56.228.137.166`. If the IP ever
changes, see section 7.7.

### 4.3 Cloudflare: point the domains at the server

Cloudflare → umohsg.com → **DNS**. Edit the `A` records for `elcompresso-api`, `kakcil-api`
and `sockets-api` to **`56.228.137.166`**. Keep them
**Proxied** (orange cloud). Under **SSL/TLS**, the mode must be **Full (strict)** or **Full**,
never "Flexible" (that causes an endless redirect loop).

### 4.4 Infisical: put the secrets in

We use **one Infisical project with a folder per app**, in the **Production** environment
(slug `prod`):

```
your project
└── Production
    ├── /elcompresso           ALLOWED_ORIGINS, REDIS_PASSWORD, RABBITMQ_PASSWORD
    ├── /kakcil                CLIENT_ORIGIN, ENCRYPTION_KEY, JWT_SECRET, PG*, MAILER_*, ...
    └── /distributed-sockets   REDIS_PASSWORD, RABBITMQ_USER, RABBITMQ_PASSWORD
```

Each repo's `infra/.env.example` lists its keys, and `infra/deploy.env` says which folder it
reads (`INFISICAL_PATH`). Each app only ever sees its own folder. If your folder names differ,
change `INFISICAL_PATH` to match.

For **kakcil**, use the **same `ENCRYPTION_KEY` as before**: users' saved API keys are
encrypted with it. `SERVER_PORT` and `NODE_ENV` can be left out (compose sets them).

### 4.5 Create the server's login: a machine identity

You log in to Infisical with your email. The **server** needs its own login too, so it can
fetch secrets with nobody at the keyboard. Infisical calls that a **machine identity**: a
robot account with a Client ID and Client Secret (like a username and password for a program).
You give it read-only (**Viewer**) access to the project, so even if the server were
compromised, it couldn't change or delete your secrets.

1. Organization settings (top-left org name → **Organization Settings**) → **Access Control**
   → **Identities** (called *Machine Identities* in some versions) → **Create Identity**.
   Name: `ec2-server`. Organization role: **No Access** (it only needs the one project).
2. Open the new identity. It uses **Universal Auth** by default. Click **Add client secret**
   (leave the defaults) and copy the **Client Secret** (shown once) and the **Client ID**.
3. Open your project → **Access Control** → **Machine Identities** → **Add Identity** →
   `ec2-server`, role **Viewer**.
4. Copy the **Project ID**: project → **Settings** → Project ID.

### 4.6 Log the server in to Infisical

Open a terminal (not via Claude) and run:

```bash
ssh -i "C:\Users\umohsg\Documents\keys\new-folahshade-aws-kp.pem" ubuntu@56.228.137.166
sudo appctl infisical-login
```

It asks for the Infisical URL (`https://app.infisical.com`, or `https://eu.infisical.com` if
your account is on the EU region), the Client ID and the Client Secret (the secret is typed hidden) and
stores them in `/etc/infisical/identity.env`, readable only by root.

### 4.7 Fill in the project ID and push

Put the project ID in each repo's `infra/deploy.env` (the same ID in all three):

```
INFISICAL_PROJECT_ID=<the id>
```

Commit and push to the deploy branch: `prod` for elcompresso, `main` for kakcil, `chat` for
distributed-sockets. Watch the **Actions** tab. The first deploy of each app also gets its
TLS certificate.

### 4.8 Clean up old GitHub secrets

Once everything is green, delete the secrets the old workflows used. They're not read
anymore, and the old SSH keys belonged to a terminated server:

- **kakcil** (Settings → Secrets → Actions): everything except `DEPLOY_SSH_KEY`
  (`EC2_*`, `GCE_*`, `PG*`, `JWT_*`, `TEST_SECRET`, …). Copy anything you still need into
  Infisical first: GitHub never shows secret values again.
- **elcompresso** and **distributed-sockets**: the whole `production` environment
  (Settings → Environments → production → delete).

---

## 5. Everyday tasks

### Deploy code

Push to the deploy branch. That's it. To redeploy without a code change: repo →
**Actions** → the deploy workflow → **Run workflow**.

### Change a secret

1. Edit it in Infisical (Production environment, the app's folder). Nothing happens yet.
2. Apply it: repo → **Actions** → the deploy workflow → **Run workflow** → tick
   **Secrets only** → Run. That skips the tests and the build; the server re-pulls the
   secrets and restarts the app on the image it's already running. Or, on the server:

   ```bash
   sudo appctl redeploy kakcil
   ```

Either way it's a real deploy: health check, and if the app doesn't come up healthy, the
previous `.env` is put back and the app restarted with it. A normal code deploy also picks up
whatever is in Infisical at that moment, so don't leave half-finished secret edits lying around.

### Add a new env var

Add it to the app's folder in Infisical, then deploy (or **secrets only**, as above). Every key
in that folder is passed to the app containers. No compose or workflow change needed. (For elcompresso, a key in Infisical also overrides the same key in
`infra/limits.env`.)

### Change nginx, ports, memory limits, containers

Edit the file in the repo's `infra/`, push. `appctl` re-applies it. A broken `nginx.conf`
is caught by `nginx -t`, the deploy fails, and the old site stays live.

### See what's running / read logs

```bash
ssh -i "C:\Users\umohsg\Documents\keys\new-folahshade-aws-kp.pem" ubuntu@56.228.137.166
sudo appctl status                       # every app, its image tag, containers, RAM and disk
sudo appctl logs kakcil                  # follow logs (Ctrl+C to stop)
sudo appctl logs elcompresso worker      # one service of an app
docker stats                             # live CPU/RAM per container
```

### Roll back

`appctl` already rolls back automatically when a deploy fails its health check. To go back
manually after a "successful" deploy that's actually buggy:

```bash
sudo appctl rollback kakcil       # switches to the previous image
```

Or revert the commit and push. That's the better long-term fix.

### Restart an app

```bash
sudo appctl redeploy elcompresso   # re-pulls secrets; only containers whose config changed are recreated
cd /opt/apps/elcompresso && sudo docker compose -p elcompresso restart worker   # plain restart of one service
```

---

## 6. What `appctl deploy` actually does

Read `server/appctl`: it's one bash file, written to be read. In order:

1. **Checks** the app name and tag are sane and the image was uploaded.
2. **Unpacks** the `infra/` tarball into `/opt/apps/<app>/` (keeping `.env` and `.state/`).
3. **Pulls secrets**: logs in to Infisical as the machine identity, runs
   `infisical export --env prod --path /<app folder>`, writes `.env` (mode 600). If Infisical returns nothing (e.g.
   the identity lost access) it refuses to wipe the existing `.env`.
4. **Starts** `docker compose up -d --wait` with `IMAGE_TAG=<git sha>`. `--wait` blocks until
   containers with health checks report healthy.
5. **nginx**: for each domain in `DOMAINS` without a certificate, runs
   `certbot certonly --webroot` (port 80 answers the challenge via `00-default.conf`). Then
   installs `nginx.conf` as `/etc/nginx/sites-enabled/<app>.conf`, runs `nginx -t` (restoring
   the old file if it fails) and reloads.
6. **Health check**: requests `https://<domain><path>` for each `HEALTH_PATHS` entry,
   through nginx on the server itself, for up to 90 s.
7. **On success** records the tag (for rollback) and deletes images older than the previous
   one (the disk is small). **On failure** prints the container logs, puts back the previous
   `.env` (kept as `.env.prev` during the deploy) and starts the previous image again.

`appctl redeploy <app>` is steps 3–7 with the image that's already running: the
"secrets only" button.

### Why secrets sit in a `.env` file at all

"Injected at runtime" sounds like the secret never touches the server, but every option ends
with the secret inside the running process, as environment variables or a variable in your
code. The only question is how it gets there:

| Option | What sits on the server | Catch |
| --- | --- | --- |
| **appctl writes `.env`, Docker passes it to the container** (this setup) | `.env`, root-only | Docker also stores container env in `/var/lib/docker`, and `docker inspect` shows it, so root can read it anyway |
| `infisical run -- your-app` inside the container, or the Infisical SDK in your code | The machine identity's client secret, in every container | Worse, not better: one leaked container leaks a key that reads **all** secrets, not just that app's. And the app can't start if Infisical is down |
| AWS IAM role (what S3 uses) | Nothing: AWS hands the server short-lived credentials | Only works for AWS services, not for a Redis password |

Someone with root on the box can read a running process's environment (`/proc/<pid>/environ`)
no matter what, so a root-only `.env` doesn't add real exposure. What a secrets manager buys
you is a **single source of truth outside git and GitHub**, per-folder access control, an audit
log of who changed what, version history, and one place to rotate. That's what you have now.

The one real upgrade left: Infisical supports **AWS Auth** for machine identities, which would
let the server log in to Infisical with its IAM role instead of the client secret in
`/etc/infisical/identity.env`, so no long-lived secret on the server at all.

### How CI is locked down

Each repo's key is in `/home/deploy/.ssh/authorized_keys` like this:

```
command="sudo -n /usr/local/sbin/appctl ci kakcil",restrict ssh-ed25519 AAAA… github-actions-kakcil
```

Whatever command the workflow sends, SSH runs `appctl ci kakcil` instead and passes the
requested command along. `appctl ci` only accepts `load`, `deploy <tag>` and `redeploy`, and only
images named `kakcil:*`. `restrict` turns off port forwarding, terminals, etc. So a leaked
kakcil deploy key can redeploy kakcil, and nothing else.

One honest caveat: a deploy runs whatever `compose.yaml` the repo contains, and Docker can do
anything root can. So anyone who can **push to the deploy branch** effectively controls the
server. Protect those branches (Settings → Branches) if other people get write access.

---

## 7. Recipes

### 7.1 Add a fourth app

1. Pick a port (next free: 9005) and a domain; add the Cloudflare `A` record.
2. In the app repo, create `infra/` with `deploy.env`, `compose.yaml` (image
   `<app>:${IMAGE_TAG:-local}`, port `127.0.0.1:9005:<container port>`, `env_file: .env`)
   and `nginx.conf` (copy kakcil's and change the domain + port).
3. Copy kakcil's `.github/workflows/deploy-api.yml`; change `APP`, the branch, paths, and
   the `docker build` context.
4. Create a folder for it in the Infisical project, add the secrets, and set
   `INFISICAL_PROJECT_ID` + `INFISICAL_PATH=/<folder>` in `deploy.env`.
5. Give the repo a deploy key (from your machine, in Git Bash):
   ```bash
   ssh-keygen -t ed25519 -N "" -C github-actions-myapp -f myapp_key
   ssh -i <admin key> ubuntu@<server> "sudo appctl add-ci-key myapp $(cat myapp_key.pub)"
   gh secret set DEPLOY_SSH_KEY -R umohsamuel/myapp < myapp_key
   gh variable set DEPLOY_HOST -R umohsamuel/myapp --body "<server ip>"
   gh variable set DEPLOY_KNOWN_HOSTS -R umohsamuel/myapp --body "$(ssh-keyscan <server ip>)"
   rm myapp_key myapp_key.pub
   ```
6. Push.

### 7.2 Run an app locally the production way

```bash
cp infra/.env.example infra/.env     # fill in values
docker compose -f infra/compose.yaml up --build
```

### 7.3 Pull secrets to your laptop for local dev

Install the Infisical CLI (`npm i -g @infisical/cli` or `scoop install infisical`), then in the repo:

```bash
infisical login
infisical init                       # pick the project
infisical run --env=dev -- bun dev   # runs with the Development secrets injected
```

Keep dev values in the Development environment and prod values in Production.

### 7.4 Rotate a leaked secret

Change it in Infisical → **Run workflow → secrets only** (or `sudo appctl redeploy <app>`). For JWT/cookie secrets
everyone gets logged out, which is what you want after a leak.

### 7.5 Rotate the Infisical machine identity

Infisical → the identity → Universal Auth → create a new client secret → on the server
`sudo appctl infisical-login` → delete the old client secret in Infisical.

### 7.6 Update `appctl` or the server setup

Edit the files in `elcompresso/infra/server/`, then from the `elcompresso/infra` folder:

```bash
scp -r -i <admin key> server ubuntu@<server>:/tmp/
ssh -i <admin key> ubuntu@<server> 'sudo bash /tmp/server/bootstrap.sh'
```

`bootstrap.sh` is idempotent: re-running it only changes what's different.

### 7.7 The server IP changed / new server

New server: run `bootstrap.sh`, `appctl infisical-login`, re-add the three deploy keys (7.1
step 5), then re-run each workflow. Secrets come back from Infisical automatically. That's the
payoff of keeping nothing important on the box.

IP only: update Cloudflare DNS, then in each repo:

```bash
gh variable set DEPLOY_HOST -R umohsamuel/<repo> --body "<new ip>"
gh variable set DEPLOY_KNOWN_HOSTS -R umohsamuel/<repo> --body "$(ssh-keyscan <new ip>)"
```

---

### 7.8 Move an app's database onto the server's Postgres

Postgres 18 runs on the host (installed by `server/postgres/setup.sh`). It listens on
localhost and the Docker bridge only, never on the public interface, and each app's role
can only open its own database. There are no compute hours to run out of, unlike Neon.

1. Create the database (once): `ssh -i <admin key> ubuntu@<server> 'sudo pg-newdb <db>'`
2. In the app's `infra/compose.yaml` (or wherever its service is defined), let the
   container reach the host:
   ```yaml
       extra_hosts:
         - "host.docker.internal:host-gateway"
   ```
   and deploy that.
3. When you are ready to switch, copy the current data in (this replaces the local copy, so
   do it right before step 4): `sudo pg-import <app> <db>`. It reads the app's current
   `DATABASE_URL` from `/opt/apps/<app>/.env` without printing it, and lists the row counts.
4. Put the new connection string in Infisical as the app's `DATABASE_URL`
   (`sudo cat /etc/appdb/<db>.url` on the server), then redeploy with secrets only.

   Apps that use separate `PGHOST`, `PGUSER`, ... variables instead of a URL (kakcil):
   copy the values from `sudo cat /etc/appdb/<db>.pgenv` instead (it sets
   `PGSSLMODE=disable`; the app must then connect without TLS), and in step 3 pass `PG`
   as the variable: `sudo pg-import <app> <db> PG`.
5. Keep the old database for a week or two before deleting it.

Backups: `pg-backup.timer` dumps every app database nightly to `/var/backups/postgres`.
Restore one with
`sudo -u postgres pg_restore --clean --if-exists --no-owner --role=<db> -d <db> <file>`.
For a copy off the server, keep the app's old Neon database: put its connection string in
Infisical as `NEON_DB_URL` next to `DATABASE_URL`, deploy, then
`echo "<app> NEON_DB_URL" | sudo tee /etc/appdb/<db>.offsite`. Each night's dump is then
also restored into Neon, replacing what is there (Neon wakes for a minute or two a night).
If the server is lost, point `DATABASE_URL` back at Neon and redeploy.

## 8. Troubleshooting

| Symptom | Look at |
| --- | --- |
| Workflow fails at **Upload image** with `Permission denied (publickey)` | `DEPLOY_SSH_KEY` secret / the key in `/home/deploy/.ssh/authorized_keys` (`appctl add-ci-key` again) |
| `Host key verification failed` | `DEPLOY_KNOWN_HOSTS` is stale (new server/IP), see 7.7 |
| `Infisical is not set up on this server` | `sudo appctl infisical-login` |
| `could not read secrets from Infisical` | identity not added to the project as Viewer, wrong `INFISICAL_PROJECT_ID`, wrong folder name, or wrong region URL |
| `Infisical returned no secrets for env 'prod' folder '/x'` | the secrets are in Development instead of Production, or the folder is named differently from `INFISICAL_PATH` |
| `certbot failed` | DNS doesn't point at the server yet, port 80 closed in the security group, or Cloudflare "Always Use HTTPS" blocking the http challenge (turn it off, or set SSL mode to Full) |
| Deploy fails at the health check | the printed container logs; `sudo appctl logs <app>` |
| Browser gets 521/522 from Cloudflare | app down (`sudo appctl status`), or port 443 closed in the AWS security group or the server's firewall (`sudo ufw status` must show `Nginx Full`) |
| Browser gets 525/526 | TLS between Cloudflare and nginx: certificate missing/expired (`sudo certbot certificates`) |
| Disk full | `df -h /`, `docker system df`, `sudo docker system prune` (removes stopped containers and unused images) |
| Out of memory / app killed | `docker stats`, `dmesg -T | grep -i kill`; lower `mem_limit` elsewhere or resize the instance |

### Things to know about this box

- **2 vCPU, 2 GB RAM + 2 GB swap, 11 GB disk (~5 GB free).** Nothing big is stored on it:
  elcompresso keeps uploads and results in S3, and the disk only holds the file being
  encoded right now.
- **Uploads are capped at 100 MB** (`MAX_VIDEO_MB`/`MAX_AUDIO_MB` in elcompresso's
  `infra/limits.env`). That matches Cloudflare's free plan, which rejects request bodies over
  100 MB. The UI reads the limits from the API, so changing them there is enough.
- **elcompresso's S3 bucket** must be in the **same AWS account** as the server's IAM role
  (`FolioRootUser`), and the role needs the policy in `infra/s3/instance-policy.json`.
  The bucket name and region are in `infra/limits.env`.
