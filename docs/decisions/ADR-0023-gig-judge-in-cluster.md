# ADR-0023: The gig judge runs in the cluster; the site never waits on it

**Status:** Accepted
**Date:** 2026-12-02

## Context

The website's Gigs page (ADR-0018) is built from `events.json`, which a
weekly GitHub Actions job writes by scraping venues and scoring each listing
against a keyword watchlist. 09-website.md W3 kept that job out of the
cluster, and deferred "the model half" of the scorer until inference existed.

Inference now exists (ADR-0020), and the keywords have shown their limits:
a club night made Picks on a genre word in its description, and a venue with
no keyword match shows nothing at all, because keywords cannot rank what they
do not match.

A model can say "is this a live band" and "how close is this to my taste,
0-10" for every listing. The model is `llama3.1:8b` on `1972-gpu-1`, which:

- answers only the three cluster nodes (its ufw and proxy, ADR-0020) - GitHub's
  runners cannot reach it, and opening it further is not on the table;
- suspends after 30 idle minutes and wakes on a magic packet, which has to be
  sent from VLAN 20;
- is unavailable whenever the PC is booted into Windows.

## Decision

**A weekly CronJob in a new `gigs` tenant judges the listings; the GitHub job
stays the publisher of `events.json`; the page treats the judge's output as
optional.**

- Monday 06:00 UTC, unchanged: GitHub scrapes, scores by keyword, publishes
  `events.json`, which now also carries the taste profile from the watchlist.
- Monday 07:00 UTC: `gig-judge` (image from `nineteenseventytwo-web`
  `events/Dockerfile`) reads the public `events.json` and the previous
  `verdicts.json`, sends a magic packet, waits up to three minutes for Ollama,
  and asks about each listing whose verdict is missing or stale. In prod it
  then writes `verdicts.json` to the site bucket; in dev it writes nothing.
- The page uses a verdict where one exists and the keyword score where not.

Verdicts are cached by listing and profile hash, so a normal week asks about
the new listings only.

**Wake-on-LAN from a pod is the open question.** The first attempt sends to
VLAN 20's directed broadcast (192.168.20.255) from an ordinary pod. Linux
does not forward directed broadcasts by default, so this may not leave the
node as an Ethernet broadcast. If gigs-dev shows it does not, the fallbacks
are a `hostNetwork` sender (a new exception alongside node-exporter's, to be
recorded here) or OPNsense's WoL API. Until then the judge works whenever the
PC happens to be up.

## Consequences

- **The site's freshness still does not depend on the cluster**, which was
  W3's reason for keeping the scraper out of it. If the judge fails, new
  listings fall back to keywords and the rest keep last week's verdicts.
- **A failed run is a Slack message** (`GigJudgeFailed`, apps/gigs/), because
  nearly every failure is "go and wake the PC", which no automation can do
  once WoL has been tried.
- **A third egress path to the GPU host**, after eightbitsaxlounge's midi and
  composer: TCP 11434 to 192.168.20.210, plus UDP 9 to VLAN 20's broadcast
  address. As with composer, the NetworkPolicy and the host firewall are the
  only controls, because the traffic is switch-local.
- **gigs-prod will hold an AWS role** (cloud repo, `aws-cluster-oidc-role`)
  that can `s3:PutObject` exactly `verdicts.json` in the site bucket and
  nothing else - not the pages, not `events.json`, not invalidation. Added
  with gigs-prod, after dev has proved the path.
- **The weekly image scan never sees the judge**: it lists running images,
  and the judge runs for minutes an hour after the scan. Its base digest is
  shared with eightbitsaxlounge's overlay image, which the scan does see, and
  its own build scans before every push.
- **The taste profile is public**, in `events.json`, like the watchlist it
  comes from. Nothing in it is private.

## Update 2026-12-15: gigs-prod, and what dev showed

- **Wake-on-LAN from a pod does not work.** With the PC properly suspended,
  the judge's packet to 192.168.20.255 from a gigs-dev pod did not wake it
  (2026-12-07); the same packet from OPNsense did. A `hostNetwork` test was
  refused by Pod Security, as it should be. The chosen fallback is
  OPNsense's Wake-on-LAN API, to be added; until then the weekly run works
  only when the PC is already awake.
- **The first failures were not wake-on-LAN at all.** The NVIDIA module had
  been missing for the running kernel since about 2026-09-24, so Ollama had
  not run for seven weeks; the proxy answered 502. The judge now exits 4
  ("Ollama down") for that, separately from 3 ("unreachable"), and the
  gpu_host role refuses a next-boot kernel without its NIC and NVIDIA
  modules (#294).
- **gigs-prod uploads with IRSA, and the judge does the upload itself.**
  The role (`cluster/cluster-gig-judge`) can `s3:PutObject` exactly
  `verdicts.json`. The judge exchanges the pod's projected token with STS
  and signs one PutObject (web repo `events/src/s3put.mjs`, `node:crypto`
  only) rather than running the `amazon/aws-cli` image, whose newest
  pinnable release carried 39 fixable HIGH findings for one HTTP request.
  `Cache-Control: max-age=300` stands in for the invalidation it cannot do.
- **gigs-dev's schedule is suspended**: prod runs weekly, dev is for trying
  a new image or prompt by hand.

## Update 2026-12-20: the wake goes through OPNsense

The fallback chosen above, built. Before calling Ollama, the judge asks
OPNsense to send the magic packet: `POST /api/wol/wol/set` with
`{"wake": {"interface": "opt1", "mac": ...}}`.

- **The key can only wake.** It belongs to OPNsense user `pc-wol`, whose only
  privilege is "Services: Wake on LAN", and lives in Vault at
  `kv/tenants/gigs/opnsense-wol`. It reaches gigs-prod as an ExternalSecret.
  The user is deliberately general: other jobs that need the GPU host can
  share it.
- **The firewall admits it narrowly.** A rule on VLAN 20 passes TCP 443 to
  This Firewall from the three node addresses only, and the judge's
  NetworkPolicy allows 443 to 192.168.20.1 and nothing else there. The UDP
  broadcast rule is gone from prod.
- **TLS is pinned to OPNsense's own certificate.** The web certificate is
  self-signed for `OPNsense.internal`. The judge trusts exactly that
  certificate (ConfigMap `opnsense-web-ca`) and skips only the hostname check.
  It expires 2027-08-29, and replacing it in OPNsense means replacing the
  ConfigMap.
- **A failed wake is not fatal.** It is logged, and the judge still waits for
  Ollama, so a PC that is already awake still gets judged.

## Alternatives considered

- **Self-hosted GitHub runner on VLAN 20.** Rejected: a public repo with a
  `pull_request` trigger on a self-hosted runner is the remote-code-execution
  path ADR-0010 exists to prevent.
- **The cluster job does the scraping too.** Rejected for W3's reason: the
  public page would go stale whenever the cluster is unwell.
- **Run the judge by hand from a laptop over an SSH tunnel.** Works today and
  needs no platform change, but depends on someone remembering every week.
  Kept as the manual fallback (`judge.mjs` runs anywhere it can reach Ollama).
- **Bedrock.** Not rejected (ADR-0020 keeps it as a second backend); this is
  a few hundred short prompts a week that the PC answers for free.
