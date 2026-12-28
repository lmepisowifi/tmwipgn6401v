#!/bin/bash
# The NodeMCU firmware that the website flashes (channels/stable/coin_nodemcu.bin) is the one of Stable, also while Dev has a newer one.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/updates.sh"
gh_copy || { cat "$S/log"; ck "a copy of the repository" no yes; finish; }
V1=$NEXT; V2=${V1%.*}.$((${V1##*.} + 1)); export PATH=$S/bin:$PATH
md() { md5sum | cut -d' ' -f1; }; web() { main_file channels/stable/coin_nodemcu.bin | md; }; bin() { main_file hotspot/firmware/coin_nodemcu.bin | md; }
OLD=$(bin)

sect "the firmware there is"
ck "release" "$(gh_release "$V1")" 0; ck "to Stable" "$(gh_promote stable "$V1")" 0
ck "the website's copy is the one Stable announces" "$(web)" "$(main_ver manifest.txt nodemcu_md5)"

sect "a newer firmware, only in Dev"
g pull -q --rebase origin main; echo newer >> "$S/w/hotspot/firmware/coin_nodemcu.bin"; gh_push "new firmware"
ck "release" "$(gh_release "$V2")" 0; NEW=$(bin)
ck "Dev announces the new one" "$(main_ver channels/dev/manifest.txt nodemcu_md5) $([ "$NEW" != "$OLD" ] && echo differs)" "$NEW differs"
ck "the website still has the one of Stable" "$(web)" "$OLD"

sect "promotions"
ck "to Stable" "$(gh_promote stable "$V2")" 0; ck "now the new one" "$(web)" "$NEW"
ck "Stable back to the version before, with force" "$(gh_promote stable "$V1" true)" 0; ck "the firmware goes back with it" "$(web)" "$OLD"
ck "Long-term does not touch it" "$(gh_promote lts "$V2" true) $(web)" "0 $OLD"
finish
