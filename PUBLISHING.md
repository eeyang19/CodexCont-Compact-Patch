# Publishing Checklist

This repository is intended to be publishable as a patch branch or fork of
[`neteroster/CodexCont`](https://github.com/neteroster/CodexCont).

Before publishing:

1. Confirm `git status --short --ignored` only shows ignored local runtime files such as
   `config.toml`, `.venv/`, `.codexcont-service/`, and `__pycache__/`.
2. Confirm no secrets are tracked:

   ```bash
   git grep -n -E "sk-|Bearer |access_token = \"[^\"]+\"|chatgpt_account_id = \"[^\"]+\""
   ```

   Placeholder examples such as `access_token = ""` are expected.
3. Keep `LICENSE` unchanged. This patch inherits the original MIT License and attribution.
4. Keep the vibe-coding and compact-pass-through notes in `README.md`, `README_zh.md`, and
   `PATCH_NOTES.md`.

One-line publish command, after creating your own GitHub repo or fork:

```bash
git remote set-url origin https://github.com/<your-github-user>/CodexCont.git && git push -u origin codex-compat-proxy
```

If you prefer to keep the original project as `upstream`, run this once first:

```bash
git remote rename origin upstream && git remote add origin https://github.com/<your-github-user>/CodexCont.git
```

