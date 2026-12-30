# Security policy

Report suspected vulnerabilities privately to [support@krakt.fun](mailto:support@krakt.fun) with “Security” in the subject.
Include the revision or release checksum, affected contracts and functions, relevant chain and addresses, expected behavior, observed impact and a minimal local reproduction.

Keep reports private while the issue is assessed. Use local fixtures with synthetic funds and remove private keys, credentials and user data from attachments.

## Scope

Review the contracts under `src/`, the wiring in `script/Deploy.s.sol` and the release verification tools.
The offchain swap simulator is restricted to state overrides. Never deploy it or fund it.
Identify the active implementation behind each fee proxy when reporting an issue against a deployment.
The [owner controls](docs/OWNER-CONTROLS.md) describe immediate administrative powers.
