#!/usr/bin/env bash
#
# Bulk-generate Argon2 password hashes for SFTP users.
#
# Reads a CSV of "username,password" (one per line). If the password field is
# blank, a strong random password is generated. Writes a ready-to-paste
# Terraform `sftp_users` map to stdout; any generated passwords are printed to
# stderr so you can distribute them to users.
#
# Usage:
#   pip3 install argon2-cffi
#   ./scripts/gen-argon2-users.sh users.csv > sftp_users.tfvars
#   # review sftp_users.tfvars, then merge it into secrets.auto.tfvars
#
# users.csv example (the password column is optional):
#   alice,S0me-Strong-Pass
#   bob,
#   carol
#
set -euo pipefail

CSV="${1:-users.csv}"
[ -f "$CSV" ] || { echo "error: CSV file '$CSV' not found" >&2; exit 1; }

python3 - "$CSV" <<'PY'
import csv, secrets, string, sys

try:
    from argon2 import PasswordHasher
except ImportError:
    sys.exit("error: argon2-cffi not installed -- run: pip3 install argon2-cffi")

ALPHABET = string.ascii_letters + string.digits + "!@#%^*()-_=+"
ph = PasswordHasher()


def gen_password(n=20):
    return "".join(secrets.choice(ALPHABET) for _ in range(n))


rows = []
with open(sys.argv[1], newline="") as fh:
    for fields in csv.reader(fh):
        if not fields or not fields[0].strip():
            continue
        user = fields[0].strip().lower()
        if user in ("username", "user") or user.startswith("#"):
            continue
        pw = fields[1].strip() if len(fields) > 1 and fields[1].strip() else ""
        if not pw:
            pw = gen_password()
            # Generated credentials -> stderr, so stdout stays a clean map.
            print(f"{user},{pw}", file=sys.stderr)
        rows.append((user, ph.hash(pw)))

if not rows:
    sys.exit("error: no users found in CSV")

print("sftp_users = {")
for user, h in rows:
    print(f'  "{user}" = "{h}"')
print("}")
print(f"# generated {len(rows)} user(s)", file=sys.stderr)
PY
