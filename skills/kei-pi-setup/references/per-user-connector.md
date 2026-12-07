# Use a per-user connector from Pi

With a per-user connector, such as Gmail, each person approves access to their
own account. These steps give one agent its own installation and `kei-proxy`.
They need an org owner or admin, and a CLI tool built with Agentware that has a
`kei.tool-manifest/v3` manifest. Values in capitals are placeholders. Check
`-h` on each command first, and confirm every write with the user.

The same person must do steps 1 and 2. The installation acts for whoever
created its current credential, so it can use only that person's connected
account. Rotation counts too: if someone else rotates the credential, the
installation then acts for them.

## 1. Create and connect the connector

```sh
kei login
kei connectors create --provider gmail --name CONNECTOR_NAME --account-model per_user --workspace WORKSPACE
kei connectors connect CONNECTOR_ID --workspace WORKSPACE
```

- `connect` takes the connector **ID**, although its help in kei v0.6.9 says
  `NAME`. `create` prints it as `Connector instance ID`; `kei connectors list`
  shows it later.
- Without a terminal, `create` needs `--yes`; otherwise it exits without
  creating anything. An agent has no terminal, so get the user's agreement to
  the workspace and the access before you pass it. By default, everyone in the
  workspace may use the connector; `--allow-group GROUP` narrows that.
- `credential store not ready`: kei v0.6.9 checks for a credential store even
  for OAuth connectors, whose tokens Kei holds. Report it; do not invent a
  workaround.
- The user approves in their own browser. Tell them to pick the Google account
  the agent should read, because the browser may be signed in to several. Check
  the account that `connect` prints at the end, if it prints one.
- Google may say that it hasn't verified the app. The user decides whether to
  continue, after checking that the link came from `kei connectors connect` and
  that the permissions are the expected ones. If anything looks wrong, stop.

## 2. Create the installation and store its credential

```sh
kei bot init --platform cli --name INSTALLATION_NAME --agent AGENT_ID --workspace WORKSPACE

( umask 077
  mkdir -p "$HOME/.config/kei-agents/AGENT_NAME"
  { printf 'KEI_RUNTIME_TOKEN='
    kei bot credential --installation INSTALLATION_ID --workspace WORKSPACE
  } > "$HOME/.config/kei-agents/AGENT_NAME/proxy.env" )
```

The credential goes from the command into the file and is never shown. Do not
read the file back. To use a secret manager instead, pipe the output there.

## 3. Register the tool and start kei-proxy

```sh
( dir="$HOME/.config/kei-agents/AGENT_NAME"
  set -a
  . "$dir/proxy.env"
  KEI_RUNTIME_CONTROL_PLANE_URL=CONTROL_PLANE_URL
  KEI_RUNTIME_SOCKET_PATH="$dir/kei.sock"
  KEI_RUNTIME_STATE_DIR="$dir/state"
  KEI_PROXY_LISTEN_ADDR=127.0.0.1:FREE_PORT
  KEI_CREDENTIAL_RELEASE=identity
  set +a
  KEI_TOOL_MANIFEST=PATH_TO_TOOL_MANIFEST kei-proxy runtime bootstrap &&
    exec kei-proxy serve )
```

- The parentheses keep the credential out of the shell that starts Pi.
- Bootstrap can exit 0 when the tool was not registered. A line that starts
  with `runtime bootstrap: tool manifest:` or `runtime bootstrap: tool sync:`
  means that registration failed.
- `KEI_CREDENTIAL_RELEASE=identity` lets `kei-proxy` hand connector credentials
  to tools. The default does not.

## 4. Start Pi without the credential

In another terminal:

```sh
KEI_RUNTIME_SOCKET_PATH="$HOME/.config/kei-agents/AGENT_NAME/kei.sock" pi
```

## 5. Permit the tool and name the connector

Connecting the account and registering the tool grant no access. Create a
group, add the person who did steps 1 and 2, and permit the tool:

```sh
kei groups create --name GROUP_NAME --workspace WORKSPACE
kei users resolve --email USER_EMAIL
kei groups members add GROUP_ID USER_ID --workspace WORKSPACE
kei policy create --workspace WORKSPACE --group GROUP_NAME --allow tool:TOOL_NAME --connector CONNECTOR_ID
```

- `groups members add` takes IDs: the group ID that `groups create` prints and
  the user ID that `users resolve` prints.
- Without a terminal, `groups create` and `groups members add` need `--yes`.
  Get the user's agreement first.
- `TOOL_NAME` is the tool's `name` in the manifest.
- A permit that names no connector allows the call but releases no credential
  (`connector_not_named`).
