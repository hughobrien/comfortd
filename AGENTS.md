# comfortd — notes for agents

HomeKit bridge and web UI for two Mitsubishi Comfort (Kumo Cloud) air conditioners, running on bigthink (Hugh's NixOS server).

## Start here

1. `plan.md`: current state, the segment list (which one is next), how we work, and the Log. Read it first; update its Log when you finish something.
2. `docs/superpowers/specs/2026-11-07-comfortd-design.md`: the design. Pinned values (ports, paths, timings, JSON shapes, mappings) are decisions, not suggestions.
3. `docs/superpowers/plans/2026-11-07-s<N>-*.md`: the plan for the segment you're executing. Each task's Interfaces block names what earlier tasks produced.
4. `docs/api-inventory.md`: what we know about the Kumo API and how sure we are.

## Hard rules

- **No command reaches a real AC unless Hugh agreed to that specific change in this conversation**, beyond what a plan step explicitly marks as Hugh-approved. Tests use `pkg/kumo/kumotest` only. Writes are tested on Office before House.
- **Secrets:** the Comfort login lives in `./comfort` (gitignored, Mac) and `/persist/comfortd/credentials` (bigthink, root 0600). Never print, commit, or log them, or tokens. `spike/out/` is gitignored raw data with real serials. Only redacted copies (`pkg/kumo/kumotest/fixtures`, made by `spike/redact_fixtures.py`) go in git.
- **This repo is public.** No serials, MACs, account details or Hugh's address in commits.
- **bigthink deploys:** you are authorised to run `nixos-rebuild` for comfortd changes. Follow `plan.md` "How we work" exactly: edit `~/.config/nixos`, diff against `/etc/nixos`, `sudo cp`, rebuild. Update only the `comfortd` flake input. If the diff shows anything unrelated, stop and ask. Hugh's general bigthink notes live in `~/.claude/projects/-Users-hugh/memory/` (`bigthink-nixos-config-workflow.md`, `bigthink-sandbox-cold-boot.md`, `bigthink-deliberate-choices.md`); read them before touching the host.
- **Rebooting bigthink needs Hugh's OK** (it runs the house).
- **Library versions:** newest stable, except the two pins: the `go` directive (`1.27.3`, matching `pkgs.go_1_27`) and the `templ` version (`v0.3.1118`, pinned via `templOverlay` until `ci/nixpkgs` catches up). `flake.lock` may be updated freely.

## Commands

- Dev shell: `nix develop` (or `nix develop -c ...`) provides Go (`1.27.3`, `GOTOOLCHAIN=local`), `gopls`, `gotools`, `templ`, and shared lint tools.
- Tests: `nix develop -c go test ./...` and `nix develop -c go test -race ./...`.
- Run fake daemon locally: `nix develop -c go run ./cmd/comfortd -fake -state-dir /tmp/comfortd-dev` (UI at <http://127.0.0.1:9879/>).
- Templates: `nix run .#generate` (runs `templ generate`), then commit the `*_templ.go` files.
- `cycle` workflow: `cycle start <normal|hard> <issue...>` or `cycle adhoc <normal|hard> <file>`, `cycle test-fast`, `cycle test-slow`, `cycle commit <file>`, `cycle merge`, `cycle debrief <file>`.
- CI gate: Forgejo Actions runs `checks.x86_64-linux.gate` (`ci.lib.lint`, `go vet`, `gofmt`, `go test`, `go test -race`, `templ` drift check, and the NixOS `module` check). Inspect CI failures via `cycle errors <pr>` (never SSH to `bigthink` to debug CI).
- Live daemon: `ssh bigthink curl -s http://127.0.0.1:9879/v1/units`; <https://comfortd.wg/>; `journalctl -u comfortd`.

## Style

Follow `breezyd` and `keylight-hap` conventions: SPDX headers, stdlib first, small focused files, table tests, `slog`. Ship via `cycle` PRs to `main`.
