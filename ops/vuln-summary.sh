#!/usr/bin/env bash
# The Slack headline for .github/workflows/image-vuln-scan.yml: unique
# HIGH/CRITICAL CVEs with a fix, per deployed image, split by who can fix them.
#
#   ops/vuln-summary.sh DIR     # DIR holds one Trivy SARIF file per image
#
# "Fix now" is the images this org builds: a rebuild or a version bump here
# fixes them. "Upstream" is everything else: it waits on the vendor's release,
# then a chart or image bump. Counts are CVEs, not alerts. Trivy reports a CVE
# once per affected package, so one glibc CVE is several alerts but one here.
set -euo pipefail

dir=${1:?usage: $0 DIR}
OWN=ghcr.io/nineteenseventytwo/

# group<TAB>image<TAB>cve<TAB>severity, unique. group is "own" or "up"; image
# is the short name. An empty SARIF (a closed category) adds nothing.
rows=$(for f in "$dir"/*.sarif; do
  jq -r '.runs[] | (.properties.imageName // "unknown") as $img | .results[]
    | (.message.text | capture("Severity: (?<s>CRITICAL|HIGH)")? | .s) as $s
    | select($s != null) | [$img, .ruleId, $s] | @tsv' "$f"
done | awk -F'\t' -v own="$OWN" '{
    g = (index($1, own) == 1) ? "own" : "up"
    n = $1; sub(/@.*/, "", n); sub(/:[^:\/]*$/, "", n); sub(/.*\//, "", n)
    print g "\t" n "\t" $2 "\t" $3
  }' | sort -u)

# totals GROUP: "C critical, H high" counted as unique CVEs across the group.
totals() {
  awk -F'\t' -v g="$1" '$1 == g {k = $3 "\t" $4; if (!(k in seen)) {seen[k] = 1; n[$4]++}}
    END {printf "%d critical, %d high", n["CRITICAL"], n["HIGH"]}' <<<"$rows"
}

# images GROUP: "name (C crit, H high)" per image, worst first.
images() {
  awk -F'\t' -v g="$1" '$1 == g {if ($4 == "CRITICAL") c[$2]++; else h[$2]++; s[$2] = 1}
    END {for (i in s) printf "%d\t%d\t%s\n", c[i], h[i], i}' <<<"$rows" |
    sort -t$'\t' -k1,1nr -k2,2nr -k3,3 |
    awk -F'\t' '{printf "%s%s (%d crit, %d high)", (NR > 1 ? ", " : ""), $3, $1, $2}'
}

count_images() { awk -F'\t' -v g="$1" '$1 == g {print $2}' <<<"$rows" | sort -u | grep -c . || true; }

own=$(count_images own)
up=$(count_images up)

if [[ "$own" -eq 0 ]]; then
  echo "*Fix now:* nothing. Every image we build is clear of fixable HIGH/CRITICAL CVEs."
else
  echo "*Fix now (our images, rebuild or bump):* $(totals own), in $own images: $(images own)"
fi
if [[ "$up" -eq 0 ]]; then
  echo "*Upstream:* nothing."
else
  echo "*Upstream (third-party, wait for a release, then bump):* $(totals up), in $up images. Worst: $(images up | cut -d')' -f1-3))"
fi
