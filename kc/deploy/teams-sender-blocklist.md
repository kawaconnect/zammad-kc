# Teams sender blocklist

Administrators manage **Blocked Senders** under **KC Extensions > Teams Chat**
(setting `kc_teams_chat_blocked_senders`). One entry per line:

| Entry | Matches |
|---|---|
| `id:<object id>` | the sender's Entra ID (AAD) user object id |
| `app:<app id>` | a bot or app that posts as an application |
| `upn:<address>` (or `email:`) | the sender's UPN or mail address, any case |
| `name:<display name>` | the display name, exact, case and spacing ignored |

Without a prefix, a GUID matches a user object id or an app id, text with `@`
is an address, and anything else is a display name. Lines starting with `#`
are comments. Empty disables the list.

A message from a blocked sender creates no Zammad user, ticket or article,
whether it would have been a customer message or a captured agent message.
Other people in the same chat are unaffected. The message is logged once
(`KC Teams Chat: Blocked message <id> in chat <chat> from <name> (blocklist
entry <rule>)`, never the text) and left out of the "Earlier conversation"
note of tickets the chat's other members open (by id, app id and name; a
`upn:` entry needs a Graph lookup, so list the object id as well when the
sender also writes in group chats). Existing tickets stay.

**Keep Blocked Messages** (`kc_teams_chat_blocked_quarantine`, default off)
keeps a copy of each blocked message (sender, matched entry, text up to
4000 characters) for 30 days, at most 2000 rows, in table
`kc_teams_blocked_messages`. The **Blocked Messages** button lists them.

Neither setting is sent to the browser config; the admin page and the API
below read them.

## Access and API

Permission `admin.kc_teams_blocklist` (administrators have it through
`admin`); an API token can hold only this permission.

- `GET /api/v1/kc/teams_chat_blocklist`: the list text, each entry parsed,
  the quarantine flag and the number of kept messages
- `PUT /api/v1/kc/teams_chat_blocklist` with `{"add": [...], "remove": [...]}`
  (two spellings of one sender are one entry) or `{"blocked_senders": "<text>"}`,
  optional `{"quarantine": true|false}`; 422 with `error` for an invalid entry
- `GET /api/v1/kc/teams_chat_blocked_messages?limit=100`

Every write is validated on the server, also through `PUT /api/v1/settings/<id>`.

Run the focused tests without a database:

```sh
gem install --no-document rspec:3.13.2 activesupport:8.1.4
ruby -S rspec --options /dev/null kc/spec/unit/teams_sender_blocklist_spec.rb
```
