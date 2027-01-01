# Privacy policy of Agent Sign

This policy covers version 1.0, and version 1.1 or later, of the iPhone app Agent Sign. Date: 1 January 2027.

- **Version 1.0** has no push service. We run no server for it, and it sends us no data.
- **Version 1.1 or later** can send banners through a push service that we run. This happens only for a relay for
  which you said yes. [The push service](#the-push-service-version-11-or-later) says what we get then. Without that
  yes, we get no data.

Everything else on this page is the same for all versions. The app shows its version in **Settings**.

The publisher is Evan Roche. "We" on this page means the publisher. [Contact](#contact) says how to reach us.

**In short.** Agent Sign has no account, no ads, no analytics, and no tracking. Your requests go between your iPhone and
your own relay. We cannot read them, also with the push service.

The app has no AI in it and sends nothing to an AI service. The agents run on your own server.

## What stays on your iPhone

- Your private keys. They are in the Secure Enclave, and nobody can copy them out.
- The list of your relays, the hosts that you trust, and your settings.
- The history of your requests, up to 500 entries. An entry can hold names of hosts and users, commit messages,
  and commands. It leaves the iPhone only when you share it, or in a backup of the iPhone. With iCloud Backup on,
  Apple stores that backup.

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

If you turn on banners for a relay, that relay also gets a key that seals its notifications. The way of the banners
decides what else it gets:

- **The relay has an Apple push key for this copy of the app.** It gets the push address of the app on your iPhone. In the
  App Store version, only our own relays have that key. Version 1.0 offers only this way.
- **The relay uses the push service, from version 1.1.** It gets a sealed ticket. It cannot read the push address in it.

From version 1.1, the app warns you before it gives the push address itself to a relay.

The relay keeps the pairing until you remove it. It writes a line about each request to the log of its server. The person
who runs the server decides how long that log stays. We get no data from a relay, except through the push service.

## What Apple gets

- When you allow notifications, iOS gets a push address for the app from Apple.
- When a relay sends a banner, Apple gets the push address, the time, and a fixed text. The relay encrypts
  the ID of the request. From version 1.1, the banner can come to Apple from our push service.
- The app asks Apple if this copy comes from the App Store or from TestFlight.

Apple can give us crash reports and usage numbers, if you agreed to that in the settings of iOS. TestFlight also gives
us the feedback and the test data that its terms describe. We use them only to repair and improve the app.

The [privacy policy of Apple](https://www.apple.com/legal/privacy/) covers this data.

## What GitHub gets

This page, the support page, and the source code are on GitHub. GitHub gets your network address when you open them.
An issue that you write there is public, and it shows the name of your GitHub account. We use it only to answer you and
to repair the app. The [privacy statement of GitHub](https://docs.github.com/en/site-policy/privacy-policies/github-general-privacy-statement)
covers this data.

## The push service (version 1.1 or later)

This section does not apply to version 1.0.

From version 1.1, a relay with no Apple push key can send banners through a push service that we run. The app asks you
for each relay, and nothing goes to the push service before you say yes.

**What we get.** Your iPhone seals its push address into a ticket and gives the ticket to the relay. With each banner,
the relay sends the ticket to our push service. The service then sees:

- the push address of the app on your iPhone. Apple calls this kind of data a device ID
- the network address of the relay
- the time, and when the request ends
- a key that the relay signs with, which is different for each paired iPhone
- the encrypted ID of the request, which we cannot read

We can see which relays send banners to the same iPhone. We cannot see what a request is, the name of the relay, or your
answer. The relay does not get the push address.

**What we use it for.** Only to pass the banner to Apple and to stop misuse. We do not use it for ads or tracking, and we
do not sell it or give it to others.

**How long we keep it.** The push service writes no push address, ticket, or network address to a file or a log. In
memory it keeps counters for about 24 hours, under a scrambled form of the addresses. It logs errors and the totals of a
day.

**Who else sees it.** We run the push service on our own server. The calls to it go through Cloudflare, Inc. (USA).
Cloudflare can see the network address of the relay, the time, and the call. The push address in the call stays sealed.
The [privacy policy of Cloudflare](https://www.cloudflare.com/privacypolicy/) says how long it keeps data. Apple gets
the push address and the banner.

**How you stop it.** Turn off banners on the page of the relay, or remove the relay. The relay then deletes the ticket.
The push service does not hear of this. A dishonest relay could keep it, and send banners for at most 91 days. After you
remove the relay, such a banner says only that no paired relay sent it.

## Delete your data

1. In the app, open **Settings** and tap **Remove this iPhone from all relays…**. Each relay then deletes the pairing.
   When a relay does not answer, the app shows a command to run on its server.
2. Delete the app. This deletes the settings and the history. iOS can keep entries of the keys. They cannot leave this
   iPhone.
3. Remove your public keys from your servers and from GitHub.
4. Delete old lines from the log of the relay, if you want that. The person who runs the server can do it.

You can edit your issues on GitHub. To remove one, ask us.

## Your rights

You can ask what we have about you. You can also ask us to correct or delete it. Normally we have only what you wrote on
GitHub. The push service keeps nothing about you for longer than about 24 hours. You can also complain to the data protection office of your country.

## Children

Agent Sign is a tool for people who run servers. It is not made for children. It is the same for every age.

The law of some places, such as California and Texas, wants an app to ask for your age range. Only there, the app
asks iOS for it, one time for each version. iOS can show a question, or give the range at once. For this question, the app
does not use, keep, or send the answer. It keeps only the fact that this version asked.

From version 1.1, iOS can say that a new feature needs a notice, or the consent of a parent or guardian. The app then uses
the window of Apple for it. Apple carries the question to the parent and the answer back. Sometimes only the age range
says which of the two you need. The app then asks iOS for the range when you want banners through the push service. It
uses the range only to choose, and drops it. The app keeps only which step is done: the notice, the consent, or the check for
an adult. This stays on your iPhone. We get nothing.

## Contact

- A question about privacy: open an [issue on GitHub](https://github.com/evanmroche/agent-sign/issues). It is public,
  so put no private data in it.
- A private matter: use the
  [private report on GitHub](https://github.com/evanmroche/agent-sign/security/advisories/new).

Both need a GitHub account.

## Changes

We change this page when the app changes what it does with data. The date at the top shows the newest version.
[The history of this file](https://github.com/evanmroche/agent-sign/commits/main/docs/privacy.md) shows every change.
