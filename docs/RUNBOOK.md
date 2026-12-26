# Operational runbook

## Counter rotation and strict /mqtt flip

- `/mqtt` accepts absent tokens from tailnet clients as unauthenticated and counts them in `mqttUnauthed` on `/health`.
- Rotate counter material only when replacing the relay/enrollment state as a batch; changing the token requires clearing `l360relay` and `.relay-state.json` counters.
- After every deployed iOS agent has been reinstalled with token-bearing `/mqtt` plumbing and `/health` shows `mqttUnauthed: 0`, flip `/mqtt` to strict token-required mode in one server-side change.
- Keep the tokenless shim until the staged iOS plumbing is installed; never deploy a strict relay ahead of the agents that need it.

## Deployment batching

- One version bump per deployment.
- One iOS install per batch of pending Swift changes; do not bump `CFBundleVersion` per commit.
- Stage iOS changes together and reinstall once; a reinstall can show an update prompt and requires opening the app.
- Relay-only hardening that keeps backward compatibility ships alone; anything the deployed iOS build cannot satisfy waits for the next staged install.
