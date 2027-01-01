# Support for Agent Sign

This page is for the iPhone app. [operations.md](operations.md) has the full guide for the relay and the Mac app.

## Get help

- **A question or a bug:** open an [issue on GitHub](https://github.com/evanmroche/agent-sign/issues). Issues are
  public.
- **A security problem or a private matter:** use the
  [private report on GitHub](https://github.com/evanmroche/agent-sign/security/advisories/new).
  [SECURITY.md](../SECURITY.md) says more.

Agent Sign is a personal project, so an answer can take some time. Never send a private key, a pairing link, a PIN, or a
password. Remove names and addresses that are private from a picture before you send it.

## Before you start

- You need an iPhone with Face ID and iOS 17 or later. The app is free in the
  [App Store](https://apps.apple.com/app/id6853362989).
- You need your own relay: a small program on your Linux server or your Mac. You
  [download it](operations.md#install-from-a-download), or build it from the source.
- Your iPhone must reach the relay at an https address, for example through Tailscale.
- Banners need version 1.1 of the app or later. They also need a relay of version 1.1.0 or later, with this line in its
  config:
  `"push_gateway": "https://agent-sign-push.evanmroche.com",`
  The [guide of the relay](../relay/README.md#push-through-the-push-service) has the steps.
- With version 1.0, or with no banners, keep the app open while your agent works.

No server yet? Tap **Try the demo** in the app. It signs nothing and sends nothing.

## Start

1. In the app, tap **Make keys**.
2. Install the relay on your server with [one command](operations.md#install-with-one-command). It shows a code.
   When the server has a relay already, `sudo agent-sign pair` shows one.
3. Keep that code on the screen.
4. In the app, tap **Scan the code**. The code works once, and for 10 minutes.
5. Compare the name and the address. Then tap **Pair**.
6. Approve the test commit. The one command connects the agents that it finds. For another user of the server, run
   `agent-sign connect` as that user.
7. Install the public keys on your servers and on GitHub. The app shows how under **Install the keys**.

## Problems

| You see | Do this |
|---|---|
| **Banners: Not possible** | Banners need version 1.1 of the app or later. With version 1.0, keep the app open while your agent works. With a later version, update the relay, and set [`push_gateway`](../relay/README.md#push-through-the-push-service) on it. |
| No banner, and banners are on | Open the app once. Then run `sudo agent-sign health` on the server. |
| A banner says `Open Agent Sign once to keep banners on.` | Open the app once. The permission of the relay ends after 90 days, and the app then sends a new one. |
| No request | Keep the app open. On the server, do the steps under **Set up a server** in the settings of the app again. Start your agent again after that. |
| `Cannot reach <relay>` | Turn on Tailscale or the VPN. Run `sudo agent-sign health` on the server. |
| `Cannot reach <relay>`, and the relay is on your own Wi-Fi | In the Settings app of the iPhone, open Agent Sign and turn on **Local Network**. |
| `This link was used already, or is older than 10 minutes` | Run `sudo agent-sign pair` again, and scan the new code. |
| `Your keys no longer work` | Somebody set up Face ID again. Tap **Replace keys…**. Then install the new public keys. |
| `Update this app` | Install the newest version from the App Store. |
| `Refused: the message does not match` | Do not try to approve it. The text on the card is not the text that the agent wants signed. Check the server. |

[Troubleshooting](operations.md#troubleshooting) has more, for the relay too.

## If you lose your iPhone

1. On each relay, run `sudo agent-sign devices`. It shows the name of the iPhone.
2. Run `sudo agent-sign unpair "iPhone"`, with that name.
3. Remove the public keys of the iPhone from your servers and from GitHub.

Always keep a second way in to each server. [operations.md](operations.md#lost-phone-mac-or-yubikey) has more steps.

## Remove everything

1. In the app, open **Settings** and tap **Remove this iPhone from all relays…**.
2. Delete the app.
3. Remove the public keys from your servers and from GitHub.

[Privacy policy](privacy.md)
