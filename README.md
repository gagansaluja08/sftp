# AWS Transfer Family SFTP + S3

Terraform that provisions a **VPC-private** AWS Transfer Family SFTP server backed by **S3**, with username/password auth handled by the [aws-samples **toolkit-for-aws-transfer-family** custom IdP](https://github.com/aws-samples/toolkit-for-aws-transfer-family) running its **Argon2** module. A public-subnet **bastion** is included for connectivity testing.

## Two stacks

This project is deployed in two parts:

| Stack | Tool | Provisions | Deploy guide |
|---|---|---|---|
| **Custom IdP** | AWS SAM | IdP handler Lambda + 2 DynamoDB tables | [`CUSTOM-IDP.md`](CUSTOM-IDP.md) |
| **SFTP infrastructure** | Terraform (this repo) | Transfer server, S3 bucket, bastion, IdP/user records | this README |

The SAM stack must be deployed **first** — Terraform looks up its Lambda and tables by name (`idp_stack_name`).

## Architecture

```
   SFTP client                          ┌─ Toolkit custom-idp solution (separate SAM stack) ──┐
   (in-VPC, peered,                      │   ┌──────────────────┐      DynamoDB               │
    or via bastion)            invoke ───┼──►│  IdP Lambda      │──┐  ┌───────────────────┐   │
        │                     │          │   │  <stack>-idp     │  └─►│ <stack>_users     │   │
        │                     │          │   │  argon2 module   │     │ <stack>_identity_ │   │
        │                     │          │   └──────────────────┘     │   providers      │   │
   ┌────┼─────────────────────┼──────┐   │                            └───────────────────┘   │
   │    │         VPC         │      │   └──────────────────────────────────────────────────────┘
   │    │                     │      │
   │  ┌─▼───────────┐  ┌───────┴──────────────┐
   │  │ Bastion EC2 │  │  Transfer Family     │            ┌────────────────────────┐
   │  │ t2.micro    │──┤  SFTP Server         │  assumes   │  S3 bucket             │
   │  │ (test only) │  │  endpoint = VPC      │  role,     │  <project>-sftp-<rand> │
   │  └─────────────┘  │  domain   = S3       │  read/write│   └── <username>/      │
   │                   │  SetStat  = NO_OP    │ ──────────►│                        │
   │                   └──────────────────────┘            └────────────────────────┘
   └──────────────────────────────────────────────┘
```

The IdP Lambda is **not** VPC-attached (the Argon2 module only reads DynamoDB). S3 is reached by Transfer Family over the AWS backbone using the assumed user role — no VPC endpoint or NAT is involved.

### Components

| Resource | Stack | Purpose |
|---|---|---|
| `aws_transfer_server.sftp` | Terraform | SFTP server — VPC endpoint, S3 domain, Lambda IdP, `SetStatOption=ENABLE_NO_OP` |
| `aws_s3_bucket.sftp` | Terraform | Encrypted, versioned, public-access-blocked bucket backing user storage |
| `aws_iam_role.sftp_user` | Terraform | Role Transfer assumes for the session — scoped to the bucket |
| `aws_dynamodb_table_item.local_password` | Terraform | Identity-provider record → `argon2` module |
| `aws_dynamodb_table_item.sftp_user` | Terraform | User record — session settings + Argon2 password hash |
| `aws_instance.bastion` | Terraform | t2.micro public-subnet host for SFTP testing |
| IdP handler Lambda `<stack>-idp` | SAM | Custom identity provider — verifies password, returns user config |
| DynamoDB `<stack>_users` / `<stack>_identity_providers` | SAM | Storage for the records above |

### Auth flow

1. Client connects to the Transfer Family VPC endpoint (`s-xxxx.server.transfer.<region>.amazonaws.com`).
2. Transfer invokes the IdP Lambda with `username` + `password`.
3. The handler lowercases the username and reads the matching record from `<stack>_users`.
4. It loads the `local_password` record from `<stack>_identity_providers` and dispatches to the `argon2` module.
5. The `argon2` module verifies the password against the `argon2_hash` stored in the user record.
6. On success, Transfer receives `Role` and `HomeDirectory` (`/<bucket>/<user>`) from the user record.
7. Transfer assumes the role and gives the session access to the S3 prefix.

### Why `SetStatOption = ENABLE_NO_OP`

S3 is object storage, not a POSIX filesystem. After an upload, SFTP clients (WinSCP, `sftp`, many libraries) issue `SETSTAT`/`FSETSTAT` to set timestamps and permissions — operations S3 cannot honor, which surfaces to users as upload errors. `ENABLE_NO_OP` makes Transfer acknowledge those calls as no-ops, so transfers succeed cleanly.

## Usage

See [`CUSTOM-IDP.md`](CUSTOM-IDP.md) for the full runbook. In brief:

```bash
# 1. Deploy the toolkit custom-idp SAM stack (run in AWS CloudShell)
#    -> stack name "sftp-sync-idp", UseVPC=false, UserNameDelimiter=@@

# 2. Set the SFTP password
pip3 install argon2-cffi
cp secrets.auto.tfvars.example secrets.auto.tfvars
./scripts/gen-argon2-hash.sh        # paste the hash into secrets.auto.tfvars

# 3. Deploy this Terraform (after the SAM stack exists)
terraform init
terraform apply
```

### Inputs (variables.tf)

| Variable | Default | Notes |
|---|---|---|
| `aws_region` | `us-east-1` | |
| `project_name` | `sftp-sync` | Resource name prefix |
| `sftp_user_name` | `sftpuser` | Also the S3 prefix the user lands in |
| `vpc_id` | *(default VPC)* | |
| `subnet_ids` | *(all subnets)* | Recommend ≥2 AZs |
| `allowed_client_cidrs` | *(VPC CIDR)* | CIDRs allowed on `:22` |
| `idp_stack_name` | `sftp-sync-idp` | Name of the toolkit SAM stack |
| `sftp_user_password_argon2_hash` | *(required)* | Argon2 hash — set in `secrets.auto.tfvars` |
| `bastion_ssh_cidr` | `0.0.0.0/0` | **Tighten to your IP** |

### Outputs

- `sftp_server_endpoint` — VPC endpoint hostname
- `sftp_connect_command` — ready-to-use `sftp` command
- `s3_bucket` — the storage bucket
- `idp_lambda_function` / `idp_users_table` — the wired-up toolkit resources
- `bastion_public_ip` / `bastion_ssh_command`
- `sftp_server_id`, `sftp_user_name`

### Connecting

```bash
# 1. SSH into the bastion (the SFTP endpoint is VPC-private)
ssh -i ./bastion-key.pem ec2-user@<bastion_public_ip>

# 2. From the bastion, sftp to the Transfer Family endpoint
sftp sftpuser@<sftp_server_endpoint>
#    password = the plaintext you hashed with gen-argon2-hash.sh
#    uploads land in s3://<s3_bucket>/sftpuser/
```

## Cleanup

```bash
terraform destroy                                    # this repo's stack
sam delete --stack-name sftp-sync-idp                # the toolkit stack (in CloudShell)
```

`terraform destroy` fails if the S3 bucket still has objects — empty it first
(`aws s3 rm s3://<bucket> --recursive`, including versions). The
`<stack>_users` / `<stack>_identity_providers` tables have a
`RetainExceptOnCreate` deletion policy — delete them manually if unwanted. The
bastion is optional: delete `bastion.tf` once you no longer need a test host.

## File layout

```
.
├── main.tf                      # Providers, VPC/subnet discovery, locals
├── variables.tf                 # Inputs
├── outputs.tf                   # Connection helpers
├── sftp.tf                      # Transfer Family server + endpoint security group
├── s3.tf                        # S3 bucket + SFTP user IAM role
├── idp.tf                       # Toolkit Lambda lookup + IdP/user DynamoDB records
├── bastion.tf                   # Test bastion (optional)
├── scripts/
│   └── gen-argon2-hash.sh       # Argon2 password hash generator
├── secrets.auto.tfvars.example  # Template for the (gitignored) hash variable
├── CUSTOM-IDP.md                # Toolkit SAM-stack deploy runbook
└── architecture.md              # Deep dive
```
