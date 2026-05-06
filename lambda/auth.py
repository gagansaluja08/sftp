import hmac
import json
import logging
import os

import boto3
from botocore.exceptions import ClientError

logger = logging.getLogger()
logger.setLevel(logging.INFO)

SECRET_PREFIX = os.environ["SECRET_PREFIX"]
secrets = boto3.client("secretsmanager")


def lambda_handler(event, context):
    username = event.get("username")
    password = event.get("password", "")

    logger.info(
        "auth attempt server=%s user=%s sourceIp=%s",
        event.get("serverId"),
        username,
        event.get("sourceIp"),
    )

    if not username or not password:
        return {}

    try:
        resp = secrets.get_secret_value(SecretId=f"{SECRET_PREFIX}/{username}")
    except ClientError as e:
        logger.warning("secret lookup failed for %s: %s", username, e.response["Error"]["Code"])
        return {}

    try:
        cfg = json.loads(resp["SecretString"])
    except (KeyError, ValueError):
        logger.error("secret for %s is malformed", username)
        return {}

    if not hmac.compare_digest(cfg.get("Password", ""), password):
        return {}

    response = {
        "Role": cfg["Role"],
        "HomeDirectoryType": "PATH",
        "HomeDirectory": cfg["HomeDirectory"],
    }

    posix = cfg.get("PosixProfile")
    if posix:
        response["PosixProfile"] = {
            "Uid": posix["Uid"],
            "Gid": posix["Gid"],
        }

    return response
