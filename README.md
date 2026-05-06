# AWS Transfer Family SFTP + EFS

Terraform module that provisions a **VPC-private** AWS Transfer Family SFTP server backed by **EFS**, with username/password auth handled by a **custom Lambda identity provider**. A public-subnet **bastion** is included for connectivity testing.

## Architecture

```
                    ┌─────────────────────────────────────────────────────────┐
                    │                          VPC                            │
                    │                                                         │
   SFTP client      │   ┌────────────────┐         ┌──────────────────────┐  │
   (in-VPC, peered, │   │   Bastion EC2  │         │  Transfer Family     │  │
    or via bastion) │   │   t2.micro     │  SFTP   │  SFTP Server         │  │
        │           │   │   (public IP)  │ ──────► │  endpoint=VPC        │  │
        │  SSH      │   │                │  :22    │  domain=EFS          │  │
        ├──────────►│   │  AL2023        │         │  identity=AWS_LAMBDA │  │
        │           │   └────────────────┘         └─────────┬────────────┘  │
        │           │                                        │               │
        │  SFTP     │                            invokes     │  NFS :2049    │
        ├───────────┼─────────────────────────►  ┌───────────▼────────────┐  │
                    │                            │  Auth Lambda            │  │
                    │   ┌─────────────────────┐  │  (auth.py)              │  │
                    │   │  Setup Lambda       │  │  reads Secrets Manager  │  │
                    │   │  (setup.py)         │  │  returns POSIX profile  │  │
                    │   │  one-shot bootstrap │  │  + EFS HomeDirectory    │  │
                    │   │  /home/<user>       │  └────────────┬────────────┘  │
                    │   │  on EFS             │               │               │
                    │   └──────────┬──────────┘               │               │
                    │              │ NFS :2049                │               │
                    │              ▼                          ▼               │
                    │   ┌──────────────────────────────────────────────────┐  │
                    │   │  EFS file system  (encrypted)                    │  │
                    │   │   ├── mount targets in each subnet               │  │
                    │   │   └── access point → /home/<user>  (uid/gid)     │  │
                    │   └──────────────────────────────────────────────────┘  │
                    └─────────────────────────────────────────────────────────┘

                              ┌────────────────────────┐
                              │   Secrets Manager      │
                              │   sftp-sync/sftp/<u>   │
                              │   { Password, Role,    │
                              │     HomeDirectory,     │
                              │     PosixProfile }     │
                              └────────────────────────┘
```

### Components

| Resource | Purpose |
|---|---|
| `aws_transfer_server.sftp` | SFTP server, VPC endpoint, EFS domain, Lambda identity provider |
| `aws_efs_file_system.sftp` | Encrypted EFS storage backing user home directories |
| `aws_efs_access_point.user_home` | Scoped POSIX access for `/home/<user>` |
| `aws_lambda_function.auth` | Custom identity provider — validates password against Secrets Manager, returns POSIX profile + role |
| `aws_lambda_function.setup` | One-shot bootstrap that creates the user's EFS home directory |
| `aws_secretsmanager_secret.sftp_user` | Stores password and SFTP user metadata |
| `aws_instance.bastion` | t2.micro public-subnet host for SFTP testing |
| Security groups | Tight 22/2049 rules between SFTP endpoint, Lambda, EFS, bastion |

### Auth flow
1. Client connects to the Transfer Family VPC endpoint (`s-xxxx.server.transfer.<region>.amazonaws.com`).
2. Transfer invokes `auth` Lambda with `username` + `password`.
3. Lambda fetches `sftp-sync/sftp/<username>` from Secrets Manager and compares the password.
4. On match, Lambda returns `Role`, `HomeDirectory` (`/<efs-id>/home/<user>`), and `PosixProfile` (`uid/gid`).
5. Transfer mounts EFS for the session at the user's home directory.

## Usage

```bash
terraform init
terraform plan -out=tfplan
terraform apply tfplan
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
| `bastion_ssh_cidr` | `0.0.0.0/0` | **Tighten to your IP** |

### Outputs
- `sftp_server_endpoint` — VPC endpoint hostname
- `sftp_connect_command` — ready-to-use `sftp` command
- `bastion_public_ip` / `bastion_ssh_command`
- `fetch_password_command` — pulls the generated password from Secrets Manager
- `efs_file_system_id`, `secret_arn`, `sftp_server_id`

### Connecting

```bash
# 1. Get the password
aws secretsmanager get-secret-value \
  --secret-id sftp-sync/sftp/sftpuser \
  --region us-east-1 \
  --query SecretString --output text | jq -r .Password

# 2. SSH into the bastion (the SFTP endpoint is VPC-private)
ssh -i ./bastion-key.pem ec2-user@<bastion_public_ip>

# 3. From the bastion, sftp to the Transfer Family endpoint
sftp sftpuser@<sftp_server_endpoint>
```

## Cleanup

```bash
terraform destroy
```

The bastion is intentionally optional — delete `bastion.tf` (or `terraform destroy -target=...`) once you no longer need an in-VPC test host.

## File layout

```
.
├── main.tf            # Providers, VPC/subnet discovery, locals
├── variables.tf       # Inputs
├── outputs.tf         # Connection helpers
├── sftp.tf            # Transfer Family server
├── efs.tf             # EFS, mount targets, access point, security groups
├── lambda.tf          # auth + setup Lambdas, IAM
├── secrets.tf         # Secrets Manager user record
├── bastion.tf         # Test bastion (optional)
└── lambda/
    ├── auth.py        # Custom identity provider
    └── setup.py       # EFS home directory bootstrap
```
