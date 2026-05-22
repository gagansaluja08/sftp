# AWS Transfer Family SFTP + S3

Terraform that provisions a **VPC-private** AWS Transfer Family SFTP server backed by **S3**. Username/password authentication is handled by the [aws-samples **toolkit-for-aws-transfer-family** custom IdP](https://github.com/aws-samples/toolkit-for-aws-transfer-family) running its **Argon2** module — each user's password is stored as an Argon2 hash in **DynamoDB**. Every user gets a **dedicated, isolated folder** (`home/<username>/`). The design scales to hundreds of users with no per-user infrastructure. A public-subnet **bastion** is included for connectivity testing.

## Two stacks

| Stack | Tool | Provisions | Deploy guide |
|---|---|---|---|
| **Custom IdP** | AWS SAM | IdP handler Lambda + 2 DynamoDB tables | [`CUSTOM-IDP.md`](CUSTOM-IDP.md) |
| **SFTP infrastructure** | Terraform (this repo) | Transfer server, S3 bucket, IAM, IdP/user records | this README |

The SAM stack is deployed **first** — Terraform looks up its Lambda and tables by name (`idp_stack_name`).

## Architecture

```
   SFTP clients (many users)
            │  SFTP over SSH — port 22, encrypted
            ▼
  ┌───────────────────────┐   1. login (username + password)
  │  AWS Transfer Family  │
  │  SFTP server (S3)     │
  └──────────┬────────────┘
             │ 2. invoke custom IdP on every login
             ▼
  ┌───────────────────────┐  3. read user record   ┌──────────────────┐
  │  Custom IdP Lambda     │───────────────────────►│ DynamoDB          │
  │  (toolkit, argon2)     │◄───────────────────────│ user records:     │
  │  verifies password     │   hash + home + policy │ hash, home, policy│
  └──────────┬────────────┘                         └──────────────────┘
             │ 4. return role + scope-down policy + home directory
             ▼
  ┌────────────────────────────────────────────────────────────┐
  │  Amazon S3   —   encrypted, versioned                        │
  │   home/alice/   home/bob/   home/carol/   …                  │
  │  5. the session is locked to that user's own folder          │
  └────────────────────────────────────────────────────────────┘
```

### Components

| Resource | Stack | Purpose |
|---|---|---|
| `aws_transfer_server.sftp` | Terraform | SFTP server — VPC endpoint, S3 domain, Lambda IdP, `SetStatOption=ENABLE_NO_OP` |
| `aws_s3_bucket.sftp` | Terraform | Encrypted, versioned, public-access-blocked storage |
| `aws_iam_role.sftp_user` | Terraform | **One** role shared by all users; narrowed per session |
| `aws_dynamodb_table_item.local_password` | Terraform | Identity-provider record → `argon2` module |
| `aws_dynamodb_table_item.sftp_user` (one per user) | Terraform | User record — Argon2 hash, home directory, scope-down policy |
| `aws_instance.bastion` | Terraform | t2.micro public-subnet host for SFTP testing |
| IdP handler Lambda `<stack>-idp` | SAM | Custom identity provider — verifies password, returns user config |
| DynamoDB `<stack>_users` / `<stack>_identity_providers` | SAM | Storage for the records above |

### Authentication & per-user isolation

1. Client connects and presents username + password.
2. AWS Transfer invokes the IdP Lambda.
3. The Lambda reads the user's record from `<stack>_users` and verifies the password against the stored Argon2 hash.
4. On success it returns the shared IAM role, the user's home directory (`/<bucket>/home/<username>`), and a **scope-down session policy**.
5. AWS Transfer applies the policy — using the `${transfer:UserName}` variable it confines the session to `home/<username>/`. Even though all users share one IAM role, each session can reach only that user's folder.

## Usage

See [`CUSTOM-IDP.md`](CUSTOM-IDP.md) for the full runbook. In brief:

```bash
# 1. Deploy the toolkit custom-idp SAM stack (AWS CloudShell)
#    -> stack name "sftp-sync-idp", UseVPC=false, UserNameDelimiter=@@

# 2. Generate Argon2 password hashes
pip3 install argon2-cffi
./scripts/gen-argon2-users.sh users.csv > sftp_users.tfvars   # bulk, from CSV
#   then merge the sftp_users map into secrets.auto.tfvars

# 3. Deploy this Terraform (after the SAM stack exists)
terraform init
terraform apply
```

## Managing users

Users are the `sftp_users` map in `secrets.auto.tfvars` (username → Argon2 hash):

| Task | How |
|---|---|
| Add users | Generate hashes (`gen-argon2-users.sh`), add entries to the map, `terraform apply` |
| Remove a user | Delete the entry, `terraform apply` (S3 data is retained) |
| Change a password | Regenerate that user's hash, update the entry, `terraform apply` |

Each user automatically gets `home/<username>/` and is isolated to it. No self-service password reset or MFA — passwords are administered (the trade-off of keeping credentials in DynamoDB).

### Inputs (variables.tf)

| Variable | Default | Notes |
|---|---|---|
| `aws_region` | `us-east-1` | |
| `project_name` | `sftp-sync` | Resource name prefix |
| `vpc_id` | *(default VPC)* | |
| `subnet_ids` | *(all subnets)* | Recommend ≥2 AZs |
| `allowed_client_cidrs` | *(VPC CIDR)* | CIDRs allowed on `:22` |
| `idp_stack_name` | `sftp-sync-idp` | Name of the toolkit SAM stack |
| `sftp_users` | *(required)* | Map of `username => Argon2 hash`; set in `secrets.auto.tfvars` |
| `bastion_ssh_cidr` | `0.0.0.0/0` | **Tighten to your IP** |

### Outputs

- `sftp_server_endpoint` — VPC endpoint hostname
- `sftp_connect_hint` — connect command template
- `sftp_usernames` / `sftp_user_count` — provisioned users
- `s3_bucket` — storage bucket
- `idp_lambda_function` / `idp_users_table` — wired-up toolkit resources
- `bastion_public_ip` / `bastion_ssh_command`, `sftp_server_id`

### Connecting

```bash
# 1. SSH into the bastion (the SFTP endpoint is VPC-private)
ssh -i ./bastion-key.pem ec2-user@<bastion_public_ip>

# 2. From the bastion, sftp as any provisioned user
sftp <username>@<sftp_server_endpoint>
#    uploads land in s3://<s3_bucket>/home/<username>/
```

## Cleanup

```bash
terraform destroy                                    # this repo's stack
sam delete --stack-name sftp-sync-idp                # the toolkit stack (CloudShell)
```

`terraform destroy` fails if the S3 bucket is non-empty — empty it first
(`aws s3 rm s3://<bucket> --recursive`, including versions).

## File layout

```
.
├── main.tf                      # Providers, VPC/subnet discovery, locals
├── variables.tf                 # Inputs
├── outputs.tf                   # Connection helpers
├── sftp.tf                      # Transfer Family server + endpoint security group
├── s3.tf                        # S3 bucket + shared SFTP user IAM role
├── idp.tf                       # Toolkit Lambda lookup + IdP/user records + scope-down policy
├── bastion.tf                   # Test bastion (optional)
├── scripts/
│   ├── gen-argon2-users.sh      # Bulk Argon2 hash generator (CSV -> sftp_users map)
│   └── gen-argon2-hash.sh       # Single-user Argon2 hash generator
├── secrets.auto.tfvars.example  # Template for the (gitignored) sftp_users map
├── CUSTOM-IDP.md                # Toolkit SAM-stack deploy runbook
├── architecture.md              # Deep dive
└── SFTP-Solution-Guide.md       # Customer-facing solution guide
```
