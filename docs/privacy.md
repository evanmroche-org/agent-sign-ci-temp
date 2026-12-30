# Privacy policy of Agent Sign

This policy covers version 1.0 of the iPhone app Agent Sign. Date: 30 December 2026.

The publisher is Evan Roche. "We" on this page means the publisher. [Contact](#contact) says how to reach us.

**In short.** Agent Sign has no account, no ads, no analytics, and no tracking. We run no server for the app, and
the app sends us no data. Your requests go between your iPhone and your own relay. We cannot read them.

The app has no AI in it and sends nothing to an AI service. The agents run on your own server.

## What stays on your iPhone

- Your private keys. They are in the Secure Enclave, and nobody can copy them out.
- The list of your relays, the hosts that you trust, and your settings.
- The history of your requests, up to 500 entries. An entry can hold names of hosts and users, commit messages,
  and commands. It leaves the iPhone only when you share it.

The camera reads the pairing code. The app does not keep or send a picture. iOS does the Face ID check, and the app
gets only the result.

A backup of your iPhone can hold the settings and the history. It does not hold the private keys.

## What your relay gets

A relay is a program that you, or somebody you trust, run on a server. When you pair the app with it, the relay gets:

- the name of this iPhone, as you typed it
- your public keys
- the network address that your iPhone uses, as with every internet connection
- your answers: a signature when you approve, or a denial
- the version and the build of the app, how you installed it, and the date when a test build ends
- the time of its last call

If you turn on banners for a relay, that relay also gets the push address of the app on your iPhone, and a key that
seals its notifications. Version 1.0 offers banners only when the relay has an Apple push key for this copy of the
app. A person who installs the app from the App Store does not have that key.

The relay keeps the pairing until you remove it. It writes a line about each request to the log of its server. The person
who runs the server decides how long that log stays. We get no data from a relay.

## What Apple gets

- When you allow notifications, iOS gets a push address for the app from Apple.
- When a relay sends a banner, Apple gets the push address, the time, and a fixed text. The relay encrypts
  the ID of the request.
- The app asks Apple if this copy comes from the App Store or from TestFlight.

Apple can give us crash reports and usage numbers, if you agreed to that in the settings of iOS. TestFlight also gives
us the feedback and the test data that its terms describe. We use them only to repair and improve the app.

The [privacy policy of Apple](https://www.apple.com/legal/privacy/) covers this data.

## What GitHub gets

This page, the support page, and the source code are on GitHub. GitHub gets your network address when you open them.
An issue that you write there is public, and it shows the name of your GitHub account. We use it only to answer you and
to repair the app. The [privacy statement of GitHub](https://docs.github.com/en/site-policy/privacy-policies/github-general-privacy-statement)
covers this data.

## Delete your data

1. In the app, open **Settings** and tap **Remove this iPhone from all relays…**. Each relay then deletes the pairing.
   When a relay does not answer, the app shows a command to run on its server.
2. Delete the app. This deletes the settings and the history. iOS can keep entries of the keys. They cannot leave this
   iPhone.
3. Remove your public keys from your servers and from GitHub.
4. Delete old lines from the log of the relay, if you want that. The person who runs the server can do it.

You can edit your issues on GitHub. To remove one, ask us.

## Your rights

You can ask what we have about you. You can also ask us to correct or delete it. The app sends us nothing, so we
normally have only what you wrote on GitHub. You can also complain to the data protection office of your country.

## Children

Agent Sign is a tool for people who run servers. It is not made for children. It is the same for every age.

The law of some places, such as California and Texas, wants an app to ask for your age range. Only there, the app
asks iOS for it, one time for each version. iOS can show a question, or give the range at once. The app does not
use, keep, or send the answer. It keeps only the fact that this version asked.

## Contact

- A question about privacy: open an [issue on GitHub](https://github.com/evanmroche/agent-sign/issues). It is public,
  so put no private data in it.
- A private matter: use the
  [private report on GitHub](https://github.com/evanmroche/agent-sign/security/advisories/new).

Both need a GitHub account.

## Changes

We change this page when the app changes what it does with data. The date at the top shows the newest version.
[The history of this file](https://github.com/evanmroche/agent-sign/commits/main/docs/privacy.md) shows every change.
