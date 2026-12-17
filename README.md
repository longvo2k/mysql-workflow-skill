# mysql-workflow skill

A Claude Code skill for working with MySQL and MariaDB databases from the terminal. Each project
keeps its own connections in its `.envrc` (loaded by [direnv](https://direnv.net)).

## Install

```bash
ln -s "$PWD" ~/.claude/skills/mysql-workflow
```

Then, in a project:

```bash
~/.claude/skills/mysql-workflow/scripts/mysql.sh setup    # asks each field, saves to ./.envrc, tests it
```

`setup` asks for the host, port, user, password (hidden, or an `op://` 1Password reference), database,
SSL mode, SSH bastion, Docker container and read-only flag. It saves them to `./.envrc`, offers to add
`.envrc` to `.gitignore`, runs `direnv allow` and tests the connection. Run it again to change a value:
Enter keeps the current one. `-c staging setup` sets up a named connection. You can also copy
`templates/envrc.example` by hand.

## What it does

- `scripts/mysql.sh` runs mysql / mysqldump with the project's connection: `conns`, `doctor`, `databases`,
  `tables`, `describe`, `query`, `explain`, `write`, `schema-dump`.
- Several connections per project (`MYSQL_HOST` for the default, `MYSQL_STAGING_HOST` for `-c staging`, ...),
  given as separate variables or as one URL.
- Optional SSH tunnel through a bastion (`MYSQL_<NAME>_SSH`) and Docker mode (`MYSQL_<NAME>_DOCKER`), which
  runs the client inside the database container.
- Everything is read-only unless the command is `write`, and the server enforces it
  (`SET SESSION TRANSACTION READ ONLY`). `MYSQL_<NAME>_READONLY=1` blocks `write` entirely.
- Passwords go through the environment (`MYSQL_PWD`), never the command line, so they don't show in `ps`.
