# Ryoiki

Ryoiki is a macOS-only CLI designed to give each [Git worktree][git] or
[Jujutsu (`jj`) workspace][jj] its own **isolated development environment**.
The goal is to let coding agents work in parallel on the same repository
without competing for ports or interfering with each other’s services and data.

> [!NOTE]
> Ryoiki is in the design stage. There’s no CLI to install yet.

## One repository, two agents

Imagine one agent testing a database migration while another fixes a login bug.
Separate working copies keep their source files apart. But if both agents start
the app on port `3000`, the second server fails to start. If they share a test
database, a reset by one agent can break the other’s tests.

Ryoiki will pair each working copy with its own environment so both agents can
use the project’s default configuration.

| Inside each environment | Migration agent  | Login agent      |
| ----------------------- | ---------------- | ---------------- |
| Working copy            | `add-index`      | `fix-login`      |
| App server              | `localhost:3000` | `localhost:3000` |
| PostgreSQL              | `localhost:5432` | `localhost:5432` |

Each environment has its own `localhost` and its own database. The migration
agent can reset its database mid-test without affecting the login agent.

## Running locally

Ryoiki will use [Apple’s `container`][container] to run Linux containers in
lightweight virtual machines. The environments run entirely on your Mac,
using its available memory and disk space.

The target platform is a Mac with Apple silicon running macOS 26 or later,
in line with [Apple’s requirements for `container`][requirements].

## Behind the name

Ryoiki is a nod to Jujutsu (`jj`) by way of *Jujutsu Kaisen*. The Japanese
word [領域 (*ryōiki*)][domain] means “domain,” as in the series’ *Domain
Expansion* (領域展開, *ryōiki tenkai*). Here, each working copy gets a domain
of its own.

[git]: https://git-scm.com/docs/git-worktree
[jj]: https://docs.jj-vcs.dev/latest/working-copy/#workspaces
[container]: https://github.com/apple/container
[requirements]: https://github.com/apple/container#requirements
[domain]: https://dictionary.cambridge.org/dictionary/japanese-english/%E9%A0%98%E5%9F%9F
