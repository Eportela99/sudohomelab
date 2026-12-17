# Catalog sources

Reference lists used to plan the app catalog. Fetched 2026-12-17.

| File | Source | Count | Gives us |
| --- | --- | --- | --- |
| `casaos-appstore.txt` | [IceWhaleTech/CasaOS-AppStore](https://github.com/IceWhaleTech/CasaOS-AppStore) `Apps/` | 183 | A working `docker-compose.yml` per app |
| `community-scripts-ct.txt` | [community-scripts/ProxmoxVE](https://github.com/community-scripts/ProxmoxVE) `ct/` | 747 | A working **native LXC** install per app |

97 names appear in both, so both of our recipes (`install.native` and `install.compose`) have a
reference implementation to check against. Those are the cheapest apps to author.

## How we use these

**As research, not as code.** We read them to answer factual questions — which apt repo does this
app publish, which ports does it need, where does it keep its data, which env vars are required —
and then write our own manifest. Facts about an install aren't anyone's property; their script code
is. community-scripts/ProxmoxVE is MIT and CasaOS-AppStore is Apache-2.0, so if we ever do lift a
chunk of code verbatim, it gets attributed in the manifest's `credits:` field and in the repo's
NOTICE file. Default is: don't.

Refresh the lists with:

```bash
gh api repos/IceWhaleTech/CasaOS-AppStore/contents/Apps --jq '.[] | select(.type=="dir") | .name'
gh api repos/community-scripts/ProxmoxVE/contents/ct --jq '.[] | select(.name|endswith(".sh")) | .name'
```
