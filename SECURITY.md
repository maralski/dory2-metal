# Security

Please report a vulnerability privately, through
[a security advisory](https://github.com/maralski/dory2-metal/security/advisories/new), not in a public issue.

What the server does to protect the Mac it runs on:

- It listens on 127.0.0.1 only, unless `--host` says otherwise. Anyone who can reach the port can use the model; `--api-key` asks for a key.
- Web pages can send requests to servers on your own Mac. Requests that carry the address of a page from elsewhere are refused, unless
  `--allow-origin` names it.
- It never carries out the tool calls the model writes. The program that asked decides about them.
- It sends nothing anywhere. Only `dory pull` uses the network, to fetch the model from huggingface.co. Every file is checked against a
  SHA-256 sum that is part of this program.

The model itself can be talked into things by a text it reads (prompt injection), like any language model. The marks that separate messages, reasoning and
tool calls count as ordinary text when they occur in the text of a user or a tool, so such a text cannot pose as another message.
