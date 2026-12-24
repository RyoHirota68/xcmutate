# AgentTrial

The fixture of the agent trial ([docs/development/agent-trial.md](../../docs/development/agent-trial.md)): a Swift
package with four known gaps in its tests (`Package`), the prompts of the two arms (`prompts`), and what an agent must
not see (`HeldOut`: the answer key, held-out tests and the examples of the self-test).

Give an agent only a checkout made by `scripts/agent-trial.py prepare`, never this folder.
