#!/bin/bash
set -u -o pipefail
[ "$(/usr/sbin/sysctl -n kern.hv_vmm_present 2>/dev/null)" = 1 ] || { echo "Only for cloud Macs."; exit 3; }
began=$(date +%s)
took() { echo "$1 AFTER $(($(date +%s) - began)) s"; }
build() { swift build --build-tests --disable-index-store -debug-info-format none > "$OUT/build.log" 2>&1 || { grep "error:" "$OUT/build.log" | sort -u | head -20; took "BUILD FAILED"; return 1; }; }
gate=Sources/RecallScreen/CaptureGate.swift
title=Sources/RecallScreen/ChangingTitle.swift
names="onlySpinnersAndDigitsMayChange|aFastSpinnerOrACountdownCostsNoPictures|growingDotsAndTurningLinesCostNoPictures|aSignThatMakesATitlePrivateNeverGetsIn|aTitleOneSignAwayFromAPrivateWordNeedsANewCheck|aSignInFrontDoesNotCoverAPrivateTitle|aTitleWithNewWordsEveryTimeStillCostsPictures|aWindowThatTurnsPrivateBetweenTwoSpinsNeverGetsIn"
without() {
    /usr/bin/python3 - "$gate" "$title" "$1" <<'P'
import sys
gate, title, rule = sys.argv[1:]
changes = {
    "search": (gate, """            } else if exclusions.exclusionReason(
                bundleID: "",
                windowTitle: window.title,
                url: nil
            ) != nil {
""", "            } else if window.frame.isNull {\n"),
    "words": (gate, "privateWords: exclusions.privateWindowMarkers", "privateWords: []"),
    "signs": (title, "return isSame(title, checked, withoutSigns: true)", "return isSame(title, checked, withoutSigns: false)"),
}
name, old, new = changes[rule]
text = open(name).read()
assert text.count(old) == 1
open(name, "w").write(text.replace(old, new))
P
}
round() {
    echo "ROUND $1"
    build || return
    swift test --skip-build --filter "$names" > "$OUT/$1.log" 2>&1
    echo "exit $?"
    grep -E "Test run with|Test [a-zA-Z]+\(.*(passed|failed)|recorded an issue" "$OUT/$1.log" | cut -c1-330 | head -45
    took "ROUND $1"
}
round as-written
without search || exit 5
round no-title-search
without words || exit 5
round no-title-search-and-no-word-rule
git checkout -q -- "$gate"
without words || exit 5
round no-word-rule
git checkout -q -- "$gate"
without signs || exit 5
names="onlySpinnersAndDigitsMayChange|aFastSpinnerOrACountdownCostsNoPictures|growingDotsAndTurningLinesCostNoPictures|aSignInFrontDoesNotCoverAPrivateTitle|aTitleWithNewWordsEveryTimeStillCostsPictures"
round no-new-signs
git checkout -q -- "$title"
git status --short
took DONE
