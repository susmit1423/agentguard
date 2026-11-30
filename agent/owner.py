"""Owner (human) console: the only place the OWNER key is used. Never give this key to the agent.

usage:
  python agent/owner.py pending              list queued payments
  python agent/owner.py approve <id>
  python agent/owner.py reject <id>
  python agent/owner.py pause | unpause
  python agent/owner.py revoke               remove the agent's key (kill switch)
  python agent/owner.py allow <address>      add an approved recipient
  python agent/owner.py status
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

from dotenv import load_dotenv
from web3 import Web3

sys.path.insert(0, str(Path(__file__).resolve().parent))
from chain import GuardClient, env  # noqa: E402


def main(argv: list[str]) -> None:
    load_dotenv(Path(__file__).resolve().parent.parent / ".env")
    c = GuardClient(env("RPC_URL"), env("OWNER_PRIVATE_KEY"))
    g = c.guard.functions
    cmd, *rest = argv or ["status"]

    if cmd == "status":
        print(json.dumps(c.status(), indent=2))
    elif cmd == "pending":
        reqs = c.pending_requests()
        print(json.dumps(reqs, indent=2) if reqs else "No pending requests.")
    elif cmd in ("approve", "reject"):
        fn = g.approveRequest if cmd == "approve" else g.rejectRequest
        r = c.send(fn(int(rest[0])))
        print(r.message, r.tx_hash or "")
    elif cmd in ("pause", "unpause"):
        r = c.send(getattr(g, cmd)())
        print(r.message, r.tx_hash or "")
    elif cmd == "revoke":
        r = c.send(g.setAgent("0x0000000000000000000000000000000000000000"))
        print("Agent key revoked." if r.ok else r.message, r.tx_hash or "")
    elif cmd == "allow":
        r = c.send(g.setRecipient(Web3.to_checksum_address(rest[0]), True))
        print(r.message, r.tx_hash or "")
    else:
        print(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
