import logging

logger = logging.getLogger()
logger.setLevel(logging.INFO)


def lambda_handler(event, context):
    # The Lambda runtime mounts the EFS access point at /mnt/home before this
    # handler runs. That mount triggers creation of the access point's root
    # directory with the configured POSIX ownership/permissions, which is the
    # whole point of this one-shot invocation.
    logger.info("efs bootstrap mount completed at /mnt/home")
    return {"ok": True}
