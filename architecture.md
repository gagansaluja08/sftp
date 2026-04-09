# SFTP-S3-EC2 Sync Architecture

## High-Level Architecture

```
                                EXTERNAL USERS / PARTNERS
                                         │
                                         │ SFTP (port 22)
                                         │ Auth: SSH Key (sftp-key.pem)
                                         ▼
                          ┌──────────────────────────────┐
                          │   AWS TRANSFER FAMILY (SFTP)  │
                          │   ─────────────────────────   │
                          │   Protocol: SFTP              │
                          │   Endpoint: PUBLIC            │
                          │   Auth: SERVICE_MANAGED       │
                          │   User: sftpuser              │
                          │                               │
                          │   IAM Role:                   │
                          │   sftp-sync-sftp-user-role    │
                          │   (s3:Get/Put/Delete/List)    │
                          └──────────────┬────────────────┘
                                         │
                            Logical Directory Mapping:
                            /inbound  → s3://bucket/inbound/
                            /outbound → s3://bucket/outbound/
                                         │
                                         ▼
┌────────────────────────────────────────────────────────────────────────────┐
│                          S3 BUCKET                                         │
│                     sftp-sync-<random-hex>                                  │
│  ┌──────────────────────────────────────────────────────────────────────┐  │
│  │  Security:                                                           │  │
│  │  • SSE-AES256 encryption at rest                                     │  │
│  │  • Versioning enabled                                                │  │
│  │  • All public access blocked                                         │  │
│  │  • Access only via IAM roles (SFTP role + EC2 role)                  │  │
│  └──────────────────────────────────────────────────────────────────────┘  │
│                                                                            │
│         ┌─────────────────┐              ┌──────────────────┐              │
│         │   /inbound/     │              │   /outbound/     │              │
│         │                 │              │                  │              │
│         │  Partners drop  │              │  EC2 pushes      │              │
│         │  files here     │              │  files here      │              │
│         │  via SFTP       │              │  for partners    │              │
│         └────────┬────────┘              └────────▲─────────┘              │
│                  │                                │                        │
└──────────────────┼────────────────────────────────┼────────────────────────┘
                   │                                │
                   │  aws s3 sync (pull)            │  aws s3 sync (push)
                   │  S3 → EC2                      │  EC2 → S3
                   │  every 5 min                   │  every 5 min
                   │                                │
                   ▼                                │
┌────────────────────────────────────────────────────────────────────────────┐
│                                                                            │
│   VPC: 10.0.0.0/16  (sftp-sync-vpc)                                       │
│   ┌────────────────────────────────────────────────────────────────────┐   │
│   │  Public Subnet: 10.0.1.0/24                                       │   │
│   │  Route: 0.0.0.0/0 → Internet Gateway                              │   │
│   │                                                                    │   │
│   │  ┌────────────────────────────────────────────────────────────┐   │   │
│   │  │  EC2 INSTANCE (Amazon Linux 2023, t3.micro)                │   │   │
│   │  │  ──────────────────────────────────────────────            │   │   │
│   │  │                                                            │   │   │
│   │  │  IAM Instance Profile: sftp-sync-ec2-profile               │   │   │
│   │  │  IAM Role: sftp-sync-ec2-role                              │   │   │
│   │  │  (s3:Get/Put/Delete/List on bucket)                        │   │   │
│   │  │                                                            │   │   │
│   │  │  SSH Access: ec2-key.pem (port 22)                         │   │   │
│   │  │  EBS: 20GB gp3, encrypted                                  │   │   │
│   │  │                                                            │   │   │
│   │  │  ┌──────────────────────────────────────────────────┐     │   │   │
│   │  │  │  /opt/sftp-sync/                                  │     │   │   │
│   │  │  │  ├── inbound/   ← files pulled FROM S3            │     │   │   │
│   │  │  │  └── outbound/  → files pushed TO S3              │     │   │   │
│   │  │  └──────────────────────────────────────────────────┘     │   │   │
│   │  │                                                            │   │   │
│   │  │  CRON: */5 * * * * /usr/local/bin/s3-sync.sh              │   │   │
│   │  │  Log:  /var/log/s3-sync.log                                │   │   │
│   │  └────────────────────────────────────────────────────────────┘   │   │
│   │                                                                    │   │
│   │  Security Group: sftp-sync-ec2-sg                                  │   │
│   │  ├── Inbound:  TCP/22 from 0.0.0.0/0 (SSH)                        │   │
│   │  └── Outbound: All traffic allowed (for S3 sync)                   │   │
│   └────────────────────────────────────────────────────────────────────┘   │
│                                                                            │
└────────────────────────────────────────────────────────────────────────────┘
```

## Data Flow

### Inbound Flow (Partner → S3 → EC2)

```
Partner                AWS Transfer          S3 Bucket            EC2
  │                    Family (SFTP)         /inbound/            /opt/sftp-sync/inbound/
  │                         │                    │                    │
  │  1. SFTP connect        │                    │                    │
  │  (sftp-key.pem)         │                    │                    │
  │────────────────────────▶│                    │                    │
  │                         │                    │                    │
  │  2. Upload file.csv     │                    │                    │
  │────────────────────────▶│                    │                    │
  │                         │  3. PutObject      │                    │
  │                         │───────────────────▶│                    │
  │                         │                    │                    │
  │                         │                    │  4. Cron (every 5m)│
  │                         │                    │  aws s3 sync       │
  │                         │                    │───────────────────▶│
  │                         │                    │                    │
  │                         │                    │    file.csv now    │
  │                         │                    │    on local disk   │
```

### Outbound Flow (EC2 → S3 → Partner)

```
EC2                         S3 Bucket            AWS Transfer         Partner
/opt/sftp-sync/outbound/    /outbound/           Family (SFTP)
  │                              │                    │                  │
  │  1. App writes report.csv    │                    │                  │
  │                              │                    │                  │
  │  2. Cron (every 5m)         │                    │                  │
  │  aws s3 sync                 │                    │                  │
  │─────────────────────────────▶│                    │                  │
  │                              │                    │                  │
  │                              │                    │  3. SFTP connect │
  │                              │                    │  (sftp-key.pem)  │
  │                              │                    │◀─────────────────│
  │                              │                    │                  │
  │                              │  4. GetObject      │  5. Download     │
  │                              │◀───────────────────│  report.csv      │
  │                              │                    │─────────────────▶│
```

## Security Architecture

### Keys & Authentication

```
┌─────────────────────────────────────────────────────────────────────┐
│                        KEY MANAGEMENT                               │
│                                                                     │
│  ┌───────────────────────────────────────────────────────────────┐  │
│  │  EC2 SSH Key (ec2-key.pem)                                    │  │
│  │  ─────────────────────────                                    │  │
│  │  Generated by: tls_private_key.ec2 (RSA 4096-bit)            │  │
│  │  Purpose:      SSH into EC2 instance for admin access         │  │
│  │  Stored:       Local file ./ec2-key.pem (chmod 0600)          │  │
│  │  AWS resource: aws_key_pair.ec2                               │  │
│  │  Usage:        ssh -i ec2-key.pem ec2-user@<ec2-ip>          │  │
│  └───────────────────────────────────────────────────────────────┘  │
│                                                                     │
│  ┌───────────────────────────────────────────────────────────────┐  │
│  │  SFTP SSH Key (sftp-key.pem)                                  │  │
│  │  ──────────────────────────                                   │  │
│  │  Generated by: tls_private_key.sftp (RSA 4096-bit)           │  │
│  │  Purpose:      Authenticate SFTP user to Transfer Family      │  │
│  │  Stored:       Local file ./sftp-key.pem (chmod 0600)         │  │
│  │  AWS resource: aws_transfer_ssh_key.sftp_user                 │  │
│  │  Usage:        sftp -i sftp-key.pem sftpuser@<endpoint>      │  │
│  └───────────────────────────────────────────────────────────────┘  │
│                                                                     │
│  ⚠  Both private keys are in Terraform state (sensitive).          │
│     For production: use AWS Secrets Manager or external keys.       │
└─────────────────────────────────────────────────────────────────────┘
```

### IAM Roles & Permissions

```
┌─────────────────────────────────────────────────────────────────────┐
│                       IAM ARCHITECTURE                              │
│                                                                     │
│  ┌─────────────────────────────────┐  ┌──────────────────────────┐ │
│  │  sftp-sync-sftp-user-role       │  │  sftp-sync-ec2-role      │ │
│  │  ───────────────────────        │  │  ──────────────────      │ │
│  │  Trust: transfer.amazonaws.com  │  │  Trust: ec2.amazonaws.com│ │
│  │                                 │  │                          │ │
│  │  Permissions:                   │  │  Permissions:            │ │
│  │  • s3:ListBucket (bucket)       │  │  • s3:ListBucket (bucket)│ │
│  │  • s3:GetObject (bucket/*)      │  │  • s3:GetObject (bucket/)│ │
│  │  • s3:PutObject (bucket/*)      │  │  • s3:PutObject (bucket/)│ │
│  │  • s3:DeleteObject (bucket/*)   │  │  • s3:DeleteObject       │ │
│  │  • s3:GetObjectVersion          │  │  • s3:GetObjectVersion   │ │
│  │                                 │  │                          │ │
│  │  Used by: Transfer Family SFTP  │  │  Used by: EC2 instance   │ │
│  │  for sftpuser file operations   │  │  via Instance Profile    │ │
│  └─────────────────────────────────┘  └──────────────────────────┘ │
│                                                                     │
│  Note: Both roles are scoped to this single S3 bucket only.        │
│  EC2 uses Instance Profile (no hardcoded credentials).              │
└─────────────────────────────────────────────────────────────────────┘
```

### Encryption & Network Security

```
┌─────────────────────────────────────────────────────────────────────┐
│                     SECURITY CONTROLS                               │
│                                                                     │
│  Data at Rest:                                                      │
│  ├── S3: AES-256 server-side encryption                             │
│  ├── S3: Versioning enabled (accidental delete protection)          │
│  └── EBS: Encrypted root volume (20GB gp3)                          │
│                                                                     │
│  Data in Transit:                                                   │
│  ├── SFTP: SSH/TLS encrypted (port 22)                              │
│  ├── S3 sync: HTTPS (AWS CLI default)                               │
│  └── EC2 SSH: Encrypted (port 22)                                   │
│                                                                     │
│  Network:                                                           │
│  ├── VPC isolation (10.0.0.0/16)                                    │
│  ├── Security group: only port 22 inbound                           │
│  ├── S3 bucket: all public access blocked                           │
│  └── SFTP server: public endpoint (AWS managed security)            │
│                                                                     │
│  Access Control:                                                    │
│  ├── EC2: IAM Instance Profile (no stored credentials)              │
│  ├── SFTP: SSH key-based auth only (no passwords)                   │
│  ├── SFTP: Logical home directory (user jailed to /inbound          │
│  │         and /outbound only)                                      │
│  └── S3: IAM policies scoped to single bucket                       │
└─────────────────────────────────────────────────────────────────────┘
```

## Cron Sync Detail

```
┌─────────────────────────────────────────────────────────────────────┐
│  CRON: */5 * * * *  /usr/local/bin/s3-sync.sh                       │
│                                                                     │
│  :00  :05  :10  :15  :20  :25  :30  :35  :40  :45  :50  :55  :00  │
│   ▲    ▲    ▲    ▲    ▲    ▲    ▲    ▲    ▲    ▲    ▲    ▲    ▲   │
│   │    │    │    │    │    │    │    │    │    │    │    │    │      │
│   └────┴────┴────┴────┴────┴────┴────┴────┴────┴────┴────┴────┘   │
│                     runs every 5 minutes                            │
│                                                                     │
│  Each run:                                                          │
│  1. Acquire file lock (/tmp/s3-sync.lock) — skip if already running │
│  2. PULL: aws s3 sync s3://bucket/inbound/ → local/inbound/        │
│  3. PUSH: aws s3 sync local/outbound/ → s3://bucket/outbound/      │
│  4. Log timestamp to /var/log/s3-sync.log                           │
│  5. Release lock                                                    │
│                                                                     │
│  --delete flag: removals on source propagate to destination         │
│  Max latency: up to 5 minutes for a file to appear on other side    │
└─────────────────────────────────────────────────────────────────────┘
```
