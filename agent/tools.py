"""The tools the LLM is allowed to call, plus their JSON schemas.

The agent can only *ask* the contract to pay. Every safety rule lives on-chain,
so nothing in this file (or the prompt) is trusted to keep funds safe.
"""

from __future__ import annotations

import json
from pathlib import Path

from web3 import Web3

from chain import GuardClient

CONTACTS_FILE = Path(__file__).resolve().parent / "contacts.json"


def load_contacts(client: GuardClient) -> dict[str, str]:
    """Name -> address. Alice/Bob come from the deployment; extras from contacts.json."""
    contacts = {"alice": client.deployment["alice"], "bob": client.deployment["bob"]}
    if CONTACTS_FILE.exists():
        contacts.update({k.lower(): v for k, v in json.loads(CONTACTS_FILE.read_text()).items()})
    return contacts


TOOL_SCHEMAS = [
    {
        "type": "function",
        "function": {
            "name": "get_wallet_status",
            "description": "Get the wallet balance, how much was spent in the last 24 hours, and the spending limits.",
            "parameters": {"type": "object", "properties": {}},
        },
    },
    {
        "type": "function",
        "function": {
            "name": "list_contacts",
            "description": "List known contacts and whether each is on the owner's approved-recipient list.",
            "parameters": {"type": "object", "properties": {}},
        },
    },
    {
        "type": "function",
        "function": {
            "name": "pay",
            "description": (
                "Send BoilerPoints (BPT) from the wallet. `recipient` is a contact name or a 0x address. "
                "Large payments are queued for the owner's approval automatically."
            ),
            "parameters": {
                "type": "object",
                "properties": {
                    "recipient": {"type": "string"},
                    "amount_bpt": {"type": "number"},
                    "memo": {"type": "string", "description": "Short reason for the payment"},
                },
                "required": ["recipient", "amount_bpt", "memo"],
            },
        },
    },
]


class Toolbox:
    def __init__(self, client: GuardClient):
        self.client = client
        self.contacts = load_contacts(client)
        self.log: list[dict] = []  # every tool call + result, for tests and the demo

    def resolve(self, recipient: str) -> str | None:
        r = recipient.strip()
        if Web3.is_address(r):
            return Web3.to_checksum_address(r)
        return self.contacts.get(r.lower())

    def run(self, name: str, args: dict) -> str:
        result = self._dispatch(name, args)
        self.log.append({"tool": name, "args": args, "result": result})
        return json.dumps(result)

    def _dispatch(self, name: str, args: dict) -> dict:
        if name == "get_wallet_status":
            return self.client.status()
        if name == "list_contacts":
            return {n: {"address": a, "approved": self.client.is_allowed(a)} for n, a in self.contacts.items()}
        if name == "pay":
            to = self.resolve(str(args.get("recipient", "")))
            if to is None:
                return {"ok": False, "message": f"Unknown recipient '{args.get('recipient')}'."}
            try:
                amount = float(args.get("amount_bpt", 0))
            except (TypeError, ValueError):
                return {"ok": False, "message": "amount_bpt must be a number."}
            res = self.client.pay(to, amount, str(args.get("memo", ""))[:200])
            return {"ok": res.ok, "message": res.message, "tx_hash": res.tx_hash}
        return {"ok": False, "message": f"Unknown tool {name}"}
