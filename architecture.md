# Architecture: AWS Transfer Family SFTP + S3

> Companion to [README.md](README.md) — README is the quickstart, this document is the deep dive: auth flow, per-user isolation, IAM trust boundaries, network paths, failure modes. The custom IdP deploy runbook lives in [CUSTOM-IDP.md](CUSTOM-IDP.md).

---

## 1. Component overview

The system is two independently deployed stacks: the **toolkit custom-idp** SAM stack (IdP Lambda + DynamoDB), and the **SFTP infrastructure** Terraform stack (Transfer server, S3 bucket, IAM, bastion). Terraform consumes the SAM stack's outputs by name and manages the records inside its DynamoDB tables.

```
                                  ┌─ Toolkit custom-idp (SAM stack) ─────────────────────┐
                                  │                                                      │
                                  │   ┌──────────────────────┐    GetItem / Query        │
                          invoke  │   │  IdP Lambda           │   ┌──────────────────────┐│
              ┌───────────────────┼──►│  <stack>-idp          │──►│ <stack>_users        ││
              │                   │   │  python3.11, argon2   │   │  • one record / user ││
              │                   │   │  not VPC-attached     │   │ <stack>_identity_    ││
              │                   │   └──────────────────────┘   │   providers          ││
              │                   └──────────────────────────────└──────────────────────┘┘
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
              │ assume shared role + per-session scope-down policy
              ▼
   ┌──────────────────────────────────────────────┐
   │  S3 bucket  <project>-sftp-<rand>             │
   │  encrypted (SSE-S3), versioned, no public acl │
   │   home/alice/   home/bob/   home/carol/  …    │
   │  (each session is confined to one prefix)     │
   └──────────────────────────────────────────────┘
```

S3 is **not** inside the VPC. Transfer Family accesses it in the service plane using the assumed role — there is no S3 gateway endpoint, NAT, or ENI on the storage path.

## 2. Why this design

| Requirement | Choice | Rationale |
|---|---|---|
| Private network exposure | `endpoint_type = VPC` | DNS resolves to ENIs in the VPC; no public ingress to SFTP |
| Username/password auth | `identity_provider_type = AWS_LAMBDA` | Service-managed only supports SSH keys; a Lambda IdP returns the user definition per request |
| Reusable, modular IdP | toolkit-for-aws-transfer-family `custom-idp` | Maintained upstream; modular — the Argon2 backend can be swapped for LDAP/Okta/Cognito without redesign |
| Credentials in DynamoDB | `argon2` module | Each user's password is stored as an Argon2 hash in their DynamoDB record — no external directory, no Secrets Manager |
| IdP Lambda networking | `UseVPC=false` | The Argon2 module only reads DynamoDB; no private connectivity needed, which removes the VPC-endpoint prerequisite |
| Object storage backend | `domain = S3` | Durable, cheap, versioned. No mount targets or POSIX bootstrap to manage |
| Clean uploads from any client | `SetStatOption = ENABLE_NO_OP` | S3 cannot honor `SETSTAT`/`FSETSTAT`; without this, clients surface upload errors (see §4) |
| Scale to many users | One IAM role + per-session scope-down policy | Avoids the ~1,000 IAM-roles-per-account limit; one record per user is the only thing that grows (see §5, §6) |
| Connectivity testing | Public bastion in same VPC | The endpoint is private — an in-VPC host is needed to reach it; flagged optional in `bastion.tf` |

**Two-stack split.** The toolkit ships as an AWS SAM application (the IdP Lambda layer bundles `argon2-cffi`, a compiled C extension that must be built for Amazon Linux x86_64). It is deployed separately — see [CUSTOM-IDP.md](CUSTOM-IDP.md). Terraform locates the Lambda (`<stack>-idp`) and tables (`<stack>_users`, `<stack>_identity_providers`) by name via `var.idp_stack_name` and manages the records inside them.

**Trade-off.** Storing credentials as Argon2 hashes in DynamoDB keeps the solution self-contained, but it provides no self-service password reset and no MFA — passwords are administered. If those are required, switch the IdP module to Cognito or a corporate directory (see §9).

## 3. Authentication and per-user isolation

```
client            Transfer Family        IdP Lambda                 DynamoDB
  │  connect             │                    │                         │
  │  user + password     │                    │                         │
  │─────────────────────►│── invoke ─────────►│                         │
  │                      │                    │── get <stack>_users ───►│
  │                      │                    │   key = lower(username) │
  │                      │                    │◄── user record ─────────│
  │                      │                    │   {Role, HomeDirectory, │
  │                      │                    │    Policy, argon2_hash} │
  │                      │            argon2 module:                    │
  │                      │            PasswordHasher().verify(          │
  │                      │              argon2_hash, password)          │
  │                      │◄── Role + Policy + │                         │
  │                      │    HomeDirectory ──│   (exception → deny)    │
  │                      │                    │                         │
  │                      │── assume role with the scope-down Policy ──► │
  │◄── session open ─────│   confined to home/<username>/               │
```

**Per-record contents.** Each user has one item in `<stack>_users`, written by Terraform (`idp.tf`, `for_each` over `var.sftp_users`). Its `config` map holds:
- `argon2_hash` — the user's password hash (verified by the `argon2` module).
- `Role` — the shared IAM role ARN.
- `HomeDirectory` — `/<bucket>/home/<username>` (`HomeDirectoryType = PATH`).
- `Policy` — the scope-down session policy (identical for all users; see below).

**How isolation works.** The `Policy` is an IAM policy returned per session. It grants S3 access only under `home/${transfer:UserName}/`, where `${transfer:UserName}` is substituted by AWS Transfer Family at login. So although every user assumes the **same** IAM role, each session's effective permission is the intersection of the role and that user's scoped policy — it can list and read/write **only that user's folder**. Users cannot see the bucket root or other users' prefixes.

**Other notes:**
- The handler **lowercases** the incoming username; record keys are stored lowercased (`lower(each.key)` in `idp.tf`).
- `argon2-cffi`'s `verify()` raises on a bad password; the handler turns any exception into an auth denial.
- The username delimiter is `@@`. A user logs in as plain `<username>` or explicitly as `<username>@@local_password`.

## 4. S3 and the SETSTAT no-op

S3 is object storage, not a POSIX filesystem. The SFTP protocol lets clients
issue `SETSTAT`/`FSETSTAT` to set attributes — modification time, mode bits —
typically right after an upload. S3 has no per-object mutable attributes, so
Transfer Family would return an error and most clients (WinSCP especially)
surface it as a failed transfer even though the bytes landed correctly.

`aws_transfer_server.sftp.protocol_details.set_stat_option = "ENABLE_NO_OP"`
tells Transfer to **accept** `SETSTAT`/`FSETSTAT` and silently do nothing.
Uploads then complete cleanly from every client.

There is no home-directory bootstrap step: an S3 prefix does not need to exist
before use. A user lands at `/<bucket>/home/<username>` and the `home/<username>/`
prefix materializes when the first object is written.

## 5. IAM trust boundaries

| Role | Stack | Trusted by | Permissions |
|---|---|---|---|
| `sftp-sync-sftp-user-role` | Terraform | `transfer.amazonaws.com` | `s3:ListBucket`/`GetBucketLocation` on the bucket; object actions on `bucket/home/*`. **Narrowed per session** by the scope-down policy. |
| `<stack>-idp` execution role | SAM | `lambda.amazonaws.com` | `dynamodb:GetItem`/`Query` on the two tables, `transfer:DescribeServer`, basic logging |

Critical scoping decisions:
- **One role, N session policies.** A role per user would hit the account's ~1,000-role limit and be unmanageable. Instead a single role is the *ceiling*, and the scope-down `Policy` in each user record is the per-session *floor*. The effective permission is their intersection — each session reaches only `home/<username>/`.
- The shared role's object access is itself limited to `bucket/home/*`, so nothing outside the `home/` area is reachable even before the scope-down policy applies.
- The IdP Lambda's role is created and scoped by the SAM template. It has DynamoDB read on exactly the two solution tables and **no** Secrets Manager access (`SecretsManagerPermissions=false`) — the Argon2 module never needs it.
- Transfer's `lambda:InvokeFunction` permission on the IdP Lambda is created by the SAM template (`IdpHandlerFunctionPermission`), scoped by `SourceAccount` — any Transfer server in this account may invoke it.
- The bastion has **no IAM role or instance profile** — it is purely an SFTP client host.

## 6. Network paths and security groups

```
                 22/tcp                    22/tcp                  22/tcp
   client ────────────────► bastion ────────────────► SFTP endpoint ENI
                            (public IP)               (private)
```

Neither the IdP Lambda nor the S3 backend is on a VPC network path:
- The IdP Lambda is not VPC-attached — Transfer invokes it through the Lambda service API; it reaches DynamoDB and STS over public AWS service endpoints.
- S3 is reached by the Transfer Family service using the assumed role, over the AWS backbone — not from a VPC ENI.

| SG | Ingress | Source |
|---|---|---|
| `bastion-sg` | 22/tcp | `var.bastion_ssh_cidr` (default `0.0.0.0/0` — **tighten to your IP**) |
| `sftp-endpoint-sg` | 22/tcp | `var.allowed_client_cidrs` (default = VPC CIDR) |

Both SGs allow all egress. The constraint is on ingress.

## 7. State and lifecycle

| Concern | Behavior |
|---|---|
| Deploy ordering | The SAM stack must exist before `terraform apply` — `data.aws_lambda_function.toolkit_idp` and the `aws_dynamodb_table_item` resources resolve against SAM-created resources |
| User records | One `aws_dynamodb_table_item.sftp_user["<username>"]` per entry in `var.sftp_users` (`for_each`). Adding/removing a map entry adds/removes a record on the next apply |
| Password changes | Regenerate the hash, update that user's entry in `secrets.auto.tfvars`, `terraform apply` — the record's `argon2_hash` is rewritten in place |
| Sensitivity | `var.sftp_users` is marked sensitive; `for_each` iterates over the (non-sensitive) usernames and looks each hash up from the map, so hashes never appear as resource instance keys |
| S3 bucket name | `<project_name>-sftp-<random_id.suffix>` — the random suffix keeps the globally-unique name stable across applies |
| Bucket versioning | Enabled — overwrites and deletes are recoverable; old versions accrue storage cost |
| `terraform destroy` | Fails while the bucket is non-empty — empty it (including object versions) first |
| Bastion key | Generated by `tls_private_key.bastion`, written to `./bastion-key.pem` (mode 0600) on the apply host |
| DynamoDB tables | Created by SAM with `DeletionPolicy: RetainExceptOnCreate` — they survive `sam delete` and must be removed manually if unwanted |

## 8. Failure modes and how they look

| Symptom | Likely cause | Where to look |
|---|---|---|
| `terraform apply` fails on `data.aws_lambda_function.toolkit_idp` | SAM stack not deployed, or `idp_stack_name` mismatch | Deploy the SAM stack first; confirm the stack name |
| `Permission denied (password)` immediately | IdP Lambda denied the login | CloudWatch `/aws/lambda/<stack>-idp` — parsed username, matched record, argon2 verify error. Set `LogLevel=DEBUG` for detail |
| `no matching user records found` | Username typo, or the user is not in `sftp_users` | Check the `<stack>_users` table; the `user` key is lowercase |
| Login OK, but `ls`/`put` returns `Permission denied` | Scope-down policy or home-directory mismatch | The `Policy` and `HomeDirectory` in the user record; the shared role in `s3.tf` |
| User can see another user's folder | Scope-down policy not applied | Confirm the user record includes `Policy`; check Transfer structured logs |
| Upload reports an error but the file is present | A client SETSTAT/FSETSTAT was rejected | Confirm `set_stat_option = "ENABLE_NO_OP"` on the server (see §4) |
| `Could not resolve hostname` for the endpoint | Resolving from outside the VPC | The endpoint is VPC-private — connect from inside the VPC (the bastion) or via VPN/peering |

## 9. Extending

**Add or remove users:** edit the `sftp_users` map in `secrets.auto.tfvars` and `terraform apply`. Generate hashes with `scripts/gen-argon2-users.sh` (bulk, from a CSV) or `scripts/gen-argon2-hash.sh` (single). See [§6 of the Solution Guide](SFTP-Solution-Guide.md) for the onboarding procedure at scale.

**Switch the auth backend:** the toolkit ships LDAP, Okta, Entra ID, Cognito, public-key, and Secrets Manager modules. Switching to Cognito or a corporate directory adds self-service password reset and MFA. Change the `module` (and `config`) of the identity-provider record and the relevant user-record fields — the Transfer server and S3 backend are unaffected.

**Make the SFTP endpoint internet-facing:** change `endpoint_type` from `VPC` to `PUBLIC` (or `VPC` with Elastic IPs). The IdP, isolation model, and S3 backend keep working unchanged; the bastion becomes admin-only.

**Remove the bastion:** delete `bastion.tf` and `terraform apply`. Nothing in the SFTP/S3 path depends on it.
