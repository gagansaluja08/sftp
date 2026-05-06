# Architecture: AWS Transfer Family SFTP + EFS

> Companion to [README.md](README.md) — README is the quickstart, this document is the deep dive: auth flow, IAM trust boundaries, network paths, failure modes.

---

## 1. Component overview

```
                    ┌────────────────────────────────────────────────────────────┐
                    │                            VPC                             │
                    │                                                            │
   external          │   ┌────────────────┐         ┌─────────────────────────┐  │
   client           │   │  Bastion EC2   │         │  Transfer Family SFTP   │  │
   (or in-VPC)      │   │  t2.micro      │  SFTP   │  endpoint = VPC         │  │
        │           │   │  public IP     │ ──────► │  domain   = EFS         │  │
        │  SSH :22  │   │  AL2023        │  :22    │  identity = AWS_LAMBDA  │  │
        ├──────────►│   │  (test only)   │         └────────┬────────────────┘  │
        │           │   └────────────────┘                  │                   │
        │           │                                       │ invoke            │
        │  SFTP :22 │                              ┌────────▼─────────────┐    │
        ├───────────┼─────────────────────────────►│  Auth Lambda          │   │
                    │                              │  auth.py              │   │
                    │                              │  python3.12, 10s      │   │
                    │                              │  ┌─────────────────┐  │   │
                    │                              │  │ GetSecretValue  │──┼───┼──► Secrets Manager
                    │                              │  └─────────────────┘  │   │     sftp-sync/sftp/<user>
                    │                              └───────────────────────┘   │
                    │                                                          │
                    │   ┌─────────────────────┐    NFS :2049                   │
                    │   │  Setup Lambda       │   ┌──────────────────────────┐ │
                    │   │  setup.py           │──►│  EFS file system          │ │
                    │   │  one-shot bootstrap │   │  encrypted, multi-AZ      │ │
                    │   │  mounts AP at       │   │   ├── mount target / AZ   │ │
                    │   │  /mnt/home          │   │   └── access point        │ │
                    │   │  (CREATE_ONLY)      │   │       /home/<user>        │ │
                    │   └─────────────────────┘   │       uid:gid (1000:1000) │ │
                    │                             └──────────────────────────┘ │
                    │                                       ▲                  │
                    │                                       │ NFS :2049        │
                    │                              (Transfer mounts EFS        │
                    │                               for the user session)      │
                    └──────────────────────────────────────────────────────────┘
```

## 2. Why this design

| Requirement | Choice | Rationale |
|---|---|---|
| Private network exposure | `endpoint_type = VPC` | DNS resolves to ENIs in the VPC; no public ingress to SFTP |
| Username/password auth | `identity_provider_type = AWS_LAMBDA` | Service-managed only supports SSH keys; Lambda IdP returns user definition per request |
| Per-user POSIX storage | `domain = EFS` + access point | Real POSIX semantics (uid/gid/permissions); S3 domain has different semantics |
| HA storage | EFS mount target per subnet | Survives single-AZ failure; SFTP endpoint is multi-AZ when ≥2 subnets supplied |
| Secret rotation surface | Secrets Manager | Centralized, IAM-scoped, supports rotation; auth Lambda reads at request time |
| Connectivity testing | Public bastion in same VPC | Endpoint is private — need an in-VPC host to reach it; flagged optional in `bastion.tf` |

## 3. Authentication flow

```
client                  Transfer Family            Auth Lambda           Secrets Manager
  │                            │                        │                     │
  │── SFTP connect ───────────►│                        │                     │
  │   user+password            │                        │                     │
  │                            │── invoke ─────────────►│                     │
  │                            │   {username, password, │                     │
  │                            │    serverId, sourceIp} │                     │
  │                            │                        │── GetSecretValue ──►│
  │                            │                        │   sftp-sync/sftp/U  │
  │                            │                        │◄── { Password,      │
  │                            │                        │      Role,          │
  │                            │                        │      HomeDirectory, │
  │                            │                        │      PosixProfile } │
  │                            │                        │                     │
  │                            │                        │ hmac.compare_digest │
  │                            │                        │ (constant-time)     │
  │                            │                        │                     │
  │                            │◄── { Role,             │                     │
  │                            │      HomeDirectory,    │                     │
  │                            │      PosixProfile }    │                     │
  │                            │   (or {} on failure)   │                     │
  │                            │                        │                     │
  │                            │── AssumeRole ─►        │                     │
  │                            │   sftp-user-role       │                     │
  │                            │                        │                     │
  │                            │── mount EFS ─►         │                     │
  │                            │   at HomeDirectory     │                     │
  │◄── session open ───────────│                        │                     │
```

**Implementation notes** (see `lambda/auth.py`):
- Empty username **or** empty password → `{}` (denial). No timing oracle on which field was empty.
- Password comparison uses `hmac.compare_digest` (constant-time).
- Any Secrets Manager error or malformed JSON → `{}` with log line. The client sees a generic auth failure.
- Secret naming: `${SECRET_PREFIX}/${username}` where `SECRET_PREFIX=sftp-sync/sftp` (env var). Adding a user means creating `sftp-sync/sftp/<newuser>` with the same JSON shape — no Lambda redeploy.

## 4. EFS bootstrap (setup Lambda)

Without bootstrap, the user's home directory `/home/<user>` doesn't exist on EFS — the SFTP session would fail to `cd` into it.

```
terraform apply
   │
   ├─► aws_efs_access_point.user_home   (root_directory.creation_info)
   │
   └─► aws_lambda_invocation.bootstrap_home  (lifecycle_scope = CREATE_ONLY)
          │
          └─► setup Lambda starts
                │
                └─► VPC ENI attached, NFS mount of access point at /mnt/home
                       │
                       └─► EFS sees first mount of access point → creates
                           /home/<user> with owner_uid=1000, owner_gid=1000,
                           mode=0755 from creation_info
                       │
                       └─► handler logs and returns {ok: true}
```

The `triggers = { access_point = ... }` clause re-runs setup if the access point ID changes (e.g., the user is renamed, recreating the AP). On normal applies it's a no-op.

## 5. IAM trust boundaries

| Role | Trusted by | Permissions |
|---|---|---|
| `sftp-sync-sftp-user-role` | `transfer.amazonaws.com` | `elasticfilesystem:Client{Mount,Write,RootAccess}` + `DescribeMountTargets` on the EFS FS |
| `sftp-sync-lambda-auth-role` | `lambda.amazonaws.com` | `AWSLambdaBasicExecutionRole` + `secretsmanager:GetSecretValue` on `${secret_arn}*` |
| `sftp-sync-lambda-setup-role` | `lambda.amazonaws.com` | `AWSLambdaBasicExecutionRole` + `AWSLambdaVPCAccessExecutionRole` + EFS client write |
| `sftp-sync-bastion-role` | `ec2.amazonaws.com` | `secretsmanager:GetSecretValue` on the user secret (so you can fetch the password from the bastion to test) |

Critical scoping decisions:
- Auth Lambda uses **resource-level** ARN with wildcard suffix (`${arn}*`) because Secrets Manager appends a 6-char random suffix to the ARN.
- Transfer's `lambda:InvokeFunction` permission is **scoped to the specific Transfer server ARN** (`source_arn` in `aws_lambda_permission.transfer_invoke`) — another Transfer server in the account cannot invoke this auth Lambda.
- Bastion role does **not** include EFS or Transfer Family permissions. It is purely an SFTP client host.

## 6. Network paths and security groups

```
                 22/tcp                    22/tcp                  22/tcp
   client ────────────────► bastion ────────────────► SFTP endpoint ENI
                            (public IP)               (private)
                                                          │
                                                          │ 2049/tcp (NFS)
                                                          ▼
                                                       EFS mount target ENIs
                                                          ▲
                                                          │ 2049/tcp (NFS)
                                                          │
                                                  setup Lambda ENI
```

| SG | Ingress | Source |
|---|---|---|
| `bastion-sg` | 22/tcp | `var.bastion_ssh_cidr` (default `0.0.0.0/0` — **tighten to your IP**) |
| `sftp-endpoint-sg` | 22/tcp | `var.allowed_client_cidrs` (default = VPC CIDR) |
| `efs-sg` | 2049/tcp | `sftp-endpoint-sg` and `lambda-efs-sg` (SG-to-SG, not CIDR) |
| `lambda-efs-sg` | none | egress only |

All SGs allow all egress. The constraint is on ingress.

## 7. State and lifecycle

| Concern | Behavior |
|---|---|
| Secret recreation | Secrets Manager deletes have a recovery window (default 30 days). Re-applying after a destroy can collide — force-delete with `aws secretsmanager delete-secret --force-delete-without-recovery` if needed |
| Bastion key | Generated by `tls_private_key.bastion` and written to `./bastion-key.pem` (mode 0600) on the apply host. Regenerated on every key resource recreation |
| Lambda zip | Built in-tree by `archive_file` from `lambda/auth.py` and `lambda/setup.py`. Source hash drives function updates |
| `bootstrap_home` invocation | `lifecycle_scope = CREATE_ONLY` — runs once, not on every apply, unless the access point is recreated |
| EFS mount targets | One per subnet in `local.subnet_ids` (`for_each` on the set) |

## 8. Failure modes and how they look

| Symptom | Likely cause | Where to look |
|---|---|---|
| `Permission denied (password)` immediately | Auth Lambda returned `{}` | CloudWatch `/aws/lambda/sftp-sync-sftp-auth` — log line shows `auth attempt user=...` and any secret lookup error |
| Connect succeeds, `ls` hangs or fails | EFS mount target / SG misconfig | Check 2049/tcp from `sftp-endpoint-sg` to `efs-sg`; verify mount target exists in the AZ Transfer landed in |
| `bootstrap_home` invocation fails on apply | Setup Lambda lacked VPC connectivity at first try | The `depends_on` on mount targets and the SG rule should prevent this; rerun `terraform apply` |
| `Cannot create secret … scheduled for deletion` | Prior destroy left secret in 30-day recovery window | `aws secretsmanager delete-secret --force-delete-without-recovery --secret-id sftp-sync/sftp/<user>` |
| `Could not resolve hostname` for SFTP endpoint | Resolving from outside the VPC | Endpoint is VPC-private. Resolve and connect from a host inside the VPC (the bastion) or via VPN/peering with route to the endpoint ENIs |

## 9. Extending

**Add another SFTP user:**
1. Create `sftp-sync/sftp/<newuser>` in Secrets Manager with the same JSON shape (`Password`, `Role`, `HomeDirectory`, `PosixProfile`).
2. Create an EFS access point and a directory under `/home/<newuser>` (mirror the Terraform pattern in `efs.tf`).
3. No Lambda redeploy — `auth.py` looks the username up dynamically.

**Make the SFTP endpoint internet-facing:**
- Change `endpoint_type` from `VPC` to `PUBLIC`. You lose the VPC ENI scoping; Transfer manages a public endpoint. The Lambda IdP and EFS backend keep working unchanged.

**Rotate the user password:**
- Update the `Password` field of the secret. The next session uses the new password (auth Lambda reads on each connect).

**Remove the bastion:**
- Delete `bastion.tf` and `terraform apply`. Nothing in the SFTP/EFS path depends on it.
