# The push service

`agent-sign-gateway` sends banners for relays that have no Apple push key. Only the publisher of the app runs
it. A relay with its own `apns` block does not need it. The protocol is in
[docs/design.md](../../../docs/design.md), "The push service".

## Security

**What a relay with a ticket can do.** It can send banners with the fixed text to that phone until the ticket
ends. That is at most 91 days. This version has no revoke, so removing a relay in the app does not end its
ticket here. The limits still count. To stop all pushes at once, set `GATEWAY_OFF` to `1`.

**What the service sees.** It sees the push address of a phone, the address of the relay, and the time. It can
link the relays of one phone. It cannot read a request, approve it, or sign.

**What a thief of the server can do.** A thief gets the APNs key and can show banners with any text. A
banner is only a hint. Only the card in the app counts.

**What it keeps.** It writes no file. In memory it has nonces for 5 minutes, and counters under a keyed hash
for about 24 hours. The hash key is new at each start.

**What it logs.** It logs starts, stops, alarms, and totals for each day. It never logs a token, a ticket, a
blob, an address, or a line for one push. Fly.io runs the proxy in front, so it can see addresses and times.
Its proxy can also write its own errors to the log of the app.

**Known limits**

- Anybody can make a ticket for a push address that they know. The limits are the only brake.
- A restart forgets all counters and nonces. A copied call can then pass once more, for at most 4 minutes.
- The counters start with the first use. So a caller can use two limits in a short time, around a new start.
- After 200 dead push addresses in an hour, new addresses wait. A stranger can cause this on purpose.
- People behind one shared address share its limits.
- A wrong topic makes Apple call every push address dead. The relays then drop their tickets.

## Settings

| Variable | Value |
|----------|-------|
| `GATEWAY_HOST` | The host name in the app and in each relay. A ticket works only for this name |
| `GATEWAY_LISTEN` | IP address and port. Default: `127.0.0.1:8080`. An IPv4 address takes only IPv4 |
| `GATEWAY_CLIENT_HEADER` | The header with the address of the client. Default: none, and the socket address counts |
| `GATEWAY_DAILY_CAP` | The most pushes in a day, for all. Default: 20000. At most 100000 |
| `GATEWAY_OFF` | `1` answers each push with `off` |
| `GATEWAY_APNS_KEY_ID`, `GATEWAY_APNS_TEAM_ID` | The ID of the APNs key, and the team |
| `GATEWAY_APNS_TOPIC` | The bundle ID of the app |
| `GATEWAY_APNS_KEY` | **Secret.** The text of the `.p8` file |
| `GATEWAY_TICKET_KEYS` | **Secret.** The file from `keygen` |

Each secret can also be a file: set `GATEWAY_APNS_KEY_FILE` or `GATEWAY_TICKET_KEYS_FILE` in its place.

Set `GATEWAY_CLIENT_HEADER` only behind a proxy that always replaces this header. If not, a caller can name any
address. With the setting, a call that has no such header, or two of them, gets `bad_request`.

## Set up on Fly.io

1. Make an APNs key at Apple that is **Topic Specific** for the app, for production only. `check` cannot see
   this. A key for the whole team can push to every app of the team.
2. Change `app`, `primary_region`, and `GATEWAY_HOST` in `fly.toml`.
3. Make the ticket key outside the repo, and keep a copy in a safe place. The command prints the public key for
   the app. Without the private key, each ticket is lost.

   ```sh
   cd relay
   go run ./cmd/agent-sign-gateway keygen ~/agent-sign-ticket-keys
   ```

4. Make the app on a private network of its own. Then no other app of the organization can reach it there.

   ```sh
   fly apps create <app> --network <app>
   ```

5. Set the secrets through standard input, so that the shell history does not hold them.

   ```sh
   {
     printf 'GATEWAY_APNS_KEY_ID=<key ID>\nGATEWAY_APNS_TEAM_ID=<team ID>\nGATEWAY_APNS_TOPIC=<bundle ID>\n'
     printf 'GATEWAY_APNS_KEY="""%s"""\n' "$(cat <file>.p8)"
     printf 'GATEWAY_TICKET_KEYS="""%s"""\n' "$(cat ~/agent-sign-ticket-keys)"
   } | fly secrets import --stage --app <app>
   ```

6. Deploy exactly one machine. Without `--ha=false`, Fly.io makes a spare one, and each then has its own limits.

   ```sh
   fly deploy . --config deploy/gateway/fly.toml --dockerfile deploy/gateway/Dockerfile \
     --ignorefile deploy/gateway/Dockerfile.dockerignore --ha=false
   fly scale show --app <app>
   ```

   The count must be 1. If it is not, run `fly scale count 1 --app <app>`.

7. Point the host name at the app, and add its certificate with `fly certs add <host> --app <app>`.
8. Open `https://<host>/healthz`. It answers `ok`.

To test the settings on your own computer, set the same variables and run `agent-sign-gateway check`. It sends
nothing.

## Run it

- **Alarms** are log lines that start with `alarm:`. Each kind comes at most once an hour. Read them with
  `fly logs --app <app>`.
- **Stop all pushes:** set `GATEWAY_OFF` to `"1"` in `fly.toml`, and deploy again.
- **New ticket key:** run `keygen` on the same file. It adds a key with the next ID. Set the secret, deploy, and
  then put the new public key into the app. Remove the old line 91 days after the last app with the old key
  made a ticket. An earlier removal gives those relays `unknown_key`, and their phones make new tickets.
- **New APNs key:** set the key and its ID together. Then revoke the old key at Apple.
