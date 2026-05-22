#!/usr/bin/env bash
#
# Generate an Argon2 password hash for the AWS Transfer Family custom IdP.
#
# The hash is stored (via Terraform, in idp.tf) in the toolkit's DynamoDB user
# record; the IdP Lambda verifies SFTP password logins against it. The
# plaintext password is never stored anywhere by this project -- record it
# somewhere safe yourself.
#
# Usage:
#   pip3 install argon2-cffi          # one-time dependency
#   ./scripts/gen-argon2-hash.sh      # prompts for the password, prints a hash
#
# To write the result straight into the gitignored tfvars file:
#   printf 'sftp_user_password_argon2_hash = "%s"\n' \
#     "$(./scripts/gen-argon2-hash.sh)" > secrets.auto.tfvars
#
set -euo pipefail

if ! command -v python3 >/dev/null 2>&1; then
  echo "error: python3 is required" >&2
  exit 1
fi

# Prompts go to the tty; only the hash is printed to stdout, so the script's
# output can be captured directly into a variable or file.
python3 - <<'PY'
import getpass
import sys

try:
    from argon2 import PasswordHasher
except ImportError:
    sys.exit(
        "error: argon2-cffi is not installed.\n"
        "       install it with:  pip3 install argon2-cffi"
    )

pw = getpass.getpass("SFTP password: ")
if not pw:
    sys.exit("error: password must not be empty")
if pw != getpass.getpass("Confirm password: "):
    sys.exit("error: passwords do not match")

# Same library the IdP Lambda uses. verify() reads the cost parameters from the
# encoded hash, so the result is compatible across argon2-cffi versions.
print(PasswordHasher().hash(pw))
PY
