# Custom IdP — AWS Transfer Family Toolkit (Argon2)

SFTP username/password authentication is handled by the
[toolkit-for-aws-transfer-family](https://github.com/aws-samples/toolkit-for-aws-transfer-family)
`custom-idp` solution, using its **Argon2** module: each user's password is
stored as an Argon2 hash in a DynamoDB record, and a Lambda verifies logins
against it. No external identity provider and no Secrets Manager are involved.

## Components

| Component | Owned by | Notes |
|-----------|----------|-------|
| IdP Lambda `<stack>-idp` | SAM stack | Invoked by Transfer Family on every login |
| DynamoDB `<stack>_users` | SAM stack | One record per user — session settings + Argon2 hash |
| DynamoDB `<stack>_identity_providers` | SAM stack | One record per IdP (`local_password` → `argon2`) |
| IdP + user records | Terraform (`idp.tf`) | `aws_dynamodb_table_item` |
| Transfer server wiring | Terraform (`sftp.tf`) | `function = <toolkit Lambda ARN>` |

The SAM stack and the Terraform stack are deployed separately. The SAM stack
must exist **before** `terraform apply`, because Terraform looks up the Lambda
and tables by name.

## One-time: deploy the toolkit (SAM)

The Lambda layer bundles `argon2-cffi`, a compiled C extension for Amazon
Linux x86_64. Build it in **AWS CloudShell**, not on macOS — a hash library
built for macOS arm64 will not load in the x86_64 Lambda runtime.

1. Open AWS CloudShell in the same account and region as the SFTP server
   (`us-east-1`).
2. Build and deploy:
   ```bash
   cd ~
   git clone https://github.com/aws-samples/toolkit-for-aws-transfer-family.git
   cd toolkit-for-aws-transfer-family/solutions/custom-idp
   ./build.sh
   sam deploy --guided --capabilities CAPABILITY_NAMED_IAM
   ```
3. Answer the `sam deploy --guided` prompts:

   | Prompt | Value |
   |--------|-------|
   | Stack Name | `sftp-sync-idp` — must match `idp_stack_name` in `terraform.tfvars` |
   | AWS Region | `us-east-1` |
   | UseVPC | `false` |
   | CreateVPC | `false` |
   | SecretsManagerPermissions | `false` |
   | UserNameDelimiter | `@@` |
   | ProvisionApi | `false` |
   | LogLevel | `INFO` |
   | EnableTracing | `false` |
   | UsersTableName / IdentityProvidersTableName | *(leave blank — let the stack create them)* |
   | Confirm changes before deploy / Allow SAM CLI IAM role creation | `y` |

   `UseVPC=false` is correct here: the Argon2 module only reads DynamoDB, so
   the Lambda needs no private networking and no VPC endpoints. (`UseVPC=true`
   is only needed for IdPs reached over a private network, e.g. LDAP/AD.)

## Set the SFTP password

```bash
pip3 install argon2-cffi                  # one-time
cp secrets.auto.tfvars.example secrets.auto.tfvars
./scripts/gen-argon2-hash.sh              # prompts for the password, prints a hash
```

Paste the printed hash into `secrets.auto.tfvars` as
`sftp_user_password_argon2_hash`. That file is gitignored. The plaintext
password is what you type into the SFTP client — store it safely yourself.

## Apply the Terraform

```bash
terraform init
terraform apply
```

Terraform reads the toolkit Lambda ARN and table names from the (already
deployed) SAM stack, points the Transfer server at the Lambda, and writes the
`local_password` identity-provider record and the user record.

## Day-2 operations

- **Change a password:** re-run `gen-argon2-hash.sh`, update the hash in
  `secrets.auto.tfvars`, `terraform apply`.
- **Add a user:** add another `aws_dynamodb_table_item` in `idp.tf` with a new
  `user` value and `identity_provider_key = "local_password"`. Each user needs
  its own Argon2 hash (and, for a separate home directory, its own EFS access
  point + setup invocation).
- **Update the toolkit Lambda code:** re-run `./build.sh` + `sam deploy` in
  CloudShell. Terraform is unaffected.

## Test

From inside the VPC (the test bastion in `bastion.tf` works):

```bash
sftp sftpuser@<sftp_server_endpoint>
```

Authentication logs: CloudWatch log group `/aws/lambda/sftp-sync-idp-idp`.
Set the stack's `LogLevel` to `DEBUG` and redeploy if you need verbose tracing.
