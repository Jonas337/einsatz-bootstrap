# einsatz-bootstrap

The public first step of Einsatz: a script that deploys an AI agent on a server with one line.

[`einsatz.sh`](einsatz.sh) checks the server, trades a single-use key for the secrets of that server, downloads the private configuration at one exact, approved commit, and starts the deploy. It contains no secrets, and without a valid key it deploys nothing.

Always run it from a fixed commit, never from a branch. The line you get from the key tool already does that:

```bash
export EINSATZ_KEY='…'; f=$(mktemp) && curl -fsSL https://raw.githubusercontent.com/Jonas337/einsatz-bootstrap/<commit>/einsatz.sh -o "$f" && bash "$f" <profile>
```
