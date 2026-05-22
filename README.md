# AWS Transfer Family SFTP + EFS

Terraform that provisions a **VPC-private** AWS Transfer Family SFTP server backed by **EFS**, with username/password auth handled by the [aws-samples **toolkit-for-aws-transfer-family** custom IdP](https://github.com/aws-samples/toolkit-for-aws-transfer-family) running its **Argon2** module. A public-subnet **bastion** is included for connectivity testing.

## Two stacks

This project is deployed in two parts:

| Stack | Tool | Provisions | Deploy guide |
|---|---|---|---|
| **Custom IdP** | AWS SAM | IdP handler Lambda + 2 DynamoDB tables | [`CUSTOM-IDP.md`](CUSTOM-IDP.md) |
| **SFTP infrastructure** | Terraform (this repo) | Transfer server, EFS, bastion, IdP/user records | this README |

The SAM stack must be deployed **first** — Terraform looks up its Lambda and tables by name (`idp_stack_name`).

## Architecture

```
   SFTP client                          ┌─ Toolkit custom-idp solution (separate SAM stack) ──┐
   (in-VPC, peered,                      │                                                    │
    or via bastion)                      │   ┌──────────────────┐      DynamoDB               │
        │                     invoke ────┼──►│  IdP Lambda      │──┐  ┌───────────────────┐   │
        │                     │          │   │  <stack>-idp     │  └─►│ <stack>_users     │   │
        │                     │          │   │  argon2 module   │     │ <stack>_identity_ │   │
        │                     │          │   └──────────────────┘     │   providers      │   │
   ┌────┼─────────────────────┼──────┐   │                            └───────────────────┘   │
   │    │         VPC         │      │   └──────────────────────────────────────────────────────┘
   │    │                     │      │
   │  ┌─▼───────────┐  ┌───────┴────────────┐
   │  │ Bastion EC2 │  │  Transfer Family   │
   │  │ t2.micro    │──┤  SFTP Server       │  SSH :22 from bastion / in-VPC client
   │  │ (test only) │  │  endpoint = VPC    │
   │  └─────────────┘  │  domain   = EFS    │
   │                   │  identity = LAMBDA │
   │                   └─────────┬──────────┘
   │                             │ NFS :2049
   │  ┌───────────────┐  ┌───────▼─────────────────────────────┐
   │  │ Setup Lambda  │  │  EFS file system (encrypted)        │
   │  │ (setup.py)    │─►│   ├── mount target per subnet       │
   │  │ one-shot      │  │   └── access point → /home/<user>   │
   │  │ bootstrap     │  │       (uid:gid 1000:1000)           │
   │  └───────────────┘  └─────────────────────────────────────┘
   └──────────────────────────────────────────────────────────────┘
```

The IdP Lambda is **not** VPC-attached: the Argon2 module only reads DynamoDB, so no private networking is required.

### Components

| Resource | Stack | Purpose |
|---|---|---|
| `aws_transfer_server.sftp` | Terraform | SFTP server, VPC endpoint, EFS domain, Lambda identity provider |
| `aws_efs_file_system.sftp` | Terraform | Encrypted EFS storage backing user home directories |
| `aws_efs_access_point.user_home` | Terraform | Scoped POSIX access for `/home/<user>` |
| `aws_lambda_function.setup` | Terraform | One-shot bootstrap that creates the user's EFS home directory |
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
6. On success, Transfer receives `Role`, `HomeDirectory` (`/<efs-id>/home/<user>`), and `PosixProfile` from the user record.
7. Transfer assumes the role and mounts EFS for the session at the user's home directory.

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
| `sftp_user_name` | `sftpuser` | |
| `vpc_id` | *(default VPC)* | |
| `subnet_ids` | *(all subnets)* | Recommend ≥2 AZs |
| `allowed_client_cidrs` | *(VPC CIDR)* | CIDRs allowed on `:22` |
| `posix_uid` / `posix_gid` | `1000` / `1000` | EFS ownership |
| `idp_stack_name` | `sftp-sync-idp` | Name of the toolkit SAM stack |
| `sftp_user_password_argon2_hash` | *(required)* | Argon2 hash — set in `secrets.auto.tfvars` |
| `bastion_ssh_cidr` | `0.0.0.0/0` | **Tighten to your IP** |

### Outputs

- `sftp_server_endpoint` — VPC endpoint hostname
- `sftp_connect_command` — ready-to-use `sftp` command
- `idp_lambda_function` / `idp_users_table` — the wired-up toolkit resources
- `bastion_public_ip` / `bastion_ssh_command`
- `efs_file_system_id`, `sftp_server_id`, `sftp_user_name`

### Connecting

```bash
# 1. SSH into the bastion (the SFTP endpoint is VPC-private)
ssh -i ./bastion-key.pem ec2-user@<bastion_public_ip>

# 2. From the bastion, sftp to the Transfer Family endpoint
sftp sftpuser@<sftp_server_endpoint>
#    password = the plaintext you hashed with gen-argon2-hash.sh
```

## Cleanup

```bash
terraform destroy                                    # this repo's stack
sam delete --stack-name sftp-sync-idp                # the toolkit stack (in CloudShell)
```

The `<stack>_users` / `<stack>_identity_providers` tables have a `RetainExceptOnCreate` deletion policy — delete them manually if you want them gone. The bastion is optional: delete `bastion.tf` once you no longer need an in-VPC test host.

## File layout

```
.
├── main.tf                      # Providers, VPC/subnet discovery, locals
├── variables.tf                 # Inputs
├── outputs.tf                   # Connection helpers
├── sftp.tf                      # Transfer Family server
├── efs.tf                       # EFS, mount targets, access point, security groups
├── lambda.tf                    # Setup Lambda + IAM
├── idp.tf                       # Toolkit Lambda lookup + IdP/user DynamoDB records
├── bastion.tf                   # Test bastion (optional)
├── lambda/
│   └── setup.py                 # EFS home directory bootstrap
├── scripts/
│   └── gen-argon2-hash.sh       # Argon2 password hash generator
├── secrets.auto.tfvars.example  # Template for the (gitignored) hash variable
├── CUSTOM-IDP.md                # Toolkit SAM-stack deploy runbook
└── architecture.md              # Deep dive
```
