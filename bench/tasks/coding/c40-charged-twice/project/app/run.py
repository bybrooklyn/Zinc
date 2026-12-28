import logging

from . import dates, plans
from .errors import Declined, Timeout

log = logging.getLogger("billing")


def due(member, today):
    return member["active"] and dates.parse(member["next_due"]) <= today


def run_billing(today, everyone, gateway, ledger):
    """Charges who is due. Changes next_due of those who paid."""
    for member in everyone:
        if not due(member, today):
            continue
        cents = plans.price(member)
        key = f"{member['id']}:{today.isoformat()}"
        try:
            charge = gateway.charge(member["id"], cents, key)
        except Declined:
            log.warning("%s declined, trying again tomorrow", member["id"])
            continue
        except Timeout:
            log.warning("%s timeout, will retry", member["id"])
            continue
        ledger.add(member["id"], cents, today.isoformat(), charge)
        member["next_due"] = dates.add_month(today).isoformat()
        log.info("%s charged %d", member["id"], cents)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
