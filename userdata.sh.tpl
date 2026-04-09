#!/bin/bash
set -euo pipefail

# Install AWS CLI (already on AL2023, but ensure latest)
yum update -y
yum install -y aws-cli cronie

# Enable and start crond
systemctl enable crond
systemctl start crond

# Create local sync directories
mkdir -p ${sync_local_path}/inbound
mkdir -p ${sync_local_path}/outbound

# Create the bidirectional sync script
cat > /usr/local/bin/s3-sync.sh << 'SCRIPT'
#!/bin/bash
set -euo pipefail

BUCKET="${s3_bucket_name}"
LOCAL="${sync_local_path}"
REGION="${aws_region}"
LOCKFILE="/tmp/s3-sync.lock"

# Prevent overlapping runs
exec 200>"$LOCKFILE"
flock -n 200 || { echo "Sync already running, skipping"; exit 0; }

# INBOUND: S3 -> EC2
# Pull new files from S3 inbound/ to local inbound/
aws s3 sync "s3://$BUCKET/inbound/" "$LOCAL/inbound/" --region "$REGION" --delete

# OUTBOUND: EC2 -> S3
# Push local outbound/ files to S3 outbound/
aws s3 sync "$LOCAL/outbound/" "s3://$BUCKET/outbound/" --region "$REGION" --delete

echo "$(date): Sync completed" >> /var/log/s3-sync.log
SCRIPT

chmod +x /usr/local/bin/s3-sync.sh

# Set up cron job
echo "*/${sync_interval_minutes} * * * * root /usr/local/bin/s3-sync.sh >> /var/log/s3-sync.log 2>&1" > /etc/cron.d/s3-sync
chmod 0644 /etc/cron.d/s3-sync

# Run initial sync
/usr/local/bin/s3-sync.sh || true

echo "Setup complete" >> /var/log/s3-sync.log
