# Architecture: AWS Transfer Family SFTP + EFS

> Companion to [README.md](README.md) — README is the quickstart, this document is the deep dive: auth flow, IAM trust boundaries, network paths, failure modes. The custom IdP deploy runbook lives in [CUSTOM-IDP.md](CUSTOM-IDP.md).

---

## 1. Component overview

The system is two independently deployed stacks: the **toolkit custom-idp** SAM stack (IdP Lambda + DynamoDB), and the **SFTP infrastructure** Terraform stack (Transfer server, EFS, bastion). Terraform consumes the SAM stack's outputs by name.

```
                                  ┌─ Toolkit custom-idp (SAM stack) ─────────────────────┐
                                  │                                                      │
                                  │   ┌──────────────────────┐    GetItem / Query        │
                          invoke  │   │  IdP Lambda           │   ┌──────────────────────┐│
              ┌───────────────────┼──►│  <stack>-idp          │──►│ <stack>_users        ││
              │                   │   │  python3.11, argon2   │   │ <stack>_identity_    ││
              │                   │   │  not VPC-attached     │   │   providers          ││
              │                   │   └──────────────────────┘   └──────────────────────┘│
              │                   └──────────────────────────────────────────────────────┘
   ┌──────────┼──────────────────────────────────────────────────────────────┐
   │          │                       VPC                                     │
   │  ┌───────┴────────┐    ┌────────────────┐                                │
   │  │  Transfer      │    │  Bastion EC2   │                                │
   │  │  Family SFTP   │◄───┤  t2.micro      │  external client ── SSH :22 ──► │
   │  │  endpoint=VPC  │ SFTP  public IP     │                                │
   │  │  domain=EFS    │ :22 │  (test only)  │                                │
   │  │  id=AWS_LAMBDA │    └────────────────┘                                │
   │  └───────┬────────┘                                                      │
   │          │ NFS :2049                                                     │
   │  ┌───────▼─────────────────────┐   ┌─────────────────────┐               │
   │  │  EFS file system            │◄──┤  Setup Lambda       │               │
   │  │  encrypted, multi-AZ        │   │  setup.py           │               │
   │  │   ├── mount target / AZ     │NFS│  one-shot bootstrap │               │
   │  │   └── access point          │:2049 mounts AP at      │               │
   │  │       /home/<user>          │   │  /mnt/home          │               │
   │  │       uid:gid (1000:1000)   │   │  (CREATE_ONLY)      │               │
   │  └─────────────────────────────┘   └─────────────────────┘               │
   └──────────────────────────────────────────────────────────────────────────┘
```

## 2. Why this design

| Requirement | Choice | Rationale |
|---|---|---|
| Private network exposure | `endpoint_type = VPC` | DNS resolves to ENIs in the VPC; no public ingress to SFTP |
| Username/password auth | `identity_provider_type = AWS_LAMBDA` | Service-managed only supports SSH keys; a Lambda IdP returns the user definition per request |
| Reusable, modular IdP | toolkit-for-aws-transfer-family `custom-idp` | Maintained upstream; separates auth from authorization; swappable backends (LDAP, Okta, Cognito, Secrets Manager, Argon2) without rewriting glue code |
| Self-contained passwords | `argon2` module | Password hashes live in the DynamoDB user record — no external IdP, no Secrets Manager, no secret rotation surface |
| IdP Lambda networking | `UseVPC=false` | The Argon2 module only reads DynamoDB; no private connectivity is needed, which removes the VPC-endpoint prerequisite entirely |
| Per-user POSIX storage | `domain = EFS` + access point | Real POSIX semantics (uid/gid/permissions); the S3 domain has different semantics |
| HA storage | EFS mount target per subnet | Survives single-AZ failure; the SFTP endpoint is multi-AZ when ≥2 subnets are supplied |
| Connectivity testing | Public bastion in same VPC | The endpoint is private — an in-VPC host is needed to reach it; flagged optional in `bastion.tf` |

**Two-stack split.** The toolkit ships as an AWS SAM application (the IdP Lambda layer bundles `argon2-cffi`, a compiled C extension that must be built for Amazon Linux x86_64). It is deployed separately — see [CUSTOM-IDP.md](CUSTOM-IDP.md). Terraform does not manage the SAM stack; it locates the Lambda (`<stack>-idp`) and tables (`<stack>_users`, `<stack>_identity_providers`) by name via `var.idp_stack_name` and manages only the records inside those tables.

## 3. Authentication flow

```
client                Transfer Family          IdP Lambda                 DynamoDB
  │                          │                      │                         │
  │── SFTP connect ─────────►│                      │                         │
  │   user+password          │                      │                         │
  │                          │── invoke ───────────►│                         │
  │                          │   {username,password,│                         │
  │                          │    serverId,sourceIp}│                         │
  │                          │                      │── get <stack>_users ───►│
  │                          │                      │   key = lower(username) │
  │                          │                      │◄── user record ─────────│
  │                          │                      │   {config:{Role,        │
  │                          │                      │    HomeDirectory,       │
  │                          │                      │    PosixProfile,        │
  │                          │                      │    argon2_hash}}        │
  │                          │                      │── get <stack>_identity_►│
  │                          │                      │   providers (argon2)    │
  │                          │                      │                         │
  │                          │              argon2 module:                    │
  │                          │              PasswordHasher().verify(          │
  │                          │                argon2_hash, password)          │
  │                          │                      │                         │
  │                          │◄── { Role,           │                         │
  │                          │      HomeDirectory,  │                         │
  │                          │      PosixProfile }  │                         │
  │                          │   (exception → deny) │                         │
  │                          │                      │                         │
  │                          │── AssumeRole ─►      │                         │
  │                          │   sftp-user-role     │                         │
  │                          │── mount EFS ─►       │                         │
  │                          │   at HomeDirectory   │                         │
  │◄── session open ─────────│                      │                         │
```

**Implementation notes** (handler: `src/idp_handler/app.py`, module: `idp_modules/argon2.py` in the toolkit):
- The handler **lowercases** the incoming username before lookup — the user record's `user` key is stored lowercased by `idp.tf` (`lower(var.sftp_user_name)`).
- Session settings (`Role`, `HomeDirectory`, `HomeDirectoryType`, `PosixProfile`) come from the `config` map of the user record. The `argon2` module only adds password verification on top.
- `argon2-cffi`'s `PasswordHasher().verify()` raises on a bad password; the handler turns any exception into an auth denial.
- The username delimiter is `@@`. A user can log in as plain `sftpuser` (the handler queries by username) or explicitly as `sftpuser@@local_password`.
- Adding a user means adding a DynamoDB record — no Lambda redeploy. See §9.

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

The setup Lambda **is** VPC-attached — unlike the IdP Lambda, it needs NFS reachability to the EFS mount targets.

## 5. IAM trust boundaries

| Role | Stack | Trusted by | Permissions |
|---|---|---|---|
| `sftp-sync-sftp-user-role` | Terraform | `transfer.amazonaws.com` | `elasticfilesystem:Client{Mount,Write,RootAccess}` + `DescribeMountTargets` on the EFS FS |
| `sftp-sync-lambda-setup-role` | Terraform | `lambda.amazonaws.com` | `AWSLambdaBasicExecutionRole` + `AWSLambdaVPCAccessExecutionRole` + EFS client write |
| `<stack>-idp` execution role | SAM | `lambda.amazonaws.com` | `dynamodb:GetItem`/`Query` on the two tables, `transfer:DescribeServer`, basic logging |

Critical scoping decisions:
- The IdP Lambda's role is **created and scoped by the SAM template**, not Terraform. It is granted DynamoDB read on exactly the two solution tables. `SecretsManagerPermissions` is left `false`, so it has **no** Secrets Manager access — the Argon2 module never needs it.
- Transfer's `lambda:InvokeFunction` permission on the IdP Lambda is created by the SAM template (`IdpHandlerFunctionPermission`). It is scoped by **`SourceAccount`**, i.e. any Transfer server *in this account* may invoke the IdP Lambda. This is a deliberate toolkit design (one IdP serving many servers) and is broader than a single-server `source_arn` scope.
- The bastion has **no IAM role or instance profile**. It is purely an SFTP client host — with Argon2 there is no secret to fetch, so it needs no AWS permissions.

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

The IdP Lambda is **not** on this diagram: it is not VPC-attached. Transfer Family invokes it through the Lambda service API, and it reaches DynamoDB and STS over public AWS service endpoints — no ENI, no security group.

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
| Deploy ordering | The SAM stack must exist before `terraform apply` — `data.aws_lambda_function.toolkit_idp` and the `aws_dynamodb_table_item` resources resolve against SAM-created resources |
| IdP / user records | Managed by Terraform as `aws_dynamodb_table_item` in `idp.tf`. Terraform owns these items; nothing else writes them |
| Password changes | Re-run `scripts/gen-argon2-hash.sh`, update `secrets.auto.tfvars`, `terraform apply` — the user record's `argon2_hash` is rewritten in place |
| Bastion key | Generated by `tls_private_key.bastion` and written to `./bastion-key.pem` (mode 0600) on the apply host. Regenerated on every key resource recreation |
| Lambda zip | Only `lambda/setup.py` is built in-tree by `archive_file`. The IdP Lambda's code/layer is built and shipped by the SAM stack |
| `bootstrap_home` invocation | `lifecycle_scope = CREATE_ONLY` — runs once, not on every apply, unless the access point is recreated |
| EFS mount targets | One per subnet in `local.subnet_ids` (`for_each` on the set) |
| DynamoDB tables | Created by SAM with `DeletionPolicy: RetainExceptOnCreate` — they survive a `sam delete` and must be removed manually if unwanted |

## 8. Failure modes and how they look

| Symptom | Likely cause | Where to look |
|---|---|---|
| `terraform apply` fails on `data.aws_lambda_function.toolkit_idp` | SAM stack not deployed yet, or `idp_stack_name` mismatch | Deploy the SAM stack first; confirm the stack name matches `idp_stack_name` |
| `Permission denied (password)` immediately | IdP Lambda denied the login | CloudWatch `/aws/lambda/<stack>-idp` — shows the parsed username, the matched record, and any argon2 verify error. Set the stack's `LogLevel=DEBUG` for detail |
| `no matching user records found` in IdP logs | Username case/typo, or the user record was never written | Check the `<stack>_users` table; the `user` key is lowercase |
| Connect succeeds, `ls` hangs or fails | EFS mount target / SG misconfig | Check 2049/tcp from `sftp-endpoint-sg` to `efs-sg`; verify a mount target exists in the AZ Transfer landed in |
| `bootstrap_home` invocation fails on apply | Setup Lambda lacked VPC connectivity at first try | The `depends_on` on mount targets and the SG rule should prevent this; rerun `terraform apply` |
| `Could not resolve hostname` for the SFTP endpoint | Resolving from outside the VPC | The endpoint is VPC-private. Resolve and connect from inside the VPC (the bastion) or via VPN/peering with a route to the endpoint ENIs |

## 9. Extending

**Add another SFTP user:**
1. Generate an Argon2 hash for the new user (`scripts/gen-argon2-hash.sh`).
2. Add an `aws_dynamodb_table_item` in `idp.tf` with a new `user` value and `identity_provider_key = "local_password"`, mirroring `aws_dynamodb_table_item.sftp_user`.
3. For a separate home directory, add an EFS access point + setup invocation mirroring the pattern in `efs.tf`/`lambda.tf`.
4. `terraform apply`. No Lambda redeploy — the handler looks the username up dynamically.

**Change a password:** re-run `scripts/gen-argon2-hash.sh`, update `sftp_user_password_argon2_hash` in `secrets.auto.tfvars`, `terraform apply`.

**Switch the auth backend:** the toolkit ships LDAP, Okta, Entra ID, Cognito, public-key, and Secrets Manager modules. Change the `module` (and `config`) of the identity-provider record and the relevant user-record fields — the Transfer server and EFS backend are unaffected. See the toolkit README.

**Make the SFTP endpoint internet-facing:** change `endpoint_type` from `VPC` to `PUBLIC`. The VPC ENI scoping is lost; Transfer manages a public endpoint. The Lambda IdP and EFS backend keep working unchanged.

**Remove the bastion:** delete `bastion.tf` and `terraform apply`. Nothing in the SFTP/EFS path depends on it.
