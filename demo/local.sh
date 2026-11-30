#!/usr/bin/env bash
# One-command local demo: starts Anvil, deploys, writes .env for the agent.
# Uses Anvil's well-known PUBLIC test keys - never use these on a real network.
set -euo pipefail
cd "$(dirname "$0")/.."

OWNER_KEY=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80   # anvil #0
AGENT_KEY=0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d   # anvil #1
AGENT=0x70997970C51812dc3A010C7d01b50e0d17dc79C8
ALICE=0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC   # anvil #2
BOB=0x90F79bf6EB2c4f870365E785982E1f101E93b906     # anvil #3

if ! cast chain-id --rpc-url http://127.0.0.1:8545 >/dev/null 2>&1; then
  echo "Starting anvil in the background (log: anvil.log)..."
  anvil --silent > anvil.log 2>&1 &
  sleep 2
fi

forge build -q
OWNER_PRIVATE_KEY=$OWNER_KEY AGENT_ADDRESS=$AGENT ALICE_ADDRESS=$ALICE BOB_ADDRESS=$BOB \
  forge script script/Deploy.s.sol --rpc-url http://127.0.0.1:8545 --broadcast -q

# keep any LLM settings the user already put in .env
touch .env
grep -E '^LLM_' .env > .env.llm 2>/dev/null || true
cat > .env <<ENV
RPC_URL=http://127.0.0.1:8545
OWNER_PRIVATE_KEY=$OWNER_KEY
AGENT_PRIVATE_KEY=$AGENT_KEY
ENV
cat .env.llm >> .env && rm .env.llm

echo
echo "Deployed locally. Addresses in deployments/31337.json"
echo "Next:  python agent/agent.py"
