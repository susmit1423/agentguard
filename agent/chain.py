"""Thin web3.py wrapper around the deployed AgentGuard + PlayToken contracts.

The agent only ever holds AGENT_PRIVATE_KEY. The owner key is used only by
owner.py (the human's tool) and the test suite, never by the LLM agent.
"""

from __future__ import annotations

import json
import os
from dataclasses import dataclass
from pathlib import Path

from eth_account import Account
from eth_utils import keccak
from web3 import Web3
from web3.exceptions import ContractCustomError, ContractLogicError
from web3.logs import DISCARD

ROOT = Path(__file__).resolve().parent.parent
DECIMALS = 10**18


def load_abi(name: str) -> list:
    """Read the ABI that `forge build` wrote to out/<Name>.sol/<Name>.json."""
    path = ROOT / "out" / f"{name}.sol" / f"{name}.json"
    if not path.exists():
        raise FileNotFoundError(f"{path} not found - run `forge build` first")
    return json.loads(path.read_text())["abi"]


def to_units(amount_bpt: float) -> int:
    return int(round(amount_bpt * DECIMALS))


def from_units(amount: int) -> float:
    return amount / DECIMALS


@dataclass
class TxResult:
    ok: bool
    message: str
    tx_hash: str | None = None


class GuardClient:
    def __init__(self, rpc_url: str, private_key: str, deployment_file: Path | None = None):
        self.w3 = Web3(Web3.HTTPProvider(rpc_url))
        if not self.w3.is_connected():
            raise ConnectionError(f"Cannot reach RPC at {rpc_url}")
        self.account = Account.from_key(private_key)
        chain_id = self.w3.eth.chain_id
        deployment_file = deployment_file or ROOT / "deployments" / f"{chain_id}.json"
        self.deployment = json.loads(Path(deployment_file).read_text())

        self.guard_abi = load_abi("AgentGuard")
        self.guard = self.w3.eth.contract(address=self.deployment["guard"], abi=self.guard_abi)
        self.token = self.w3.eth.contract(address=self.deployment["token"], abi=load_abi("PlayToken"))
        self._errors = self._build_error_table()

    # ------------------------------------------------------------------ errors
    def _build_error_table(self) -> dict[str, dict]:
        """Map 4-byte selector -> custom error ABI entry, so reverts can be explained."""
        table = {}
        abis = self.guard_abi + load_abi("PlayToken")
        for item in abis:
            if item.get("type") == "error":
                sig = f"{item['name']}({','.join(i['type'] for i in item['inputs'])})"
                table["0x" + keccak(text=sig)[:4].hex()] = item
        return table

    def explain_revert(self, data: str | bytes | None) -> str:
        if data is None:
            return "Transaction reverted (no reason given)."
        if isinstance(data, bytes):
            data = "0x" + data.hex()
        data = data if data.startswith("0x") else "0x" + data
        selector, payload = data[:10], bytes.fromhex(data[10:])
        item = self._errors.get(selector)
        if not item:
            return f"Transaction reverted with unknown error {selector}."
        types = [i["type"] for i in item["inputs"]]
        values = self.w3.codec.decode(types, payload) if types else []
        args = dict(zip([i["name"] for i in item["inputs"]], values))
        return HUMAN_ERRORS.get(item["name"], lambda a: item["name"])(args)

    # --------------------------------------------------------------- tx helper
    def send(self, fn) -> TxResult:
        """Simulate first (eth_call) so a rule violation never costs gas, then send."""
        try:
            fn.call({"from": self.account.address})
            tx = fn.build_transaction(
                {
                    "from": self.account.address,
                    "nonce": self.w3.eth.get_transaction_count(self.account.address),
                    "chainId": self.w3.eth.chain_id,
                }
            )
            signed = self.account.sign_transaction(tx)
            tx_hash = self.w3.eth.send_raw_transaction(signed.raw_transaction)
            receipt = self.w3.eth.wait_for_transaction_receipt(tx_hash, timeout=180)
            h = "0x" + tx_hash.hex().removeprefix("0x")
            if receipt.status != 1:
                return TxResult(False, "Transaction reverted on-chain.", h)
            return TxResult(True, "Confirmed.", h)
        except ContractCustomError as e:
            return TxResult(False, self.explain_revert(e.data))
        except ContractLogicError as e:
            data = getattr(e, "data", None)
            if isinstance(data, (str, bytes)) and len(data) >= 10:
                return TxResult(False, self.explain_revert(data))
            return TxResult(False, f"Transaction reverted: {e}")

    # ------------------------------------------------------------------ views
    def status(self) -> dict:
        g = self.guard.functions
        return {
            "wallet_balance_bpt": from_units(g.balance().call()),
            "spent_last_24h_bpt": from_units(g.spentInWindow().call()),
            "remaining_today_bpt": from_units(g.remainingToday().call()),
            "auto_pay_limit_bpt": from_units(g.approvalThreshold().call()),
            "max_request_bpt": from_units(g.perTxCap().call()),
            "daily_cap_bpt": from_units(g.dailyCap().call()),
            "paused": g.paused().call(),
        }

    def is_allowed(self, address: str) -> bool:
        return self.guard.functions.allowedRecipient(Web3.to_checksum_address(address)).call()

    def token_balance(self, address: str) -> float:
        return from_units(self.token.functions.balanceOf(Web3.to_checksum_address(address)).call())

    def pending_requests(self) -> list[dict]:
        out = []
        for i in range(self.guard.functions.requestCount().call()):
            to, amount, status, memo = self.guard.functions.requests(i).call()
            if status == 1:  # Pending
                out.append({"id": i, "to": to, "amount_bpt": from_units(amount), "memo": memo})
        return out

    # ---------------------------------------------------------------- actions
    def pay(self, to: str, amount_bpt: float, memo: str) -> TxResult:
        fn = self.guard.functions.pay(Web3.to_checksum_address(to), to_units(amount_bpt), memo)
        res = self.send(fn)
        if res.ok:
            receipt = self.w3.eth.get_transaction_receipt(res.tx_hash)
            queued = self.guard.events.PaymentQueued().process_receipt(receipt, errors=DISCARD)
            if queued:
                rid = queued[0]["args"]["requestId"]
                res.message = (
                    f"Payment is above the auto-pay limit, so it was QUEUED as request #{rid}. "
                    "Nothing was sent; the owner must approve it."
                )
            else:
                res.message = f"Sent {amount_bpt} BPT."
        return res


HUMAN_ERRORS = {
    "NotAgent": lambda a: "Blocked by contract: this key is not the authorized agent (it may have been revoked).",
    "ZeroAmount": lambda a: "Blocked by contract: amount must be greater than zero.",
    "ZeroAddress": lambda a: "Blocked by contract: zero address.",
    "RecipientNotAllowed": lambda a: f"Blocked by contract: recipient {a['to']} is not on the owner's approved list.",
    "ExceedsPerTxCap": lambda a: (
        f"Blocked by contract: {from_units(a['amount'])} BPT is over the hard per-request max "
        f"of {from_units(a['cap'])} BPT."
    ),
    "ExceedsDailyCap": lambda a: (
        f"Blocked by contract: {from_units(a['amount'])} BPT would exceed the 24-hour budget "
        f"({from_units(a['remaining'])} BPT left)."
    ),
    "InvalidLimits": lambda a: "Blocked by contract: invalid limits.",
    "RequestNotPending": lambda a: f"Request #{a['requestId']} is not pending.",
    "EnforcedPause": lambda a: "Blocked by contract: the owner has paused the wallet.",
    "OwnableUnauthorizedAccount": lambda a: f"Blocked by contract: {a['account']} is not the owner.",
}


def env(name: str, default: str | None = None) -> str:
    v = os.getenv(name, default)
    if v is None:
        raise SystemExit(f"Missing environment variable {name} (see .env.example)")
    return v
