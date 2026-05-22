# Architecture: AWS Transfer Family SFTP + S3

> Companion to [README.md](README.md) — README is the quickstart, this document is the deep dive: auth flow, IAM trust boundaries, network paths, failure modes. The custom IdP deploy runbook lives in [CUSTOM-IDP.md](CUSTOM-IDP.md).

---

## 1. Component overview

The system is two independently deployed stacks: the **toolkit custom-idp** SAM stack (IdP Lambda + DynamoDB), and the **SFTP infrastructure** Terraform stack (Transfer server, S3 bucket, bastion). Terraform consumes the SAM stack's outputs by name.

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
   ┌──────────┼──────────────────────────────────────────────────────────┐
   │          │                       VPC                                 │
   │  ┌───────┴────────┐    ┌────────────────┐                            │
   │  │  Transfer      │    │  Bastion EC2   │                            │
   │  │  Family SFTP   │◄───┤  t2.micro      │  external client ─ SSH:22 ─►│
   │  │  endpoint=VPC  │SFTP│  public IP     │                            │
   │  │  domain=S3     │:22 │  (test only)   │                            │
   │  │  id=AWS_LAMBDA │    └────────────────┘                            │
   │  └───────┬────────┘                                                  │
   └──────────┼───────────────────────────────────────────────────────────┘
              │ assumes sftp-user-role, reads/writes over the AWS backbone
              ▼
   ┌──────────────────────────────────────┐
   │  S3 bucket  <project>-sftp-<rand>     │
   │  encrypted (SSE-S3), versioned        │
   │  public access blocked                │
   │   └── <username>/   (the user's home) │
   └──────────────────────────────────────┘
```

S3 is **not** inside the VPC. Transfer Family accesses it in the service plane using the assumed user role — there is no S3 gateway endpoint, NAT, or ENI on the storage path.

## 2. Why this design

| Requirement | Choice | Rationale |
|---|---|---|
| Private network exposure | `endpoint_type = VPC` | DNS resolves to ENIs in the VPC; no public ingress to SFTP |
| Username/password auth | `identity_provider_type = AWS_LAMBDA` | Service-managed only supports SSH keys; a Lambda IdP returns the user definition per request |
| Reusable, modular IdP | toolkit-for-aws-transfer-family `custom-idp` | Maintained upstream; separates auth from authorization; swappable backends (LDAP, Okta, Cognito, Secrets Manager, Argon2) without rewriting glue code |
| Self-contained passwords | `argon2` module | Password hashes live in the DynamoDB user record — no external IdP, no Secrets Manager |
| IdP Lambda networking | `UseVPC=false` | The Argon2 module only reads DynamoDB; no private connectivity is needed, which removes the VPC-endpoint prerequisite entirely |
| Object storage backend | `domain = S3` | Durable, cheap, versioned; integrates with the rest of the AWS data ecosystem. No mount targets or POSIX bootstrap to manage |
| Clean uploads from any client | `SetStatOption = ENABLE_NO_OP` | S3 cannot honor `SETSTAT`/`FSETSTAT`; without this, clients surface upload errors (see §4) |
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
  │                          │                      │    argon2_hash}}        │
  │                          │                      │── get <stack>_identity_►│
  │                          │                      │   providers (argon2)    │
  │                          │                      │                         │
  │                          │              argon2 module:                    │
  │                          │              PasswordHasher().verify(          │
  │                          │                argon2_hash, password)          │
  │                          │                      │                         │
  │                          │◄── { Role,           │                         │
  │                          │      HomeDirectory } │                         │
  │                          │   (exception → deny) │                         │
  │                          │                      │                         │
  │                          │── AssumeRole ─►      │                         │
  │                          │   sftp-user-role     │                         │
  │                          │── S3 access for ─►   │                         │
  │                          │   the session        │                         │
  │◄── session open ─────────│                      │                         │
```

**Implementation notes** (handler: `src/idp_handler/app.py`, module: `idp_modules/argon2.py` in the toolkit):
- The handler **lowercases** the incoming username before lookup — the user record's `user` key is stored lowercased by `idp.tf` (`lower(var.sftp_user_name)`).
- Session settings (`Role`, `HomeDirectory`, `HomeDirectoryType`) come from the `config` map of the user record. The `argon2` module only adds password verification on top. `PosixProfile` is **not** set — it is an EFS concept and is ignored with the S3 domain.
- `argon2-cffi`'s `PasswordHasher().verify()` raises on a bad password; the handler turns any exception into an auth denial.
- The username delimiter is `@@`. A user can log in as plain `sftpuser` (the handler queries by username) or explicitly as `sftpuser@@local_password`.
- Adding a user means adding a DynamoDB record — no Lambda redeploy. See §9.

## 4. S3 and the SETSTAT no-op

S3 is object storage, not a POSIX filesystem. The SFTP protocol lets clients
issue `SETSTAT` and `FSETSTAT` to set attributes — modification time, mode
bits — typically right after an upload. S3 has no concept of these per-object
mutable attributes, so Transfer Family would return an error and most clients
(WinSCP especially) surface it as a failed transfer, even though the bytes
landed correctly.

`aws_transfer_server.sftp.protocol_details.set_stat_option = "ENABLE_NO_OP"`
tells Transfer to **accept** `SETSTAT`/`FSETSTAT` and silently do nothing,
rather than erroring. Uploads then complete cleanly from every client.

```
client ── PUT file ──────────────► Transfer ──► S3 object written
client ── FSETSTAT (mtime,mode) ─► Transfer ──► no-op, returns OK
                                                (without ENABLE_NO_OP: error)
```

There is no EFS-style home-directory bootstrap step: an S3 prefix does not need
to exist before use. The user lands at `/<bucket>/<username>` and the
`<username>/` prefix materializes as soon as the first object is written.

## 5. IAM trust boundaries

| Role | Stack | Trusted by | Permissions |
|---|---|---|---|
| `sftp-sync-sftp-user-role` | Terraform | `transfer.amazonaws.com` | `s3:ListBucket`/`GetBucketLocation` on the bucket; `Get/Put/DeleteObject`, `GetObjectVersion`, `GetObjectAttributes` on `bucket/*` |
| `<stack>-idp` execution role | SAM | `lambda.amazonaws.com` | `dynamodb:GetItem`/`Query` on the two tables, `transfer:DescribeServer`, basic logging |

Critical scoping decisions:
- The SFTP user role is scoped to **this one dedicated bucket**. It is a single-user, single-purpose bucket, so it grants whole-bucket object access for reliability (prefix-conditioned `ListBucket` is error-prone). For multi-user isolation, add `s3:prefix` conditions on `ListBucket` and narrow the object `Resource` to `bucket/<user>/*`, or attach a scoped session `Policy` in the user record.
- The IdP Lambda's role is **created and scoped by the SAM template**, not Terraform. It is granted DynamoDB read on exactly the two solution tables. `SecretsManagerPermissions` is left `false`, so it has **no** Secrets Manager access — the Argon2 module never needs it.
- Transfer's `lambda:InvokeFunction` permission on the IdP Lambda is created by the SAM template (`IdpHandlerFunctionPermission`), scoped by **`SourceAccount`** — any Transfer server *in this account* may invoke the IdP Lambda. This is a deliberate toolkit design (one IdP serving many servers) and is broader than a single-server `source_arn` scope.
- The bastion has **no IAM role or instance profile**. It is purely an SFTP client host and needs no AWS permissions.

## 6. Network paths and security groups

```
                 22/tcp                    22/tcp                  22/tcp
   client ────────────────► bastion ────────────────► SFTP endpoint ENI
                            (public IP)               (private)
```

Neither the IdP Lambda nor the S3 backend is on a VPC network path:
- The IdP Lambda is not VPC-attached — Transfer invokes it through the Lambda service API; it reaches DynamoDB and STS over public AWS service endpoints.
- S3 is reached by the Transfer Family service itself using the assumed role, over the AWS backbone — not from a VPC ENI.

The VPC carries only the SFTP control/data connection to the endpoint ENIs.

| SG | Ingress | Source |
|---|---|---|
| `bastion-sg` | 22/tcp | `var.bastion_ssh_cidr` (default `0.0.0.0/0` — **tighten to your IP**) |
| `sftp-endpoint-sg` | 22/tcp | `var.allowed_client_cidrs` (default = VPC CIDR) |

Both SGs allow all egress. The constraint is on ingress.

## 7. State and lifecycle

| Concern | Behavior |
|---|---|
| Deploy ordering | The SAM stack must exist before `terraform apply` — `data.aws_lambda_function.toolkit_idp` and the `aws_dynamodb_table_item` resources resolve against SAM-created resources |
| IdP / user records | Managed by Terraform as `aws_dynamodb_table_item` in `idp.tf`. Terraform owns these items; nothing else writes them |
| Password changes | Re-run `scripts/gen-argon2-hash.sh`, update `secrets.auto.tfvars`, `terraform apply` — the user record's `argon2_hash` is rewritten in place |
| S3 bucket name | `<project_name>-sftp-<random_id.suffix>` — the random suffix keeps the globally-unique name stable across applies |
| Bucket versioning | Enabled — overwrites and deletes are recoverable; old versions accrue storage cost |
| `terraform destroy` | Fails while the bucket is non-empty. Empty it first, including object versions, then destroy |
| Bastion key | Generated by `tls_private_key.bastion`, written to `./bastion-key.pem` (mode 0600) on the apply host |
| DynamoDB tables | Created by SAM with `DeletionPolicy: RetainExceptOnCreate` — they survive a `sam delete` and must be removed manually if unwanted |

## 8. Failure modes and how they look

| Symptom | Likely cause | Where to look |
|---|---|---|
| `terraform apply` fails on `data.aws_lambda_function.toolkit_idp` | SAM stack not deployed yet, or `idp_stack_name` mismatch | Deploy the SAM stack first; confirm the stack name matches `idp_stack_name` |
| `Permission denied (password)` immediately | IdP Lambda denied the login | CloudWatch `/aws/lambda/<stack>-idp` — shows the parsed username, the matched record, and any argon2 verify error. Set the stack's `LogLevel=DEBUG` for detail |
| `no matching user records found` in IdP logs | Username case/typo, or the user record was never written | Check the `<stack>_users` table; the `user` key is lowercase |
| Upload reports an error but the file is in S3 | A client SETSTAT/FSETSTAT was rejected | Confirm `set_stat_option = "ENABLE_NO_OP"` is set on the server (see §4) |
| Login OK, but `ls` / `put` returns `Permission denied` | SFTP user role too narrow, or wrong bucket/prefix | Check `aws_iam_role_policy.sftp_user_s3` and the `HomeDirectory` in the user record |
| `Could not resolve hostname` for the SFTP endpoint | Resolving from outside the VPC | The endpoint is VPC-private. Resolve and connect from inside the VPC (the bastion) or via VPN/peering with a route to the endpoint ENIs |
| `terraform destroy` hangs/fails on the bucket | Bucket still contains objects or versions | `aws s3 rm s3://<bucket> --recursive`, then delete remaining versions, then destroy |

## 9. Extending

**Add another SFTP user:**
1. Generate an Argon2 hash for the new user (`scripts/gen-argon2-hash.sh`).
2. Add an `aws_dynamodb_table_item` in `idp.tf` with a new `user` value,
   `identity_provider_key = "local_password"`, and a `HomeDirectory` pointing
   at a distinct prefix (e.g. `/<bucket>/<newuser>`).
3. `terraform apply`. No Lambda redeploy — the handler looks the username up dynamically.
4. For true per-user isolation, scope the role (or a per-user session `Policy`) to that user's prefix — see §5.

**Change a password:** re-run `scripts/gen-argon2-hash.sh`, update `sftp_user_password_argon2_hash` in `secrets.auto.tfvars`, `terraform apply`.

**Switch the auth backend:** the toolkit ships LDAP, Okta, Entra ID, Cognito, public-key, and Secrets Manager modules. Change the `module` (and `config`) of the identity-provider record and the relevant user-record fields — the Transfer server and S3 backend are unaffected. See the toolkit README.

**Make the SFTP endpoint internet-facing:** change `endpoint_type` from `VPC` to `PUBLIC`. The VPC ENI scoping is lost; Transfer manages a public endpoint. The Lambda IdP and S3 backend keep working unchanged, and the bastion becomes unnecessary.

**Remove the bastion:** delete `bastion.tf` and `terraform apply`. Nothing in the SFTP/S3 path depends on it.
