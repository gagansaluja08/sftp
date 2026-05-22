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
| DynamoDB `<stack>_users` | SAM stack | One record per user — Argon2 hash, home directory, scope-down policy |
| DynamoDB `<stack>_identity_providers` | SAM stack | One record per IdP (`local_password` → `argon2`) |
| IdP + user records | Terraform (`idp.tf`) | `aws_dynamodb_table_item`, one per user via `for_each` |
| Transfer server wiring | Terraform (`sftp.tf`) | `function = <toolkit Lambda ARN>` |

The SAM stack must exist **before** `terraform apply`, because Terraform looks up
the Lambda and tables by name.

## One-time: deploy the toolkit (SAM)

The Lambda layer bundles `argon2-cffi`, a compiled C extension for Amazon
Linux x86_64. Build it in **AWS CloudShell**, not on macOS.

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
   the Lambda needs no private networking and no VPC endpoints.

## Set SFTP user passwords

Users are defined by the `sftp_users` map in `secrets.auto.tfvars` — a mapping
of `username` to `Argon2 password hash`. Generate the hashes once:

```bash
pip3 install argon2-cffi
cp secrets.auto.tfvars.example secrets.auto.tfvars
```

**Many users (recommended).** Put `username,password` rows in a CSV (the
password column is optional — leave it blank to auto-generate a strong one),
then:

```bash
./scripts/gen-argon2-users.sh users.csv > sftp_users.tfvars
#   any auto-generated passwords are printed to stderr — capture and distribute them
```

Merge the `sftp_users` map from `sftp_users.tfvars` into `secrets.auto.tfvars`.

**A single user.** `./scripts/gen-argon2-hash.sh` prompts for one password and
prints its hash; add a `"username" = "<hash>"` line to the `sftp_users` map.

`secrets.auto.tfvars` is gitignored. Plaintext passwords are never stored by
this project — distribute them to users and keep them safe yourself.

## Apply the Terraform

Order matters — the SAM stack must exist first:

```bash
terraform init
terraform apply
```

Terraform points the Transfer server at the toolkit Lambda, writes the
`local_password` identity-provider record, and writes one user record per
entry in `sftp_users` (each with a dedicated `home/<username>/` directory and a
scope-down policy that isolates the session to it).

## Day-2 operations

- **Add users:** generate hashes, add entries to the `sftp_users` map in
  `secrets.auto.tfvars`, `terraform apply`. Each new user automatically gets
  `home/<username>/` and the scope-down policy — no other change needed.
- **Remove a user:** delete the entry from the map, `terraform apply`. The
  user's S3 objects are retained until deleted explicitly.
- **Change a password:** regenerate that user's hash, update the entry,
  `terraform apply`.
- **Update the toolkit Lambda code:** re-run `./build.sh` + `sam deploy` in
  CloudShell. Terraform is unaffected.

## Test

From inside the VPC (the test bastion in `bastion.tf` works):

```bash
sftp <username>@<sftp_server_endpoint>
```

Uploads land in `s3://<bucket>/home/<username>/`. Authentication logs are in the
CloudWatch log group `/aws/lambda/sftp-sync-idp-idp`; set the stack's
`LogLevel` to `DEBUG` and redeploy for verbose tracing.
