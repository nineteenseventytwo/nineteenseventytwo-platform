# ADR-0024: Nodes update and reboot every Sunday at 04:00 UK time, from CI, unattended

**Status:** Accepted
**Date:** 2026-12-20

## Context

`unattended-upgrades` installs security updates daily and never reboots.
Everything else ("Applying node updates" in
[07-runbooks.md](../07-runbooks.md)) was a manual round: shed, then each
node drained, upgraded and rebooted in turn, then restore. It ran when a
person noticed `NodeRebootRequired` in Slack. On 2026-12-20 all three
nodes had been waiting on a reboot, with 14-16 packages pending each.

## Decision

**`.github/workflows/node-updates.yml` runs the runbook every Sunday at
04:00 Europe/London**, on the console-1 self-hosted runner. It reboots
every node every week, whether or not a reboot is required.

- **On console-1, not in the cluster.** The job must outlive the nodes it
  reboots, the control plane included. Console is outside the cluster for
  the same reason (ADR-0007), and CI already reaches the nodes from there.
- **Kubernetes watches the reboot, not SSH.** CI's SSH certificate lasts
  5 minutes. A fresh one is signed before each SSH step, and the reboot is
  fired and left. Success is a new `nodeInfo.bootID` and Ready.
- **A failure stops the round.** Further nodes are not touched. A node
  that is Ready goes back into service. The shed workloads return only if
  every node is Ready; otherwise they stay at 0 for a person, and Slack
  says so.
- **04:00 London, both offsets scheduled.** GitHub cron is UTC only. The
  `when` job keeps the one that is 04:00 in London on the day.
- **Every week, unconditionally.** A weekly reboot keeps the recovery paths
  in use (Longhorn, pod-identity, Vault auto-unseal). Otherwise they get
  exercised only by power cuts.

## Consequences

- For the length of the round every Sunday (about an hour, an estimate
  until the first runs), the eightbitsaxlounge sites, the
  stream bot, composer-dev and Argo CD are down, and node alerts fire in
  Slack. Nothing should be scheduled in that window.
- The control-plane static-pod failure is fixed automatically, with the
  runbook's own fix, and fails the round if that does not work.
- Updates are not staged: a bad package reaches the nodes the same night
  it is installed. The round stops at the first node that does not come
  back healthy, so at worst one node is down and the workloads stay shed.
- `1972-console-1` and `1972-gpu-1` are not in the round. Console runs the
  job, and gpu-1 is usually asleep or booted into Windows. Both still get
  `unattended-upgrades`.

## Alternatives considered

- **kured.** It reboots nodes when `/var/run/reboot-required` appears,
  but it does not install the non-security updates or do the shedding the
  2026-10-31 outage proved necessary.
- **A systemd timer on console-1.** It would get the timezone for free, but
  CI already has the credentials and the signing, and a run here is visible
  and re-runnable.
- **Reboot only when required.** Not now: at 04:00 on a Sunday the reboot
  costs little, and skipping it would also skip the recovery paths.
  Revisit if the weekly downtime starts to matter.
