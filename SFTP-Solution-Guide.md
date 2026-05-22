# Secure Managed SFTP on AWS — Solution Guide

> **Audience:** Customer IT / Platform team  ·  **Status:** For customer review
> **Last updated:** 21 May 2026  ·  **Owner:** _<delivery team>_

---

## 1. Overview

This solution provides a **fully managed, secure SFTP service** on AWS. End users
connect with a familiar **username and password**, and their files are stored
durably in **Amazon S3**. Every user is **isolated to their own private folder**
and cannot see or touch anyone else's data.

It is built on **AWS Transfer Family** (a managed SFTP service — no servers to
patch or scale) with a **custom identity provider**: a small function that
verifies each login against an **Amazon DynamoDB** table holding the users'
credentials. The design scales from a handful of users to **hundreds** with no
additional infrastructure.

| Aspect | Detail |
|---|---|
| Protocol | SFTP (SSH File Transfer Protocol) |
| Storage | Amazon S3 — encrypted, versioned, durable (99.999999999%) |
| Authentication | Username / password; credentials held as one-way **hashes in DynamoDB** |
| Authorization | Per-user isolation — each user confined to their own folder |
| Infrastructure | Fully managed — no EC2 servers, no patching |
| Provisioning | Infrastructure as Code (Terraform + AWS SAM) |
| Scale | 1 → hundreds of users with no architecture change |

> **Credential model.** Passwords are stored as **Argon2 hashes** (a modern,
> deliberately slow, one-way hashing algorithm) in DynamoDB — never in plain
> text. Authentication is fully self-contained in AWS, with no dependency on an
> external directory. The trade-off: password management is **administrator-led**
> — there is no end-user self-service password reset and no multi-factor
> authentication. If those are required, the identity layer can be switched to
> Amazon Cognito or a corporate directory — see [Appendix A](#appendix-a-alternative-identity-sources).

---

## 2. Architecture

```
   SFTP clients  (your users)
   WinSCP / FileZilla / OpenSSH / automated scripts
            │
            │   SFTP over SSH  —  port 22, encrypted in transit
            ▼
  ╔═══════════════════════════════════════════════════════════════╗
  ║                          AWS Cloud                            ║
  ║                                                                ║
  ║   ┌──────────────────────┐   1. login (username + password)   ║
  ║   │  AWS Transfer Family │                                     ║
  ║   │  Managed SFTP server │                                     ║
  ║   └──────────┬───────────┘                                     ║
  ║              │ 2. invoke custom identity provider on each login║
  ║              ▼                                                 ║
  ║   ┌──────────────────────┐  3. read user record  ┌───────────┐ ║
  ║   │  Custom Identity      │──────────────────────►│ DynamoDB  │ ║
  ║   │  Provider (Lambda)    │◄──────────────────────│ user      │ ║
  ║   │  • verifies password  │   password hash +     │ records   │ ║
  ║   │    against the hash   │   folder + policy     └───────────┘ ║
  ║   └──────────┬───────────┘                                      ║
  ║              │ 4. return access role + scoped policy + home dir ║
  ║              ▼                                                 ║
  ║   ┌────────────────────────────────────────────────────────┐   ║
  ║   │  Amazon S3   —   encrypted, versioned                    │   ║
  ║   │  home/alice/     home/bob/     home/carol/    …          │   ║
  ║   │  5. the session is locked to that user's folder only     │   ║
  ║   └────────────────────────────────────────────────────────┘   ║
  ╚═══════════════════════════════════════════════════════════════╝
```

### Components

| Component | Service | Role in the solution |
|---|---|---|
| **SFTP server** | AWS Transfer Family | Managed SFTP endpoint. Terminates SSH, handles transfers. No servers to run. |
| **Custom Identity Provider** | AWS Lambda | Invoked on every login; verifies the password and returns the user's session configuration. |
| **User directory** | Amazon DynamoDB | Stores one record per user: the Argon2 password hash, home folder, and access policy. |
| **File storage** | Amazon S3 | Durable object storage. One private prefix (`home/<username>/`) per user. |
| **Access role** | AWS IAM | A single role, narrowed per session so each user reaches only their own folder. |

### Deployment model — two stacks

The solution is delivered as two independently versioned Infrastructure-as-Code
stacks:

1. **Custom IdP stack** (AWS SAM) — the identity-provider Lambda and its DynamoDB
   tables. Based on the open-source, AWS-maintained
   [Transfer Family Custom IdP Toolkit](https://github.com/aws-samples/toolkit-for-aws-transfer-family).
2. **SFTP infrastructure stack** (Terraform) — the Transfer Family server, the S3
   bucket, IAM, networking, and the per-user records.

Using the maintained toolkit means the identity layer is **modular** — the
DynamoDB/Argon2 backend can later be swapped for Active Directory, Okta, or
Cognito without redesigning the solution (see
[Appendix A](#appendix-a-alternative-identity-sources)).

---

## 3. How Authentication Works

AWS Transfer Family does not store passwords itself. Instead it supports a
**custom identity provider**: a Lambda function that AWS Transfer calls on every
login attempt. That function decides whether the login succeeds and what the
user is allowed to do.

### Step by step

1. **Connect.** The user opens an SFTP connection and presents their username and
   password.
2. **Invoke.** AWS Transfer Family calls the Custom Identity Provider Lambda,
   passing the username, password, source IP, and server ID.
3. **Read the user record.** The Lambda looks the username up in the DynamoDB
   user table. The record contains the user's **Argon2 password hash**, home
   directory, access role, and scope-down policy.
4. **Verify the password.** The Lambda re-hashes the supplied password and
   compares it to the stored hash. A mismatch — or an unknown user — is rejected.
5. **Return the session definition.** On success the Lambda returns to AWS
   Transfer:
   - the **IAM role** to assume,
   - a **scope-down policy** restricting this session to the user's own folder,
   - the **home directory** (`/<bucket>/home/<username>/`).
6. **Open the session.** AWS Transfer assumes the role with the scope-down policy
   and opens the session. The user lands in — and is confined to — their own
   folder.

```
User            Transfer Family       Custom IdP Lambda         DynamoDB
 │  connect            │                     │                     │
 │  user + password    │                     │                     │
 │────────────────────►│── invoke ──────────►│                     │
 │                     │                     │── read user record ►│
 │                     │                     │◄── hash + config ───│
 │                     │            verify password against hash   │
 │                     │◄── role + policy + home dir ─┤             │
 │◄── session open ────│   (locked to home/<username>/)             │
```

### Where credentials live

- **Passwords are never stored in plain text.** Only a one-way **Argon2 hash**
  is held, in DynamoDB. The hash cannot be reversed to recover the password.
- **No passwords in code.** Infrastructure-as-Code and the source repository
  contain no plain-text passwords.
- **Password management is administrator-led.** Administrators set and reset
  passwords (see [Section 6](#6-setting-up-for-100-users)). There is no end-user
  self-service reset and no MFA in this configuration — see
  [Appendix A](#appendix-a-alternative-identity-sources) for options that add
  them.

### How each user is isolated

When the Lambda returns the session definition it includes a **scope-down
policy** built around the live `${transfer:UserName}` value. The effective
permission for any session reduces to:

> "List and read/write objects **only** under `s3://<bucket>/home/<this user>/`."

Although all users share one IAM role, each individual session is mathematically
restricted to that user's prefix. Users cannot list the bucket root, cannot see
other users' folders, and cannot read or overwrite others' files.

---

## 4. Security Model

| Control | Implementation |
|---|---|
| **Encryption in transit** | All transfers run over SSH (SFTP). Data is encrypted on the wire end to end. |
| **Encryption at rest** | The S3 bucket enforces server-side encryption on every object. |
| **Account isolation** | Each user is confined to `home/<username>/` by a per-session scope-down policy. No cross-user visibility. |
| **Least privilege** | One IAM role, automatically narrowed per session. No standing broad access. The IdP Lambda can only read its two DynamoDB tables. |
| **Credentials** | Passwords stored only as one-way Argon2 hashes in DynamoDB. No plain-text passwords anywhere. |
| **Password policy** | Enforced at onboarding time by the administrator / provisioning process (length, complexity, randomness). |
| **Public access blocked** | The S3 bucket has all four public-access-block settings enabled; it can never be made public by accident. |
| **Versioning** | S3 object versioning is enabled — accidental overwrites and deletions are recoverable. |
| **Audit logging** | AWS Transfer structured logs and IdP Lambda logs go to Amazon CloudWatch. All AWS API activity is recorded in AWS CloudTrail. |
| **Network controls** | The endpoint can be private within a VPC, or internet-facing behind an IP allow-list — see below. |

### Endpoint exposure options

| Mode | Description | Use when |
|---|---|---|
| **VPC-private** *(current)* | Endpoint reachable only from inside the AWS network (VPN / Direct Connect / peering / a bastion host). | Users are internal or arrive over private connectivity. |
| **Internet-facing, static IPs** | Public endpoint with fixed Elastic IPs and a security-group/WAF allow-list. | Users connect from many external locations. |

The solution currently deploys a **VPC-private** endpoint. For an externally
connecting user population it can be switched to internet-facing with static IPs
and an IP allow-list (and optionally AWS WAF for rate-limiting) — a configuration
change, not a redesign.

### A note on `SetStatOption`

S3 is object storage, not a filesystem. SFTP clients routinely send
`SETSTAT`/`FSETSTAT` commands (to set timestamps/permissions) after an upload,
which S3 cannot honor. The server is configured with `SetStatOption =
ENABLE_NO_OP` so these commands are safely acknowledged as no-ops — uploads
complete cleanly from every client, with no spurious errors.

---

## 5. Deployment

### Prerequisites

- An AWS account and a target region.
- Permissions to deploy IAM, Lambda, DynamoDB, S3, and Transfer Family.
- Tooling: Terraform, the AWS SAM CLI, and the AWS CLI.

### Order of deployment

| # | Stack | Creates | Tool |
|---|---|---|---|
| 1 | Custom IdP | IdP Lambda + DynamoDB tables | AWS SAM |
| 2 | SFTP infrastructure | Transfer server, S3 bucket, IAM, user records | Terraform |

The custom IdP stack is deployed first, because the SFTP stack references the
IdP Lambda. Detailed, step-by-step runbooks accompany the code.

### Key configuration parameters

| Parameter | Purpose | Typical value |
|---|---|---|
| Region | AWS region for all resources | `us-east-1` |
| Endpoint type | VPC-private or internet-facing | VPC-private |
| S3 bucket | Backing storage (created by the stack) | `<org>-sftp-<id>` |
| Home directory layout | Per-user prefix pattern | `home/<username>/` |
| Users | The `username → password-hash` map | Supplied at onboarding |

---

## 6. Setting Up for 100 Users

Going from 1 user to 100 (or more) changes **no infrastructure** — AWS Transfer
Family with a custom identity provider has no per-user server resource. A user is
simply one record in the DynamoDB table.

### The scaling model

A single set of shared components serves the entire user population:

| Shared component | Quantity | Notes |
|---|---|---|
| SFTP server | 1 | Managed; scales automatically |
| Custom IdP Lambda | 1 | Scales automatically with login volume |
| DynamoDB tables | 2 | On-demand capacity; scale to millions of records |
| IAM role | 1 | Narrowed per session by the scope-down policy |
| S3 bucket | 1 | One private prefix per user: `home/<username>/` |

The **only** thing that grows with the user count is the set of DynamoDB user
records — one small item per user, created declaratively by the Terraform
`sftp_users` map.

### Storage layout

```
s3://<org>-sftp-<id>/
 └── home/
      ├── alice/      ← alice sees this as her root "/"
      ├── bob/        ← bob sees this as his root "/"
      ├── carol/
      └── … (one prefix per user)
```

### Onboarding users in bulk

1. **Prepare a CSV** of users — one `username,password` per line. The password
   column is optional; leave it blank to have a strong random password generated:

   ```
   alice,
   bob,
   carol,
   ```

2. **Generate the password hashes** with the provided helper. It produces a
   ready-to-use configuration block on standard output, and prints any
   auto-generated passwords separately so they can be distributed to users:

   ```bash
   pip3 install argon2-cffi
   ./scripts/gen-argon2-users.sh users.csv > sftp_users.tfvars
   ```

3. **Apply.** Merge the generated block into the stack's configuration and run
   `terraform apply`. Terraform creates one DynamoDB record per user, each with
   a dedicated `home/<username>/` folder and the isolation policy.

Onboarding 1 user or 100 users is the same operation — the list simply has more
rows.

### Day-to-day user management

| Task | How |
|---|---|
| Add users | Generate hashes for the new users, add them to the `sftp_users` map, `terraform apply` |
| Remove a user | Delete the entry, `terraform apply` (the user's S3 files are retained for your retention policy) |
| Reset a password | Regenerate that user's hash, update the entry, `terraform apply` |
| Audit who exists | The `sftp_users` map is the single source of truth |

All user management is **declarative**: the `sftp_users` map is the authoritative
list, and every change is a reviewed, version-controlled apply.

> Because passwords are administrator-managed, plan a process for **distributing
> initial passwords securely** (e.g. a password manager or a one-time secret
> link) and for **handling reset requests**. If end-user self-service and MFA are
> needed, see [Appendix A](#appendix-a-alternative-identity-sources).

---

## 7. Operations

### Monitoring

| Signal | Where |
|---|---|
| Login successes / failures | CloudWatch Logs — Custom IdP Lambda log group |
| File transfer activity | CloudWatch Logs — AWS Transfer structured logs |
| Throughput & connections | CloudWatch Metrics — `AWS/Transfer` namespace (`BytesIn`, `BytesOut`, connection counts) |
| AWS API audit trail | AWS CloudTrail |

**Recommended CloudWatch alarms:** a spike in authentication failures
(possible credential-guessing), Lambda errors, and Lambda throttling.

### Troubleshooting

| Symptom | Likely cause | First check |
|---|---|---|
| Login rejected immediately | Wrong password, or user not provisioned | Custom IdP Lambda logs; confirm the user is in the `sftp_users` map |
| Login OK, but cannot list / upload | Scope-down policy or home-directory misconfiguration | IdP Lambda logs; the user's DynamoDB record |
| User can see another user's folder | Scope-down policy not applied | Confirm the user record includes the policy; review Transfer structured logs |
| Upload reports an error but the file is present | SFTP client metadata call (`SETSTAT`) on S3 | Confirmed handled — the server absorbs these calls as no-ops |
| Cannot reach the endpoint | Network / firewall / allow-list | Endpoint DNS resolution; security-group rules |

### Resilience

- **Storage durability:** S3 provides 99.999999999% durability across multiple
  Availability Zones; object versioning protects against accidental change.
- **Compute:** Transfer Family, Lambda, and DynamoDB are all managed, multi-AZ
  services — there is no single server to fail.

---

## 8. Cost Estimate

Indicative monthly cost for **100 moderately active users** (US region, May 2026
list prices — confirm with the [AWS Pricing Calculator](https://calculator.aws/)).

| Item | Basis | Approx. monthly |
|---|---|---|
| AWS Transfer Family — SFTP endpoint | ~$0.30 / hour (always-on) | **~$219** |
| Data transferred | ~$0.04 / GB up + down (e.g. 200 GB) | ~$8 |
| Amazon S3 storage | ~$0.023 / GB-month (e.g. 500 GB) | ~$12 |
| Lambda + DynamoDB | Per-login; tiny at this scale | < $1 |
| CloudWatch logs | A few GB | ~$1–3 |
| **Estimated total** | | **~$240–250 / month** |

The cost is **dominated by the fixed endpoint charge** and is essentially flat
whether you run 10 users or 500 — only data and storage scale with usage.

---

## 9. Limits and Further Scaling

- **Users:** No practical limit. DynamoDB scales to millions of records; there is
  no per-user infrastructure.
- **Concurrency:** The IdP Lambda scales automatically with login volume.
- **Throughput:** AWS Transfer Family scales transfer capacity automatically.
- **Beyond one server:** Multiple SFTP endpoints (e.g. per environment) can share
  the same identity layer.
- **Quotas:** All relevant service quotas sit far above a 100-user workload and
  can be raised via AWS Support if ever needed.

---

## Appendix A: Alternative identity sources

This solution stores credentials in DynamoDB, which is self-contained and simple
but is **administrator-managed** (no self-service reset, no MFA). The custom
identity provider is modular — the same architecture supports, as a
configuration change only:

| Identity source | Adds | Use when |
|---|---|---|
| **DynamoDB + Argon2** *(current)* | Self-contained, no external dependency | Simplicity; small/managed user base |
| **Amazon Cognito** | Self-service password reset, optional MFA | End-user self-service is required |
| **Active Directory / LDAP** | Central corporate identity | Users already exist in a corporate AD |
| **Okta / Microsoft Entra ID** | SSO / enterprise identity platform | That platform is the organisation's standard |

Switching the identity source does not change the SFTP server, the S3 storage,
the isolation model, or the user experience.

## Appendix B: Glossary

| Term | Meaning |
|---|---|
| **SFTP** | SSH File Transfer Protocol — encrypted file transfer over SSH. |
| **AWS Transfer Family** | AWS managed service that provides SFTP/FTPS/FTP endpoints. |
| **Custom Identity Provider** | A Lambda function AWS Transfer calls to authenticate and authorize each login. |
| **Argon2** | A modern, deliberately slow one-way password-hashing algorithm. |
| **Scope-down policy** | A per-session permission policy that narrows access to one user's folder. |
| **Home directory** | The folder a user lands in and is confined to on login. |
